(* GraphQL over HTTP (GitHub's API v4): see the interface. *)

module R = Openapi_runtime

type location = { line : int; column : int }
type path_item = Field of string | Index of int

type error = {
  message : string;
  kind : string option;
  path : path_item list;
  locations : location list;
  extensions : Jsont.json option;
}

type 'a reply = { data : 'a option; errors : error list }
type page_info = { has_next_page : bool; end_cursor : string option }

let location_jsont =
  Jsont.Object.map ~kind:"location" (fun line column -> { line; column })
  |> Jsont.Object.mem "line" Jsont.int ~dec_absent:0 ~enc:(fun l -> l.line)
  |> Jsont.Object.mem "column" Jsont.int ~dec_absent:0 ~enc:(fun l -> l.column)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let path_item_jsont =
  let field = Jsont.map ~kind:"path item" ~dec:(fun s -> Field s) Jsont.string in
  let index = Jsont.map ~kind:"path item" ~dec:(fun i -> Index i) Jsont.int in
  Jsont.any ~kind:"path item" ~dec_string:field ~dec_number:index
    ~enc:(function
      | Field _ -> Jsont.map ~enc:(function Field s -> s | Index i -> string_of_int i) Jsont.string
      | Index _ -> Jsont.map ~enc:(function Index i -> i | Field _ -> 0) Jsont.int)
    ()

(* Lenient: absent or null lists are empty. *)
let list t = Jsont.map ~dec:(Option.value ~default:[]) ~enc:Option.some (Jsont.option (Jsont.list t))

let error_jsont =
  Jsont.Object.map ~kind:"GraphQL error" (fun message kind path locations extensions ->
      { message; kind = Option.join kind; path; locations; extensions = Option.join extensions })
  |> Jsont.Object.mem "message" Jsont.string ~dec_absent:"" ~enc:(fun e -> e.message)
  |> Jsont.Object.opt_mem "type" (Jsont.option Jsont.string) ~enc:(fun e -> Some e.kind)
  |> Jsont.Object.mem "path" (list path_item_jsont) ~dec_absent:[] ~enc:(fun e -> e.path)
  |> Jsont.Object.mem "locations" (list location_jsont) ~dec_absent:[] ~enc:(fun e -> e.locations)
  |> Jsont.Object.opt_mem "extensions" (Jsont.option Jsont.json) ~enc:(fun e -> Some e.extensions)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let errors_jsont =
  Jsont.Object.map ~kind:"GraphQL response" Fun.id
  |> Jsont.Object.mem "errors" (list error_jsont) ~dec_absent:[] ~enc:Fun.id
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let path_to_string path =
  String.concat "." (List.map (function Field f -> f | Index i -> string_of_int i) path)

let pp_error ppf e =
  Format.fprintf ppf "%s%s%s" e.message
    (match e.kind with Some k -> " (" ^ k ^ ")" | None -> "")
    (match e.path with [] -> "" | p -> " at " ^ path_to_string p)

let summary errors = String.concat "; " (List.map (Format.asprintf "%a" pp_error) errors)

(* A reply; without data, its errors are a failure (the runners' error, so
   that the API's rules classify it: a rate limit, say). *)
let reply_jsont data =
  Jsont.Object.map ~kind:"GraphQL response" (fun data errors -> (Option.join data, errors))
  |> Jsont.Object.opt_mem "data" (Jsont.option data) ~enc:(fun (d, _) -> Some d)
  |> Jsont.Object.mem "errors" (list error_jsont) ~dec_absent:[] ~enc:snd
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish
  |> Jsont.map ~kind:"GraphQL response"
       ~dec:(fun (data, errors) ->
         match (data, errors) with
         | None, _ :: _ -> Jsont.Error.msg Jsont.Meta.none ("GraphQL errors: " ^ summary errors)
         | data, errors -> { data; errors })
       ~enc:(fun r -> (r.data, r.errors))

(* A mutation is not sent again after a failure that may have been
   performed; a query is (a 502 or 504: GitHub's timeouts). *)
let is_mutation query =
  let n = String.length query in
  let rec skip i =
    if i >= n then i
    else
      match query.[i] with
      | ' ' | '\t' | '\n' | '\r' | ',' -> skip (i + 1)
      | '#' -> ( match String.index_from_opt query i '\n' with Some j -> skip (j + 1) | None -> n)
      | _ -> i
  in
  let i = skip 0 in
  i + 8 <= n && String.sub query i 8 = "mutation"

let var codec v = match Jsont.Json.encode codec v with Ok j -> j | Error e -> invalid_arg ("Openapi_graphql.var: " ^ e)

let request_jsont =
  Jsont.Object.map ~kind:"GraphQL request" (fun query variables operation_name -> (query, variables, operation_name))
  |> Jsont.Object.mem "query" Jsont.string ~enc:(fun (q, _, _) -> q)
  |> Jsont.Object.opt_mem "variables" (Jsont.Object.as_string_map Jsont.json) ~enc:(fun (_, v, _) -> v)
  |> Jsont.Object.opt_mem "operationName" Jsont.string ~enc:(fun (_, _, o) -> o)
  |> Jsont.Object.finish

let op ?base_url ?(path = "/graphql") ?operation_name ?(variables = []) ?idempotent ~query data =
  let variables =
    match variables with
    | [] -> None
    | l -> Some (List.fold_left (fun m (k, v) -> R.String_map.add k v m) R.String_map.empty l)
  in
  let idempotent = match idempotent with Some b -> b | None -> not (is_mutation query) in
  R.make ~meth:`POST ?base_url ~path ~idempotent
    ~body:(R.Json_body (request_jsont, (query, variables, operation_name)))
    ~response:(R.Json (reply_jsont data)) ()

let data r = match r with { data = Some d; errors = [] } -> Ok d | { errors; _ } -> Error errors

let errors_of_body body = match R.decode_json errors_jsont body with Ok l -> l | Error _ -> []

let rec errors (e : R.error) =
  match e with
  | Unexpected { body; _ } -> errors_of_body body
  | Rate_limited { error; _ } -> errors error
  | _ -> []

let header headers name =
  List.find_map (fun (k, v) -> if String.lowercase_ascii k = name then Some (String.trim v) else None) headers

let classify base ~now ~status ~headers body =
  let errs = if status >= 200 && status < 300 then errors_of_body body else [] in
  let remaining_zero =
    match Option.bind (header headers "x-ratelimit-remaining") float_of_string_opt with Some r -> r <= 0. | None -> false
  in
  if errs <> [] && (List.exists (fun e -> e.kind = Some "RATE_LIMITED") errs || remaining_zero) then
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

let page_info_jsont =
  Jsont.Object.map ~kind:"pageInfo" (fun has_next_page end_cursor -> { has_next_page; end_cursor = Option.join end_cursor })
  |> Jsont.Object.mem "hasNextPage" Jsont.bool ~dec_absent:false ~enc:(fun p -> p.has_next_page)
  |> Jsont.Object.opt_mem "endCursor" (Jsont.option Jsont.string) ~enc:(fun p -> Some p.end_cursor)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let connection_jsont node =
  Jsont.Object.map ~kind:"connection" (fun nodes page_info -> (List.filter_map Fun.id nodes, page_info))
  |> Jsont.Object.mem "nodes" (list (Jsont.option node)) ~dec_absent:[] ~enc:(fun (n, _) -> List.map Option.some n)
  |> Jsont.Object.mem "pageInfo" page_info_jsont ~dec_absent:{ has_next_page = false; end_cursor = None } ~enc:snd
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

module Make (Runner : R.RUNNER) = struct
  let ( let* ) = Runner.Io.bind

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
      | Ok { errors = _ :: _ as errors; _ } -> Runner.Io.return (Error (`Graphql errors))
      | Ok { data = None; errors = [] } -> Runner.Io.return (Ok acc)
      | Ok { data = Some d; errors = [] } -> (
          let items, info = connection d in
          let* acc = f acc items in
          match info with
          | { has_next_page = true; end_cursor = Some c } when Some c <> after -> page (Some c) acc
          | _ -> Runner.Io.return (Ok acc))
    in
    page (List.find_map (fun (k, v) -> if k = cursor then Jsont.Json.decode Jsont.string v |> Result.to_option else None) variables) acc
end
