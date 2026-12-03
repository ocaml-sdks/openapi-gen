(* GraphQL over openapi-runtime's operations: see the interface. *)

module R = struct
  include Openapi_runtime
  include Openapi_runner
end
module S = Graphql_select
module Response = S.Response

let summary errors = String.concat "; " (List.map (Format.asprintf "%a" Response.pp_error) errors)

(* A reply; without data, its errors are a failure (the runners' error, so
   that the API's rules classify it: a rate limit, say). *)
let reply_jsont data =
  Jsont.map ~kind:"GraphQL response"
    ~dec:(fun (r : _ Response.reply) ->
      match r with
      | { data = None; errors = _ :: _ as errors } -> Jsont.Error.msg Jsont.Meta.none ("GraphQL errors: " ^ summary errors)
      | r -> r)
    ~enc:Fun.id (Response.reply_jsont data)

let var codec v = match Jsont.Json.encode codec v with Ok j -> j | Error e -> invalid_arg ("Graphql_select_openapi.var: " ^ e)

let op ?base_url ?(path = "/graphql") ?operation_name ?(variables = []) ?idempotent ~query data =
  (* A mutation is not sent again after a failure that may have been
     performed; a query is (a 502 or 504: GitHub's timeouts). *)
  let idempotent = match idempotent with Some b -> b | None -> not (S.Request.is_mutation query) in
  R.make ~meth:`POST ?base_url ~path ~idempotent
    ~body:(R.Json_body (Jsont.json, S.Request.to_json { query; variables; operation_name }))
    ~response:(R.Json (reply_jsont data)) ()

let data (r : _ Response.reply) = match r with { data = Some d; errors = [] } -> Ok d | { errors; _ } -> Error errors
let errors_of_body body = match R.decode_json Response.errors_jsont body with Ok l -> l | Error _ -> []

let rec errors (e : R.error) =
  match e with
  | Unexpected { body; _ } -> errors_of_body body
  | Rate_limited { error; _ } -> errors error
  | _ -> []

let header headers name =
  List.find_map (fun (k, v) -> if String.lowercase_ascii k = name then Some (String.trim v) else None) headers

let rate_limit_codes = [ "RATE_LIMITED"; "RATELIMITED"; "THROTTLED" ]

let classify ?(codes = rate_limit_codes) base ~now ~status ~headers body =
  let errs = if status >= 200 && status < 300 then errors_of_body body else [] in
  let remaining_zero =
    match Option.bind (header headers "x-ratelimit-remaining") float_of_string_opt with Some r -> r <= 0. | None -> false
  in
  if errs <> [] && (List.exists (fun (e : Response.error) -> match Response.code e with Some c -> List.mem c codes | None -> false) errs || remaining_zero) then
    let reset =
      Option.bind (Option.bind (header headers "x-ratelimit-reset") float_of_string_opt) (fun r ->
          if r < 1e9 then Some (now +. r) else Some r)
    in
    let delay =
      match R.Retry.retry_after ~now headers with
      | Some d -> Some d
      | None -> Option.map (fun r -> Float.max 0. (r -. now) +. 1.) reset
    in
    R.Retry.Rate_limit { delay; reset; minimum = None }
  else base ~now ~status ~headers body

(* Selections. *)

type failure = [ S.Error.t | `Failed of R.error ]

let failure (e : R.error) : failure =
  match e with Unexpected _ -> ( match errors e with [] -> `Failed e | l -> `Rejected l) | _ -> `Failed e

let failure_errors : failure -> _ = function `Failed e -> errors e | #S.Error.t as e -> S.Error.errors e

let pp_failure ppf : failure -> unit = function
  | `Failed e -> Format.fprintf ppf "request failed: %a" R.pp_error e
  | #S.Error.t as e -> S.Error.pp ppf e

let selection_op ~prepare ~idempotent ?base_url ?path ?compact ?operation_name sel =
  let (r : S.Request.t), decode = prepare ?compact ?operation_name sel in
  let o = op ?base_url ?path ?operation_name ~variables:r.variables ~idempotent ~query:r.query Jsont.json in
  match o.response with
  | R.Json c -> { o with response = R.Json (Jsont.map ~kind:"GraphQL response" ~dec:decode c) }

module Query = struct
  let op ?base_url ?path ?compact ?operation_name sel =
    selection_op ~prepare:S.Query.prepare ~idempotent:true ?base_url ?path ?compact ?operation_name sel
end

module Mutation = struct
  let op ?base_url ?path ?compact ?operation_name sel =
    selection_op ~prepare:S.Mutation.prepare ~idempotent:false ?base_url ?path ?compact ?operation_name sel
end

let result = function
  | Ok (Ok v) -> Ok v
  | Ok (Error (#S.Error.t as e)) -> Error (e :> failure)
  | Error e -> Error (failure e)

module Make (Runner : R.RUNNER) = struct
  let ( let* ) = Runner.Io.bind
  let run client op = Runner.Io.map result (Runner.run client op)

  let fold_connection client ?base_url ?path ?operation_name ?(variables = []) ?(cursor = "after") ~query data ~connection
      f acc =
    let rec page after acc =
      let variables =
        List.filter (fun (k, _) -> k <> cursor) variables
        @ match after with Some c -> [ (cursor, Jsont.Json.string c) ] | None -> []
      in
      let* r = Runner.run client (op ?base_url ?path ?operation_name ~variables ~query data) in
      match r with
      | Error e -> Runner.Io.return (Error (`Request e))
      | Ok { Response.errors = _ :: _ as errors; _ } -> Runner.Io.return (Error (`Graphql errors))
      | Ok { data = None; errors = [] } -> Runner.Io.return (Ok acc)
      | Ok { data = Some d; errors = [] } -> (
          let items, (info : S.Connection.page_info) = connection d in
          let* acc = f acc items in
          match info with
          | { has_next_page = true; end_cursor = Some c } when Some c <> after -> page (Some c) acc
          | _ -> Runner.Io.return (Ok acc))
    in
    page (List.find_map (fun (k, v) -> if k = cursor then Jsont.Json.decode Jsont.string v |> Result.to_option else None) variables) acc
end
