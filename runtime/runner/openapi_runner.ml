(* What the runners share: errors, HTTP requests and responses, retries,
   redirects, pacing, the response cache, logs, settings, and the APIs
   they are instantiated with. *)

open Openapi_runtime

(* Errors *)

type message = {
  code : int;
  message : string;
  documentation_url : string option;
}

type error =
  | Api of { status : int; errors : message list; messages : message list }
  | Status of {
      status : int;
      kind : string option;
      message : string;
      code : string option;
      param : string option;
      details : (string * string) list;
      body : string;
    }
  | Unexpected of { status : int; reason : string; body : string }
  | Redirected of { status : int; location : string; body : string }
  | Transport of string
  | Runtime of string
  | Rate_limited of {
      error : error;
      retry_after : float option;
      reset : float option;
      headers : (string * string) list;
    }
  | Page_cycle of {
      path : string;
      query : (string * string) list;
      cursor : (string * string) option;
    }
  | Poll_timeout of { path : string; waited : float }
  | Deadline of { path : string; waited : float }

(* The headers that say how a client is rate limited, or identify a
   request: x-ratelimit-*, anthropic-ratelimit-*, ratelimit-*,
   retry-after(-ms), request ids (x-github-request-id, request-id, ...),
   cf-ray. Names in lowercase. *)
let rate_limit_headers headers =
  let contains ~sub s =
    let n = String.length sub and m = String.length s in
    let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
    go 0
  in
  List.filter_map
    (fun (k, v) ->
      let k = String.lowercase_ascii k in
      if
        contains ~sub:"ratelimit" k
        || contains ~sub:"rate-limit" k
        || String.starts_with ~prefix:"retry-after" k
        || contains ~sub:"request-id" k
        || contains ~sub:"requestid" k
        || k = "cf-ray"
      then Some (k, v)
      else None)
    headers

(* Days since 1970-01-01 of a date of the proleptic Gregorian calendar, and
   back (H. Hinnant's days_from_civil and civil_from_days). *)
let days_from_civil y m d =
  let y = if m <= 2 then y - 1 else y in
  let era = (if y >= 0 then y else y - 399) / 400 in
  let yoe = y - (era * 400) in
  let mp = (m + 9) mod 12 in
  let doy = (((153 * mp) + 2) / 5) + d - 1 in
  let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
  (era * 146097) + doe - 719468

let civil_from_days z =
  let z = z + 719468 in
  let era = (if z >= 0 then z else z - 146096) / 146097 in
  let doe = z - (era * 146097) in
  let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
  let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
  let mp = ((5 * doy) + 2) / 153 in
  let d = doy - (((153 * mp) + 2) / 5) + 1 in
  let m = if mp < 10 then mp + 3 else mp - 9 in
  ((yoe + (era * 400) + if m <= 2 then 1 else 0), m, d)

(* A time (seconds since the epoch) in UTC, ISO 8601. Floats: wasm_of_ocaml's
   ints are 31-bit. *)
let utc t =
  if (not (Float.is_finite t)) || t < 0. || t > 253402300799. then
    Printf.sprintf "%.0f" t
  else
    let days = Float.to_int (Float.floor (t /. 86400.)) in
    let secs = Float.to_int (t -. (Float.of_int days *. 86400.)) in
    let y, m, d = civil_from_days days in
    Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02dZ" y m d (secs / 3600)
      (secs / 60 mod 60)
      (secs mod 60)

let message_jsont =
  Jsont.Object.map ~kind:"message" (fun code message documentation_url ->
      { code; message; documentation_url })
  |> Jsont.Object.mem "code" Jsont.int ~enc:(fun m -> m.code)
  |> Jsont.Object.mem "message" Jsont.string ~enc:(fun m -> m.message)
  |> Jsont.Object.mem "documentation_url" (Jsont.option Jsont.string)
       ~dec_absent:None ~enc_omit:Option.is_none ~enc:(fun m ->
         m.documentation_url)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let failure_jsont =
  let raw =
    Jsont.Object.map ~kind:"failure" (fun success errors messages ->
        (success, errors, messages))
    |> Jsont.Object.mem "success" (Jsont.option Jsont.bool) ~dec_absent:None
         ~enc_omit:Option.is_none ~enc:(fun (s, _, _) -> s)
    |> Jsont.Object.mem "errors"
         (Jsont.option (Jsont.list message_jsont))
         ~dec_absent:None ~enc_omit:Option.is_none
         ~enc:(fun (_, e, _) -> e)
    |> Jsont.Object.mem "messages"
         (Jsont.option (Jsont.list message_jsont))
         ~dec_absent:None ~enc_omit:Option.is_none
         ~enc:(fun (_, _, m) -> m)
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
  in
  Jsont.map ~kind:"failure"
    ~dec:(fun (success, errors, messages) ->
      if success = Some false || errors <> None then
        (Option.value ~default:[] errors, Option.value ~default:[] messages)
      else Jsont.Error.msg Jsont.Meta.none "not an error list")
    ~enc:(fun (errors, messages) -> (Some false, Some errors, Some messages))
    raw

let rec pp_error ppf = function
  | Api { status; errors; _ } ->
      Format.fprintf ppf "HTTP %d" status;
      List.iter
        (fun m -> Format.fprintf ppf "; error %d: %s" m.code m.message)
        errors
  | Status { status; kind; message; code; param; _ } ->
      let opt prefix = function Some v -> prefix ^ v | None -> "" in
      Format.fprintf ppf "HTTP %d%s%s%s: %s" status (opt ", " kind)
        (opt ", code " code) (opt ", param " param) message
  | Unexpected { status; reason; _ } ->
      Format.fprintf ppf "HTTP %d, unexpected response: %s" status reason
  | Redirected { status; location; _ } ->
      Format.fprintf ppf "HTTP %d, redirect to %s not followed" status location
  | Transport msg -> Format.fprintf ppf "transport error: %s" msg
  | Runtime msg -> Format.fprintf ppf "%s" msg
  | Rate_limited { error; retry_after; reset; _ } ->
      Format.fprintf ppf "%a (rate limited%s%s)" pp_error error
        (match reset with Some r -> "; resets at " ^ utc r | None -> "")
        (match retry_after with
        | Some d -> Printf.sprintf "; retry after %.0fs" (Float.ceil d)
        | None -> "")
  | Page_cycle { path; query; _ } ->
      Format.fprintf ppf
        "pages: the request for the next page, %s%s, was already sent" path
        (if query = [] then ""
         else
           "?" ^ String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) query))
  | Poll_timeout { path; waited } ->
      Format.fprintf ppf "polling %s: not done after %.1f s" path waited
  | Deadline { path; waited } ->
      Format.fprintf ppf "%s: its deadline passed, after %.1f s" path waited

(* Transports *)

type auth = Token of string | Headers of (string * string) list

(* A default Content-Type or User-Agent is dropped: [to_http] gives the
   body's and the computed one, which it would replace once merged. *)
let with_headers defaults auth =
  let defaults =
    List.filter
      (fun (k, _) ->
        not
          (List.mem (String.lowercase_ascii k) [ "content-type"; "user-agent" ]))
      defaults
  in
  match defaults with
  | [] -> auth
  | _ ->
      let given =
        match auth with
        | Token t -> [ ("Authorization", "Bearer " ^ t) ]
        | Headers h -> h
      in
      let set = List.map (fun (k, _) -> String.lowercase_ascii k) given in
      Headers
        (given
        @ List.filter
            (fun (k, _) -> not (List.mem (String.lowercase_ascii k) set))
            defaults)

type http_request = {
  meth : string;
  url : string;
  headers : (string * string) list;
  body : string option;
}

let query_encode s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' | '~' ->
          Buffer.add_char b c
      | c -> Printf.bprintf b "%%%02X" (Char.code c))
    s;
  Buffer.contents b

(* "%%VERSION_NUM%%" is replaced by dune subst in releases. *)
let version =
  let v = "%%VERSION_NUM%%" in
  if String.length v >= 2 && String.sub v 0 2 = "%%" then "dev" else v

let default_user_agent =
  Printf.sprintf "ocaml-openapi/%s (OCaml %s)" version Sys.ocaml_version

let strip_trailing_slash s =
  let rec go i =
    if i > 0 && s.[i - 1] = '/' then go (i - 1) else String.sub s 0 i
  in
  go (String.length s)

let to_http ~base_url ?(agent = default_user_agent) ?user_agent ~auth
    (op : _ op) =
  let meth =
    match op.meth with
    | `GET -> "GET"
    | `POST -> "POST"
    | `PUT -> "PUT"
    | `PATCH -> "PATCH"
    | `DELETE -> "DELETE"
  in
  let query =
    match op.query with
    | [] -> ""
    | q ->
        "?"
        ^ String.concat "&"
            (List.map (fun (k, v) -> query_encode k ^ "=" ^ query_encode v) q)
  in
  let auth_headers =
    match auth with
    | Token t -> [ ("Authorization", "Bearer " ^ t) ]
    | Headers h -> h
  in
  let body, content_type =
    match op.body with
    | None -> (None, [])
    | Some (Json_body (t, v)) -> (
        match Tagged.protect (fun () -> Jsont_bytesrw.encode_string' t v) with
        | Ok s -> (Some s, [ ("Content-Type", "application/json") ])
        | Error e ->
            invalid_arg
              ("Openapi_runner.to_http: " ^ Openapi_runtime.json_error e))
    | Some (Raw_body { content_type; data }) ->
        (Some data, [ ("Content-Type", content_type) ])
    | Some (Multipart_body parts) ->
        let content_type, data = Multipart.encode parts in
        (Some data, [ ("Content-Type", content_type) ])
    | Some (Form_body fields) ->
        ( Some
            (String.concat "&"
               (List.map
                  (fun (k, v) -> query_encode k ^ "=" ^ query_encode v)
                  fields)),
          [ ("Content-Type", "application/x-www-form-urlencoded") ] )
  in
  (* An operation's header (e.g. a Content-Type parameter) replaces the
     credentials' and the default ones; a credentials' header (Headers)
     replaces a default one. *)
  let names l = List.map (fun (k, _) -> String.lowercase_ascii k) l in
  let without l hs =
    List.filter
      (fun (k, _) -> not (List.mem (String.lowercase_ascii k) (names l)))
      hs
  in
  let auth_headers = without op.headers auth_headers in
  let content_type = without (op.headers @ auth_headers) content_type in
  let user_agent =
    without
      (op.headers @ auth_headers)
      [
        ( "User-Agent",
          match user_agent with Some app -> app ^ " " ^ agent | None -> agent );
      ]
  in
  let headers = auth_headers @ content_type @ user_agent @ op.headers in
  List.iter
    (fun (k, v) ->
      check_header_name ~what:"Openapi_runner.to_http" k;
      check_header_value ~what:"Openapi_runner.to_http" v)
    headers;
  let base_url = strip_trailing_slash base_url in
  { meth; url = base_url ^ op.path ^ query; headers; body }

(* What errors keep of a body, and of a decoding error (jsont styles its
   messages with ANSI escapes, which do not belong in logs). *)
let max_error_body = 65536

let error_body body =
  if String.length body <= max_error_body then body
  else String.sub body 0 max_error_body

let unexpected ~status ~reason body =
  Unexpected { status; reason = plain reason; body = error_body body }

(* A redirect: one of these statuses, with a Location. A 304 is not one,
   nor a 308 without Location, as Google's resumable uploads answer. *)
let redirect_location ~status headers =
  if List.mem status [ 301; 302; 303; 307; 308 ] then
    Option.map snd
      (List.find_opt
         (fun (k, _) -> String.lowercase_ascii k = "location")
         headers)
  else None

let redirected ~status ~location body =
  Redirected { status; location; body = error_body body }

(* The general forms of error bodies: {"error": {"type": T, "message": M}}
   (Anthropic's, among others; a top-level "message" if the error object
   has none), {"error": M}, {"message": M}, and FastAPI's {"detail": M}. *)
let status_error ~status body =
  let mem k = function
    | Jsont.Object (m, _) ->
        List.find_map (fun ((n, _), v) -> if n = k then Some v else None) m
    | _ -> None
  in
  let str = function Some (Jsont.String (s, _)) -> Some s | _ -> None in
  match
    Tagged.protect (fun () -> Jsont_bytesrw.decode_string Jsont.json body)
  with
  | Error _ -> None
  | Ok j -> (
      let top =
        match str (mem "message" j) with
        | Some m -> Some m
        | None -> str (mem "detail" j)
      in
      let plain message = (None, message, None, None, []) in
      let found =
        match mem "error" j with
        | Some (Jsont.Object (members, _) as e) -> (
            match (str (mem "message" e), top) with
            | Some m, _ | None, Some m ->
                (* A string or integer code; a null or absent one is none. *)
                let code =
                  match mem "code" e with
                  | Some (Jsont.String (s, _)) -> Some s
                  | Some (Jsont.Number (f, _)) when Float.is_integer f ->
                      Some (Printf.sprintf "%.0f" f)
                  | _ -> None
                in
                let details =
                  List.filter_map
                    (fun ((n, _), v) ->
                      match v with
                      | Jsont.String (s, _)
                        when not
                               (List.mem n
                                  [ "type"; "message"; "code"; "param" ]) ->
                          Some (n, s)
                      | _ -> None)
                    members
                in
                Some (str (mem "type" e), m, code, str (mem "param" e), details)
            | None, None -> None)
        | Some (Jsont.String (m, _)) -> Some (plain m)
        | _ -> (
            (* Shopify's {"errors": "Not Found"}, and its 400's
               {"errors": {"query": "Required parameter missing or
               invalid"}}: a message for each member that is a string or a
               list of strings. *)
            match mem "errors" j with
            | Some (Jsont.String (m, _)) -> Some (plain m)
            | Some (Jsont.Object (members, _)) -> (
                let messages =
                  List.concat_map
                    (fun ((n, _), v) ->
                      match v with
                      | Jsont.String (s, _) -> [ n ^ ": " ^ s ]
                      | Jsont.Array (l, _) ->
                          List.filter_map
                            (function
                              | Jsont.String (s, _) -> Some (n ^ ": " ^ s)
                              | _ -> None)
                            l
                      | _ -> [])
                    members
                in
                match messages with
                | [] -> Option.map plain top
                | l -> Some (plain (String.concat "; " l)))
            | _ -> Option.map plain top)
      in
      match found with
      | Some (kind, message, code, param, details) ->
          Some
            (Status
               {
                 status;
                 kind;
                 message;
                 code;
                 param;
                 details;
                 body = error_body body;
               })
      | None -> None)

(* The query of the URL of a Link header's rel="next" entry
   (<https://api.github.com/repos/o/r/issues?per_page=2&page=3>; rel="next"):
   entries are <URL> then parameters, URLs may hold commas. *)
let link_next link =
  let n = String.length link in
  let rec entries i acc =
    match String.index_from_opt link i '<' with
    | None -> List.rev acc
    | Some a -> (
        match String.index_from_opt link a '>' with
        | None -> List.rev acc
        | Some b ->
            let url = String.sub link (a + 1) (b - a - 1) in
            let next_lt =
              match String.index_from_opt link b '<' with
              | Some c -> c
              | None -> n
            in
            let attrs = String.sub link (b + 1) (next_lt - b - 1) in
            entries next_lt ((url, attrs) :: acc))
  in
  List.find_map
    (fun (url, attrs) ->
      let is_next =
        List.exists
          (fun a ->
            match String.index_opt a '=' with
            | Some k
              when String.lowercase_ascii (String.trim (String.sub a 0 k))
                   = "rel" ->
                (* Relation types are case-insensitive (RFC 8288). *)
                let v =
                  String.lowercase_ascii
                    (String.sub a (k + 1) (String.length a - k - 1))
                in
                List.mem "next"
                  (String.split_on_char ' '
                     (String.trim
                        (String.map (function '"' | ',' -> ' ' | c -> c) v)))
            | _ -> false)
          (String.split_on_char ';' attrs)
      in
      (* The query, without a fragment. *)
      let url =
        match String.index_opt url '#' with
        | Some f -> String.sub url 0 f
        | None -> url
      in
      if not is_next then None
      else
        Option.map
          (fun q -> String.sub url (q + 1) (String.length url - q - 1))
          (String.index_opt url '?'))
    (entries 0 [])

let of_http : type a.
    ?headers:(string * string) list ->
    a op ->
    status:int ->
    string ->
    (a, error) result =
 fun ?(headers = []) op ~status body ->
  match op.response with
  | Exists when status = 404 -> Ok false
  | _ -> (
      let redirect =
        match op.response with
        | Raw -> status >= 300 && status < 400
        | _ -> false
      in
      (* An empty 2xx body (a 204, or a 200 declared without content beside
     one with) decodes as null. *)
      let json_body = if String.trim body = "" then "null" else body in
      if (status >= 200 && status < 300) || redirect then
        match op.response with
        | Json t -> (
            match decode_json t json_body with
            | Ok v -> Ok v
            | Error reason -> Error (unexpected ~status ~reason body))
        | Text -> Ok body
        | Empty -> Ok ()
        | Exists -> Ok true
        | Raw ->
            Ok
              {
                status;
                headers =
                  List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers;
                body;
              }
        | Link_page (t, member) -> (
            (* Lenient, as list pages: no list (or null) is an empty one. *)
            let items_jsont =
              Jsont.map ~dec:(Option.value ~default:[]) ~enc:Option.some
                (Jsont.option (Jsont.list t))
            in
            let decoded =
              match member with
              | None ->
                  Result.map
                    (fun items -> (items, None))
                    (decode_json items_jsont json_body)
              | Some name ->
                  (* The list inside an object, with maybe its total count. *)
                  let wrapped =
                    Jsont.Object.map (fun items total ->
                        (items, Option.join total))
                    |> Jsont.Object.mem name items_jsont ~dec_absent:[] ~enc:fst
                    |> Jsont.Object.opt_mem "total_count"
                         (Jsont.option Jsont.int) ~enc:(fun (_, t) -> Some t)
                    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
                  in
                  decode_json
                    (Jsont.map
                       ~dec:(Option.value ~default:([], None))
                       ~enc:Option.some (Jsont.option wrapped))
                    json_body
            in
            match decoded with
            | Error reason -> Error (unexpected ~status ~reason body)
            | Ok (items, total_count) ->
                (* Several Link headers are one list (RFC 9110, 5.3). *)
                let link =
                  match
                    List.filter_map
                      (fun (k, v) ->
                        if String.lowercase_ascii k = "link" then Some v
                        else None)
                      headers
                  with
                  | [] -> None
                  | l -> Some (String.concat ", " l)
                in
                let cursor = Option.bind link link_next in
                let raw =
                  match decode_json Jsont.json json_body with
                  | Ok j -> j
                  | Error _ -> Jsont.Json.null ()
                in
                Ok
                  {
                    items;
                    info =
                      Some
                        {
                          page = None;
                          per_page = None;
                          count = Some (List.length items);
                          total_count;
                          total_pages = None;
                          cursor;
                          raw;
                        };
                  })
      else
        match redirect_location ~status headers with
        | Some location -> Error (redirected ~status ~location body)
        | None -> (
            match decode_json failure_jsont body with
            | Ok (errors, messages) -> (
                let api = Api { status; errors; messages } in
                (* An empty error list: maybe another form ({"success": false,
           "error": ...}). *)
                match (errors, messages) with
                | [], [] -> (
                    match status_error ~status body with
                    | Some e -> Error e
                    | None -> Error api)
                | _ -> Error api)
            | Error reason -> (
                match status_error ~status body with
                | Some e -> Error e
                | None -> Error (unexpected ~status ~reason body))))

exception Error of error

(* Pages: the queries of the requests sent, sorted, as next_page changes
   only the query. *)
module Queries = Set.Make (struct
  type t = (string * string) list

  let compare = compare
end)

type pages_sent = Queries.t

let key (op : _ Openapi_runtime.op) = List.sort compare op.query
let first_page op = Queries.singleton (key op)

(* The parameter of the query that selects the page, and its value. *)
let cursor (op : _ Openapi_runtime.op) =
  let p = op.paging in
  List.find_map
    (fun param ->
      Option.bind param (fun name ->
          Option.map (fun v -> (name, v)) (List.assoc_opt name op.query)))
    [ p.cursor_param; p.page_param; p.offset_param; Option.map fst p.backward ]

let page_sent sent (op : _ Openapi_runtime.op) =
  let k = key op in
  if Queries.mem k sent then
    raise
      (Error
         (Page_cycle { path = op.path; query = op.query; cursor = cursor op }));
  Queries.add k sent

let follow_page sent op p =
  match Openapi_runtime.next_page op p with
  | None -> None
  | Some next -> Some (next, page_sent sent next)

let () =
  Printexc.register_printer (function
    | Error e -> Some (Format.asprintf "API error: %a" pp_error e)
    | _ -> None)

module Retry = struct
  type t = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
    max_elapsed : float option;
  }

  let default =
    {
      max_retries = 2;
      initial_delay = 0.5;
      max_delay = 8.;
      max_retry_after = 60.;
      rate_limit_delay = None;
      max_elapsed = None;
    }

  let none = { default with max_retries = 0 }

  let make ?(max_retries = default.max_retries)
      ?(initial_delay = default.initial_delay) ?(max_delay = default.max_delay)
      ?(max_retry_after = default.max_retry_after) ?rate_limit_delay
      ?max_elapsed () =
    if max_retries < 0 then
      invalid_arg "Openapi_runner.Retry.make: max_retries < 0";
    if not (initial_delay >= 0.) then
      invalid_arg "Openapi_runner.Retry.make: initial_delay < 0";
    if not (max_delay >= 0.) then
      invalid_arg "Openapi_runner.Retry.make: max_delay < 0";
    if not (max_retry_after >= 0.) then
      invalid_arg "Openapi_runner.Retry.make: max_retry_after < 0";
    (match rate_limit_delay with
    | Some d when not (d >= 0.) ->
        invalid_arg "Openapi_runner.Retry.make: rate_limit_delay < 0"
    | _ -> ());
    (match max_elapsed with
    | Some d when not (d >= 0.) ->
        invalid_arg "Openapi_runner.Retry.make: max_elapsed < 0"
    | _ -> ());
    {
      max_retries;
      initial_delay;
      max_delay;
      max_retry_after;
      rate_limit_delay;
      max_elapsed;
    }

  let months =
    [
      "Jan";
      "Feb";
      "Mar";
      "Apr";
      "May";
      "Jun";
      "Jul";
      "Aug";
      "Sep";
      "Oct";
      "Nov";
      "Dec";
    ]

  let days_in_month y m =
    match m with
    | 1 | 3 | 5 | 7 | 8 | 10 | 12 -> 31
    | 4 | 6 | 9 | 11 -> 30
    | 2 -> if (y mod 4 = 0 && y mod 100 <> 0) || y mod 400 = 0 then 29 else 28
    | _ -> 0

  (* An HTTP date (IMF-fixdate, "Sun, 06 Nov 1994 08:49:37 GMT"), as
     seconds since the epoch. Floats: wasm_of_ocaml's ints are 31-bit. *)
  let http_date s =
    try
      Scanf.sscanf (String.trim s) "%_s %d %s %d %d:%d:%d GMT%!"
        (fun d mon y h mi sec ->
          let rec index i = function
            | [] -> None
            | m :: r -> if m = mon then Some i else index (i + 1) r
          in
          match index 1 months with
          | Some m
            when y >= 1970 && y <= 9999 && d >= 1
                 && d <= days_in_month y m
                 && h >= 0 && h <= 23 && mi >= 0 && mi <= 59 && sec >= 0
                 && sec <= 60 ->
              Some
                ((float (days_from_civil y m d) *. 86400.)
                +. float ((h * 3600) + (mi * 60) + sec))
          | _ -> None)
    with _ -> None

  let header headers name =
    Option.map snd
      (List.find_opt (fun (k, _) -> String.lowercase_ascii k = name) headers)

  (* Decimal numbers only (not "0x10" or "1e3", which float_of_string
     takes). *)
  let number v =
    let v = String.trim v in
    let digits_or_dot =
      String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.') v
    in
    if v <> "" && v.[0] <> '.' && digits_or_dot then float_of_string_opt v
    else None

  let non_negative d = if Float.is_finite d && d >= 0. then Some d else None

  (* retry-after-ms (milliseconds), then Retry-After: seconds, or an HTTP
     date (with [now]). *)
  let retry_after ?now headers =
    let from_ms =
      Option.bind
        (Option.bind (header headers "retry-after-ms") number)
        (fun ms -> non_negative (ms /. 1000.))
    in
    match from_ms with
    | Some _ as d -> d
    | None -> (
        match header headers "retry-after" with
        | None -> None
        | Some v -> (
            match number v with
            | Some d -> non_negative d
            | None -> (
                match (now, http_date v) with
                | Some now, Some t -> Some (Float.max 0. (t -. now))
                | _ -> None)))

  type verdict =
    | Fail
    | Retry of { delay : float option; safe : bool }
    | Rate_limit of {
        delay : float option;
        reset : float option;
        minimum : float option;
      }

  (* GitHub's secondary limits say so in their message. *)
  let secondary_limit body =
    let body = String.lowercase_ascii body in
    let contains sub =
      let n = String.length sub and m = String.length body in
      let rec go i = i + n <= m && (String.sub body i n = sub || go (i + 1)) in
      go 0
    in
    contains "secondary rate limit" || contains "abuse detection"

  (* A rate limit's header: x-ratelimit-NAME (GitHub's), or else
     RateLimit-NAME (the IETF draft's). *)
  let limit_header headers name =
    match header headers ("x-ratelimit-" ^ name) with
    | Some v -> Some v
    | None -> header headers ("ratelimit-" ^ name)

  (* x-ratelimit-reset: epoch seconds (GitHub's); small values (before
     2001) are seconds from now, as the IETF draft's RateLimit-Reset. *)
  let reset_time ~now headers =
    Option.bind
      (Option.bind (limit_header headers "reset") number)
      (fun r -> if r < 1e9 then Some (now +. r) else Some r)

  (* A second after the reset: the reset is in whole seconds, and clocks
     differ. *)
  let reset_margin = 1.

  (* GitHub's guidance after a secondary limit without Retry-After. *)
  let secondary_limit_delay = 60.

  (* A 429, or (with [forbidden]) a 403 with rate-limit evidence, as a
     Rate_limit verdict. *)
  let rate_limited ~forbidden ~now ~status ~headers body =
    let exhausted =
      match Option.bind (limit_header headers "remaining") number with
      | Some r -> r <= 0.
      | None -> false
    in
    let server_delay = retry_after ~now headers in
    let secondary = secondary_limit body in
    if
      status = 429
      || forbidden && status = 403
         && (exhausted || server_delay <> None || secondary)
    then
      (* The reset, when the limit is reached: a 429 says so without
         x-ratelimit-remaining. *)
      let reached =
        exhausted || (status = 429 && limit_header headers "remaining" = None)
      in
      let reset = if reached then reset_time ~now headers else None in
      let delay =
        match (server_delay, reset) with
        | Some _, _ -> server_delay
        | None, Some r -> Some (Float.max 0. (r -. now) +. reset_margin)
        | None, None -> None
      in
      let minimum =
        if secondary && delay = None then Some secondary_limit_delay else None
      in
      Some (Rate_limit { delay; reset; minimum })
    else None

  let classify ?(conflict = false) ~now ~status ~headers body =
    match rate_limited ~forbidden:false ~now ~status ~headers body with
    | Some v -> v
    | None ->
        if status = 408 || status >= 500 then
          Retry { delay = retry_after ~now headers; safe = false }
        else if status = 409 && conflict then
          Retry { delay = retry_after ~now headers; safe = true }
        else Fail

  let forbidden_rate_limits base ~now ~status ~headers body =
    match status with
    | 403 -> (
        match rate_limited ~forbidden:true ~now ~status ~headers body with
        | Some v -> v
        | None -> base ~now ~status ~headers body)
    | _ -> base ~now ~status ~headers body

  let should_retry_header name base ~now ~status ~headers body =
    let name = String.lowercase_ascii name in
    let said =
      match
        List.find_opt (fun (k, _) -> String.lowercase_ascii k = name) headers
      with
      | Some (_, v) -> (
          match String.lowercase_ascii (String.trim v) with
          | "true" -> Some true
          | "false" -> Some false
          | _ -> None)
      | None -> None
    in
    match (said, rate_limited ~forbidden:false ~now ~status ~headers body) with
    | Some false, _ -> Fail
    | Some true, Some v -> v
    | Some true, None -> Retry { delay = retry_after ~now headers; safe = true }
    | None, _ -> base ~now ~status ~headers body

  let retry_error_codes codes base ~now ~status ~headers body =
    match base ~now ~status ~headers body with
    | Fail when status >= 400 && status < 500 -> (
        match status_error ~status body with
        | Some (Status { code = Some c; _ }) when List.mem c codes ->
            Retry { delay = retry_after ~now headers; safe = true }
        | _ -> Fail)
    | v -> v

  type rules = {
    classify :
      now:float ->
      status:int ->
      headers:(string * string) list ->
      string ->
      verdict;
    rate_limit_delay : float;
    retry_all_methods : bool;
    idempotency_key : string option;
  }

  let default_rules =
    {
      classify =
        (fun ~now ~status ~headers body -> classify ~now ~status ~headers body);
      rate_limit_delay = 0.;
      retry_all_methods = false;
      idempotency_key = None;
    }

  (* GraphQL's rate limits come as a 2xx whose errors say so: by their
     code, [extensions.code], or GitHub's top-level [type]. *)
  let graphql_rate_limit_codes = [ "RATE_LIMITED"; "RATELIMITED"; "THROTTLED" ]

  (* The errors of a GraphQL response: each one's code ([None] if it has
     none) and message ([""] if none); [[]] if it has no errors, or is not
     JSON. *)
  let graphql_errors body =
    let str k mems =
      match Jsont.Json.find_mem k mems with
      | Some (_, Jsont.String (s, _)) -> Some s
      | _ -> None
    in
    match
      Tagged.protect (fun () -> Jsont_bytesrw.decode_string Jsont.json body)
    with
    | Ok (Jsont.Object (mems, _)) -> (
        match Jsont.Json.find_mem "errors" mems with
        | Some (_, Jsont.Array (errors, _)) ->
            List.map
              (function
                | Jsont.Object (e, _) ->
                    let code =
                      match Jsont.Json.find_mem "extensions" e with
                      | Some (_, Jsont.Object (x, _)) when str "code" x <> None
                        ->
                          str "code" x
                      | _ -> str "type" e
                    in
                    (code, Option.value (str "message" e) ~default:"")
                | _ -> (None, ""))
              errors
        | _ -> [])
    | _ -> []

  (* Shopify's wait after a THROTTLED: the time its bucket takes to hold
     the query's requested cost again, from the response's
     [extensions.cost]: [requestedQueryCost], and in [throttleStatus],
     [currentlyAvailable] points, restored at [restoreRate] a second. None
     when the bucket holds the cost already, or never will: the rules'
     minimum delay then applies. *)
  let throttle_delay body =
    let mem k = function
      | Jsont.Object (mems, _) -> Option.map snd (Jsont.Json.find_mem k mems)
      | _ -> None
    in
    let num k j =
      match mem k j with Some (Jsont.Number (n, _)) -> Some n | _ -> None
    in
    match
      Tagged.protect (fun () -> Jsont_bytesrw.decode_string Jsont.json body)
    with
    | Ok j -> (
        let cost = Option.bind (mem "extensions" j) (mem "cost") in
        let throttle = Option.bind cost (mem "throttleStatus") in
        match
          ( Option.bind cost (num "requestedQueryCost"),
            Option.bind throttle (num "maximumAvailable"),
            Option.bind throttle (num "currentlyAvailable"),
            Option.bind throttle (num "restoreRate") )
        with
        | Some requested, Some maximum, Some available, Some rate
          when rate > 0. && requested <= maximum && requested > available ->
            Some ((requested -. available) /. rate)
        | _ -> None)
    | Error _ -> None

  let graphql_rate_limits ?(codes = graphql_rate_limit_codes) base ~now ~status
      ~headers body =
    let errors =
      if status >= 200 && status < 300 then graphql_errors body else []
    in
    let exhausted =
      match Option.bind (limit_header headers "remaining") number with
      | Some r -> r <= 0.
      | None -> false
    in
    let coded =
      List.exists
        (function Some c, _ -> List.mem c codes | None, _ -> false)
        errors
    in
    (* GitHub's secondary limits, by their message, as with a 403. *)
    let secondary = List.exists (fun (_, m) -> secondary_limit m) errors in
    if errors <> [] && (exhausted || coded || secondary) then
      (* The reset is the primary limit's: not the time to wait after a
         secondary limit only, but at least a minute. *)
      let reset =
        if exhausted || not secondary then reset_time ~now headers else None
      in
      let delay =
        match retry_after ~now headers with
        | Some d -> Some d
        | None -> (
            match reset with
            | Some r -> Some (Float.max 0. (r -. now) +. reset_margin)
            | None -> if coded then throttle_delay body else None)
      in
      let minimum =
        if secondary && delay = None then Some secondary_limit_delay else None
      in
      Rate_limit { delay; reset; minimum }
    else base ~now ~status ~headers body

  let github_rules =
    {
      default_rules with
      classify = forbidden_rate_limits default_rules.classify;
      rate_limit_delay = 60.;
    }

  let transport = Retry { delay = None; safe = false }
  let not_sent = Retry { delay = None; safe = true }

  let idempotent_method = function
    | `GET | `PUT | `DELETE -> true
    | `POST | `PATCH -> false

  let has_header name headers =
    let name = String.lowercase_ascii name in
    List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

  (* A version 4 UUID. *)
  let new_key () =
    let st = rng () in
    let b = Bytes.init 16 (fun _ -> Char.chr (Random.State.int st 256)) in
    Bytes.set b 6 (Char.chr (0x40 lor (Char.code (Bytes.get b 6) land 0x0f)));
    Bytes.set b 8 (Char.chr (0x80 lor (Char.code (Bytes.get b 8) land 0x3f)));
    let h i = Printf.sprintf "%02x" (Char.code (Bytes.get b i)) in
    let r a z = String.concat "" (List.init (z - a) (fun i -> h (a + i))) in
    String.concat "-" [ r 0 4; r 4 6; r 6 8; r 8 10; r 10 16 ]

  let prepare ?(rules = default_rules) ?idempotent (op : _ op)
      (r : http_request) =
    let by_method = idempotent_method op.meth in
    let r =
      match rules.idempotency_key with
      | Some name when (not by_method) && not (has_header name r.headers) ->
          { r with headers = r.headers @ [ (name, new_key ()) ] }
      | _ -> r
    in
    let keyed =
      match rules.idempotency_key with
      | Some name -> has_header name r.headers
      | None -> false
    in
    let idempotent =
      match (idempotent, op.idempotent) with
      | Some b, _ | None, Some b -> b
      | None, None -> by_method || keyed || rules.retry_all_methods
    in
    (r, idempotent)

  (* Exponential backoff with jitter (between 75% and 100% of the delay). *)
  let backoff t attempt =
    if t.initial_delay <= 0. || t.max_delay <= 0. then 0.
    else
      let exp = max 0 (attempt - 1) in
      let d =
        if exp >= 60 then t.max_delay
        else Float.min t.max_delay (ldexp t.initial_delay exp)
      in
      d *. (1. -. Random.State.float (rng ()) 0.25)

  let delay t ~attempt ~retry_after =
    if attempt < 1 || attempt > t.max_retries then None
    else
      match retry_after with
      (* The server's delay, if it is acceptable; retrying sooner would
         only spend the retries inside its window. *)
      | Some d when d <= t.max_retry_after -> Some (Float.max 0. d)
      | Some _ -> None
      | None -> Some (backoff t attempt)

  let decide t rules ~idempotent ~attempt verdict =
    if attempt < 1 || attempt > t.max_retries then None
    else
      match verdict with
      | Fail -> None
      | Retry { safe = false; _ } when not idempotent -> None
      | Retry { delay = d; _ } | Rate_limit { delay = Some _ as d; _ } ->
          delay t ~attempt ~retry_after:d
      | Rate_limit { delay = None; minimum; _ } ->
          (* The caller's, else the response's, else the API's. *)
          let minimum =
            match (t.rate_limit_delay, minimum) with
            | Some d, _ | None, Some d -> d
            | None, None -> rules.rate_limit_delay
          in
          if minimum <= 0. then Some (backoff t attempt)
          else
            (* The minimum, then doubling; no jitter below the minimum. *)
            let d =
              if attempt > 60 then infinity else ldexp minimum (attempt - 1)
            in
            if d <= t.max_retry_after then Some d else None

  (* [decide]'s delay, if the retry also starts within the call's
     budget, [time_left]. *)
  let decide_within t rules ~idempotent ~attempt ~time_left verdict =
    match decide t rules ~idempotent ~attempt verdict with
    | Some delay
      when match time_left with None -> true | Some left -> delay < left ->
        Some delay
    | Some _ | None -> None

  let with_verdict ~headers error = function
    | Rate_limit { delay; reset; _ } ->
        Rate_limited
          {
            error;
            retry_after = delay;
            reset;
            headers = rate_limit_headers headers;
          }
    | Fail | Retry _ -> error

  (* Without a clock, [nan] for the time: what is computed from it is then
     [nan], and left out. *)
  let known = function Some f when Float.is_nan f -> None | o -> o

  let verdict rules ?now ~status ~headers body =
    match now with
    | Some now -> rules.classify ~now ~status ~headers body
    | None -> (
        match rules.classify ~now:Float.nan ~status ~headers body with
        | Fail -> Fail
        | Retry { delay; safe } -> Retry { delay = known delay; safe }
        | Rate_limit { delay; reset; minimum } ->
            Rate_limit
              {
                delay = known delay;
                reset = known reset;
                minimum = known minimum;
              })

  let retryable rules ~status =
    match verdict rules ~status ~headers:[] "" with
    | Retry _ | Rate_limit _ -> true
    | Fail -> false

  let decode ?(rules = default_rules) ?now ~headers op ~status body =
    match of_http ~headers op ~status body with
    | Ok v -> `Ok v
    | Error e ->
        let verdict = verdict rules ?now ~status ~headers body in
        `Error (with_verdict ~headers e verdict, verdict)

  let raw_op = Openapi_runtime.make ~meth:`GET ~path:"" ~response:Raw ()

  let failure ?rules ?now ~headers ~status body =
    match redirect_location ~status headers with
    | Some location -> (redirected ~status ~location body, Fail)
    | None -> (
        match decode ?rules ?now ~headers raw_op ~status body with
        | `Error (e, v) -> (e, v)
        | `Ok _ -> (unexpected ~status ~reason:"unexpected status" body, Fail))

  let timed_out timeout =
    Transport (Printf.sprintf "timed out after %gs" timeout)

  (* An attempt's timeout, cut to the time left of its call's budget. *)
  let cut timeout = function
    | None -> timeout
    | Some left -> Float.min timeout (Float.max 0. left)
end

(* Redirects: where to, and what is kept. *)
module Poll = struct
  type backoff = { initial : float; multiplier : float; max_delay : float }

  let default_backoff = { initial = 1.; multiplier = 1.5; max_delay = 20. }
  let no_delay = { initial = 0.; multiplier = 1.; max_delay = 0. }

  (* Exponential, with jitter: between 75% and 100% of the delay. *)
  let delay b ~attempt =
    if b.initial <= 0. || b.max_delay <= 0. then 0.
    else
      let d =
        Float.min b.max_delay
          (b.initial *. (b.multiplier ** float_of_int (max 0 (attempt - 1))))
      in
      d *. (1. -. Random.State.float (rng ()) 0.25)

  let timeout ?deadline ?(min_timeout = 1.) ~started ~now t =
    match deadline with
    | None -> t
    | Some d -> Float.min t (Float.max min_timeout (d -. (now -. started)))

  let retry ?deadline ?min_timeout ~started ~now (r : Retry.t) =
    match deadline with
    | None -> r
    | Some _ ->
        let left = timeout ?deadline ?min_timeout ~started ~now infinity in
        {
          r with
          max_elapsed =
            Some
              (match r.max_elapsed with
              | Some m -> Float.min m left
              | None -> left);
        }

  let failed ?deadline ~started ~now ~path e =
    match (deadline, e) with
    | Some d, Transport _ when now -. started >= d ->
        Poll_timeout { path; waited = now -. started }
    | _ -> e

  let next ?deadline b ~started ~now ~attempt =
    let waited = now -. started in
    match deadline with
    | Some d when waited >= d -> `Timeout waited
    | Some d -> `Sleep (Float.min (delay b ~attempt) (d -. waited))
    | None -> `Sleep (delay b ~attempt)

  module Make (Io : sig
    type 'a t

    val return : 'a -> 'a t
    val bind : 'a t -> ('a -> 'b t) -> 'b t
    val fail : exn -> 'a t
    val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
  end) =
  struct
    (* openapi-gen's failures without a response. *)
    let transport = function Error (Transport _) -> true | _ -> false

    let poll ~sleep ~now ?deadline ?min_timeout ?(backoff = default_backoff)
        ?first ?(no_response = transport) ~path ~send ready =
      let started = now () in
      let rec request attempt =
        let at = now () in
        let timeout t = timeout ?deadline ?min_timeout ~started ~now:at t in
        let retry r = retry ?deadline ?min_timeout ~started ~now:at r in
        Io.bind
          (Io.catch
             (fun () -> send ~timeout ~retry)
             (fun e ->
               let waited = now () -. started in
               match deadline with
               | Some d when waited >= d && no_response e ->
                   Io.fail (Error (Poll_timeout { path; waited }))
               | _ -> Io.fail e))
          (fun v -> answer v attempt)
      and answer v attempt =
        match ready v with
        | Some r -> Io.return r
        | None -> (
            match next ?deadline backoff ~started ~now:(now ()) ~attempt with
            | `Sleep d -> Io.bind (sleep d) (fun () -> request (attempt + 1))
            | `Timeout waited -> Io.fail (Error (Poll_timeout { path; waited }))
            )
      in
      match first with Some v -> answer v 1 | None -> request 1
  end
end

module Deadline = struct
  type t = { started : float; at : float; path : string }

  let make ~now ~path =
    Option.map (fun d -> { started = now; at = now +. d; path })

  let at d = d.at
  let error d ~now = Deadline { path = d.path; waited = now -. d.started }

  (* A timer may wake up a little early. *)
  let slack = 0.005

  let passed d ~now =
    match d with Some d -> now >= d.at -. slack | None -> false

  let retry d (r : Retry.t) =
    match d with
    | None -> r
    | Some d ->
        let left = d.at -. d.started in
        {
          r with
          max_elapsed =
            Some
              (match r.max_elapsed with
              | Some m -> Float.min m left
              | None -> left);
        }

  let failed d ~now e =
    match (d, e) with
    | Some d', Transport _ when passed d ~now -> error d' ~now
    | _ -> e
end

module Stream = struct
  type ('item, 'result) t = {
    feed : string -> 'item list;
    finish : unit -> 'item list;
    result : unit -> 'result;
  }

  let excerpt s =
    if String.length s <= max_error_body then s
    else String.sub s 0 max_error_body

  let unexpected ~reason data =
    Error (Unexpected { status = 200; reason; body = excerpt data })

  let default_max_size = 16 * 1024 * 1024

  let too_long ~what max_size =
    Error
      (Unexpected
         {
           status = 200;
           reason = Printf.sprintf "%s longer than %d bytes" what max_size;
           body = "";
         })

  (* The items made from a chunk's events or lines, as far as the first
     that fails: the failure is kept, and raised by the next call, once
     the items before it have been given. *)
  type failure = { mutable failed : exn option }

  let raise_failed f =
    match f.failed with
    | Some e ->
        f.failed <- None;
        raise e
    | None -> ()

  let items_until_failure f item l =
    let rec go acc = function
      | [] -> List.rev acc
      | x :: rest -> (
          match item x with
          | Some v -> go (v :: acc) rest
          | None -> go acc rest
          | exception e ->
              f.failed <- Some e;
              List.rev acc)
    in
    go [] l

  let sse ?stop ?(max_size = default_max_size)
      ?(too_long = fun n -> too_long ~what:"an event" n) ?(partial = `Give)
      ?unterminated item =
    let unterminated = Option.value unterminated ~default:item in
    let p = Openapi_runtime.Sse.parser ()
    and stopped = ref false
    and f = { failed = None } in
    let keep item events =
      items_until_failure f
        (fun (e : Openapi_runtime.Sse.event) ->
          if !stopped then None
          else if Some e.data = stop then (
            stopped := true;
            None)
          else if String.length e.data > max_size then raise (too_long max_size)
          else item e)
        events
    in
    {
      feed =
        (fun chunk ->
          raise_failed f;
          let events = Openapi_runtime.Sse.feed p chunk in
          let items = keep item events in
          if
            Openapi_runtime.Sse.pending p > max_size
            && (not !stopped) && f.failed = None
          then f.failed <- Some (too_long max_size);
          if items = [] then raise_failed f;
          items);
      finish =
        (fun () ->
          raise_failed f;
          let events = Openapi_runtime.Sse.finish p in
          (match (partial, events) with
          | `Fail, events
            when (not !stopped)
                 && List.exists
                      (fun (e : Openapi_runtime.Sse.event) ->
                        Some e.data <> stop)
                      events ->
              raise
                (Error
                   (Unexpected
                      {
                        status = 200;
                        reason = "the body ended in the middle of an event";
                        body = "";
                      }))
          | _ -> ());
          let items = keep unterminated events in
          if items = [] then raise_failed f;
          items);
      result =
        (fun () ->
          raise_failed f;
          !stopped);
    }

  let sse_json ?stop ?max_size ?too_long ?partial codec =
    let item ~ended (e : Openapi_runtime.Sse.event) =
      if String.trim e.data = "" then None
      else
        match Openapi_runtime.Sse.decode codec e with
        | Ok v -> Some v
        | Error reason ->
            let what =
              match e.event with
              | Some n -> "an event " ^ n
              | None -> "an event"
            in
            let what =
              if ended then "the body ended in the middle of " ^ what else what
            in
            raise (unexpected ~reason:(what ^ ": " ^ reason) e.data)
    in
    sse ?stop ?max_size ?too_long ?partial ~unterminated:(item ~ended:true)
      (item ~ended:false)

  let json_lines ?(max_size = default_max_size)
      ?(too_long = fun n -> too_long ~what:"a line" n) codec =
    let pending = Buffer.create 4096 and f = { failed = None } in
    let line l =
      let l =
        if String.ends_with ~suffix:"\r" l then
          String.sub l 0 (String.length l - 1)
        else l
      in
      if String.length l > max_size then raise (too_long max_size)
      else if String.trim l = "" then None
      else
        match Openapi_runtime.decode_json codec l with
        | Ok v -> Some v
        | Error reason -> raise (unexpected ~reason:("a line: " ^ reason) l)
    in
    let feed chunk =
      match String.rindex_opt chunk '\n' with
      | None ->
          Buffer.add_string pending chunk;
          []
      | Some i ->
          Buffer.add_substring pending chunk 0 i;
          let complete = Buffer.contents pending in
          Buffer.clear pending;
          Buffer.add_substring pending chunk (i + 1)
            (String.length chunk - i - 1);
          items_until_failure f line (String.split_on_char '\n' complete)
    in
    let feed chunk =
      raise_failed f;
      let items = feed chunk in
      if Buffer.length pending > max_size && f.failed = None then
        f.failed <- Some (too_long max_size);
      if items = [] then raise_failed f;
      items
    in
    let finish () =
      raise_failed f;
      let rest = Buffer.contents pending in
      Buffer.clear pending;
      let items = items_until_failure f line [ rest ] in
      if items = [] then raise_failed f;
      items
    in
    { feed; finish; result = (fun () -> raise_failed f) }

  let map f d = { d with result = (fun () -> f (d.result ())) }

  let fold f init d =
    let acc = ref init in
    let seen l =
      List.iter (fun i -> acc := f !acc i) l;
      l
    in
    {
      feed = (fun c -> seen (d.feed c));
      finish = (fun () -> seen (d.finish ()));
      result = (fun () -> (!acc, d.result ()));
    }
end

module Redirect = struct
  let max = 5

  (* scheme, authority, path, query (without "?"), of an absolute URL. *)
  let split url =
    match String.index_opt url ':' with
    | None -> None
    | Some i ->
        let scheme = String.lowercase_ascii (String.sub url 0 i) in
        let rest = String.sub url (i + 1) (String.length url - i - 1) in
        let rest =
          match String.index_opt rest '#' with
          | Some j -> String.sub rest 0 j
          | None -> rest
        in
        if not (String.starts_with ~prefix:"//" rest) then None
        else
          let rest = String.sub rest 2 (String.length rest - 2) in
          let n = String.length rest in
          let auth_end =
            let rec go k =
              if k >= n || rest.[k] = '/' || rest.[k] = '?' then k
              else go (k + 1)
            in
            go 0
          in
          let authority = String.sub rest 0 auth_end in
          let tail = String.sub rest auth_end (n - auth_end) in
          let path, query =
            match String.index_opt tail '?' with
            | Some q ->
                ( String.sub tail 0 q,
                  Some (String.sub tail (q + 1) (String.length tail - q - 1)) )
            | None -> (tail, None)
          in
          Some (scheme, authority, path, query)

  (* RFC 3986, 5.2.4. *)
  let remove_dot_segments path =
    let absolute = String.starts_with ~prefix:"/" path in
    let segs = String.split_on_char '/' path in
    let segs = if absolute then List.tl segs else segs in
    let last =
      match List.rev segs with ("." | "..") :: _ -> true | _ -> false
    in
    let out =
      List.fold_left
        (fun acc s ->
          match s with
          | "." -> acc
          | ".." -> ( match acc with _ :: r -> r | [] -> [])
          | s -> s :: acc)
        [] segs
    in
    let out = List.rev (if last then "" :: out else out) in
    (if absolute then "/" else "") ^ String.concat "/" out

  let compose scheme authority path query =
    let path = if path = "" then "/" else path in
    scheme ^ "://" ^ authority ^ path
    ^ match query with Some q -> "?" ^ q | None -> ""

  (* RFC 3986, 5.2.2 (without fragments, which are not sent). *)
  let resolve ~base reference =
    let reference =
      match String.index_opt reference '#' with
      | Some j -> String.sub reference 0 j
      | None -> reference
    in
    let reference = String.trim reference in
    let has_scheme =
      match String.index_opt reference ':' with
      | Some i ->
          i > 0
          && String.for_all
               (function
                 | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '+' | '-' | '.' ->
                     true
                 | _ -> false)
               (String.sub reference 0 i)
      | None -> false
    in
    if has_scheme then
      Option.map
        (fun (s, a, p, q) -> compose s a (remove_dot_segments p) q)
        (split reference)
    else
      match split base with
      | None -> None
      | Some (scheme, authority, bpath, bquery) ->
          if String.starts_with ~prefix:"//" reference then
            Option.map
              (fun (s, a, p, q) -> compose s a (remove_dot_segments p) q)
              (split (scheme ^ ":" ^ reference))
          else
            let rpath, rquery =
              match String.index_opt reference '?' with
              | Some q ->
                  ( String.sub reference 0 q,
                    Some
                      (String.sub reference (q + 1)
                         (String.length reference - q - 1)) )
              | None -> (reference, None)
            in
            if rpath = "" then
              Some
                (compose scheme authority bpath
                   (match rquery with Some _ -> rquery | None -> bquery))
            else if String.starts_with ~prefix:"/" rpath then
              Some (compose scheme authority (remove_dot_segments rpath) rquery)
            else
              let merged =
                if authority <> "" && bpath = "" then "/" ^ rpath
                else
                  match String.rindex_opt bpath '/' with
                  | Some k -> String.sub bpath 0 (k + 1) ^ rpath
                  | None -> rpath
              in
              Some
                (compose scheme authority (remove_dot_segments merged) rquery)

  (* Scheme, host (lowercase) and port (with the scheme's default). *)
  let origin url =
    match split url with
    | None -> None
    | Some (scheme, authority, _, _) ->
        let hostport =
          match String.rindex_opt authority '@' with
          | Some k ->
              String.sub authority (k + 1) (String.length authority - k - 1)
          | None -> authority
        in
        let host, port =
          let n = String.length hostport in
          let colon =
            if n > 0 && hostport.[0] = '[' then
              match String.index_opt hostport ']' with
              | Some k when k + 1 < n && hostport.[k + 1] = ':' -> Some (k + 1)
              | _ -> None
            else String.rindex_opt hostport ':'
          in
          match colon with
          | Some k ->
              (String.sub hostport 0 k, String.sub hostport (k + 1) (n - k - 1))
          | None -> (hostport, "")
        in
        let port =
          match (port, scheme) with
          | "", "https" -> "443"
          | "", "http" -> "80"
          | p, _ -> p
        in
        Some (scheme, String.lowercase_ascii host, port)

  let same_origin a b =
    match (origin a, origin b) with Some x, Some y -> x = y | _ -> false

  let credentials auth =
    let names =
      match auth with
      | Token _ -> []
      | Headers h -> List.map (fun (k, _) -> String.lowercase_ascii k) h
    in
    [ "authorization"; "proxy-authorization"; "cookie" ] @ names

  let without names headers =
    List.filter
      (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names))
      headers

  let next ?(credentials = credentials (Headers [])) (r : http_request) ~status
      ~headers =
    (* HTTP and HTTPS only: not file://, ftp://, ... *)
    let web url =
      match split url with
      | Some (("http" | "https"), _, _, _) -> true
      | _ -> false
    in
    match
      Option.bind (redirect_location ~status headers) (fun l ->
          resolve ~base:r.url l)
    with
    | Some url when not (web url) -> None
    | None -> None
    | Some url ->
        let see_other = status = 303 && r.meth <> "GET" && r.meth <> "HEAD" in
        let hs =
          if see_other then
            without
              [
                "content-type";
                "content-length";
                "content-encoding";
                "content-language";
                "content-location";
                "content-range";
                "transfer-encoding";
              ]
              r.headers
          else r.headers
        in
        let hs = if same_origin r.url url then hs else without credentials hs in
        Some
          {
            meth = (if see_other then "GET" else r.meth);
            url;
            headers = hs;
            body = (if see_other then None else r.body);
          }

  let too_many ~status =
    Unexpected
      {
        status;
        reason = Printf.sprintf "too many redirects (more than %d)" max;
        body = "";
      }

  let follows (type a) (op : a op) =
    match op.response with Raw -> false | _ -> true
end

(* Pacing: a cap on concurrent requests, and an interval between mutations. *)
module Pacing = struct
  type t = {
    max_concurrent : int option;
    max_concurrent_mutations : int option;
    mutation_interval : float;
  }

  let none =
    {
      max_concurrent = None;
      max_concurrent_mutations = None;
      mutation_interval = 0.;
    }

  let make ?max_concurrent ?max_concurrent_mutations ?(mutation_interval = 0.)
      () =
    let check what = function
      | Some n when n < 1 ->
          invalid_arg ("Openapi_runner.Pacing.make: " ^ what ^ " < 1")
      | _ -> ()
    in
    check "max_concurrent" max_concurrent;
    check "max_concurrent_mutations" max_concurrent_mutations;
    if not (mutation_interval >= 0.) then
      invalid_arg "Openapi_runner.Pacing.make: mutation_interval < 0";
    { max_concurrent; max_concurrent_mutations; mutation_interval }

  let mutating meth =
    match String.uppercase_ascii meth with
    | "GET" | "HEAD" | "OPTIONS" -> false
    | _ -> true

  (* Atomic: a client may be shared by several domains (Eio). *)
  type schedule = float Atomic.t

  let schedule () = Atomic.make neg_infinity

  let reserve t s ~now =
    if t.mutation_interval <= 0. then 0.
    else
      let rec go () =
        let next = Atomic.get s in
        let start = Float.max now next in
        if Atomic.compare_and_set s next (start +. t.mutation_interval) then
          start -. now
        else go ()
      in
      go ()
end

module Log = struct
  type event =
    | Request of {
        meth : string;
        url : string;
        attempt : int;
        body : string option;
      }
    | Response of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        duration : float;
        headers : (string * string) list;
        cached : bool;
        body : string option;
      }
    | Retry of {
        meth : string;
        url : string;
        attempt : int;
        delay : float;
        error : error;
      }
    | Failure of { meth : string; url : string; attempt : int; error : error }
    | Redirect of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        location : string;
      }

  let pp ppf = function
    | Redirect { meth; url; status; location; _ } ->
        Format.fprintf ppf "%s %s: %d, to %s" meth url status location
    | Request { meth; url; attempt; _ } ->
        Format.fprintf ppf "%s %s%s" meth url
          (if attempt > 1 then Printf.sprintf " (attempt %d)" attempt else "")
    | Response { meth; url; status; duration; cached; _ } ->
        Format.fprintf ppf "%s %s: %d in %.3fs%s" meth url status duration
          (if cached then ", cached response" else "")
    | Retry { meth; url; attempt; delay; error } ->
        Format.fprintf ppf "%s %s: attempt %d failed (%a), retrying in %.2fs"
          meth url attempt pp_error error delay
    | Failure { meth; url; attempt; error } ->
        Format.fprintf ppf "%s %s: failed after %d attempt%s: %a" meth url
          attempt
          (if attempt > 1 then "s" else "")
          pp_error error

  let body = function
    | Request { body; _ } | Response { body; _ } -> body
    | Retry _ | Failure _ | Redirect _ -> None

  (* Printable as text: valid UTF-8, without control characters other
     than tabs and line breaks (no terminal escapes). *)
  let is_text s =
    String.is_valid_utf_8 s
    && String.for_all
         (fun c ->
           (c >= ' ' && c <> '\x7f') || c = '\n' || c = '\r' || c = '\t')
         s

  let pp_body ?(limit = 4096) ppf body =
    let n = String.length body in
    (* The longest prefix of at most [limit] bytes that ends between two
       characters. *)
    let cut =
      if n <= limit then n
      else
        let rec back k =
          if k > 0 && Char.code body.[k] land 0xC0 = 0x80 then back (k - 1)
          else k
        in
        back (max 0 limit)
    in
    let shown = String.sub body 0 cut in
    if not (is_text shown) then Format.fprintf ppf "%d bytes of binary data" n
    else begin
      let b = Buffer.create (cut + 8) in
      String.iter
        (function
          | '\n' -> Buffer.add_string b "\\n"
          | '\r' -> Buffer.add_string b "\\r"
          | '\t' -> Buffer.add_string b "\\t"
          | c -> Buffer.add_char b c)
        shown;
      Format.pp_print_string ppf (Buffer.contents b);
      if cut < n then Format.fprintf ppf "... (%d bytes, %d shown)" n cut
    end

  let to_stderr ?(name = "openapi") ?(bodies = false) e =
    prerr_endline (Format.asprintf "[%s] %a" name pp e);
    match body e with
    | Some b when bodies && b <> "" ->
        prerr_endline
          (Format.asprintf "[%s]   body: %a" name (pp_body ?limit:None) b)
    | _ -> ()

  let from_env ?(var = "OPENAPI_LOG") ?name ?(getenv = Sys.getenv_opt) () =
    match
      Option.map (fun s -> String.lowercase_ascii (String.trim s)) (getenv var)
    with
    | Some "trace" -> Some (to_stderr ?name ~bodies:true)
    | Some "debug" -> Some (to_stderr ?name ?bodies:None)
    | Some "info" ->
        Some
          (function
          | (Retry _ | Failure _) as e -> to_stderr ?name ?bodies:None e
          | Request _ | Response _ | Redirect _ -> ())
    | _ -> None

  let resolver from_env =
    let cache : (event -> unit) option option Atomic.t = Atomic.make None in
    let default () =
      match Atomic.get cache with
      | Some v -> v
      | None ->
          let v = from_env () in
          ignore (Atomic.compare_and_set cache None (Some v));
          Option.value ~default:v (Atomic.get cache)
    in
    function Some f -> Some f | None -> default ()

  let resolve = resolver (fun () -> from_env ())

  let default_redact =
    [
      "key";
      "api_key";
      "apikey";
      "access_token";
      "token";
      "upload_id";
      "signature";
      "sig";
      "x-amz-signature";
      "x-amz-credential";
      "x-amz-security-token";
      "x-goog-signature";
      "x-goog-credential";
      "client_secret";
      "password";
    ]

  (* The userinfo of [url]'s authority (user:password@), a credential,
     replaced. *)
  let redact_userinfo url =
    match String.index_opt url ':' with
    | Some i when i + 2 < String.length url && String.sub url i 3 = "://" -> (
        let start = i + 3 and n = String.length url in
        let rec stop k =
          if k >= n || url.[k] = '/' || url.[k] = '?' || url.[k] = '#' then k
          else stop (k + 1)
        in
        match String.rindex_from_opt url (stop start - 1) '@' with
        | Some a when a >= start ->
            String.sub url 0 start ^ "REDACTED" ^ String.sub url a (n - a)
        | _ -> url)
    | _ -> url

  (* The query parameters of [url] named in [names] (in any case, after
     percent-decoding), with their values replaced, and its userinfo. *)
  let redact_url names url =
    let url = redact_userinfo url in
    match String.index_opt url '?' with
    | None -> url
    | Some _ when names = [] -> url
    | Some q ->
        let names = List.map String.lowercase_ascii names in
        let query = String.sub url (q + 1) (String.length url - q - 1) in
        let param p =
          let name, has_value =
            match String.index_opt p '=' with
            | Some e -> (String.sub p 0 e, true)
            | None -> (p, false)
          in
          if
            has_value
            && List.mem (String.lowercase_ascii (pct_decode name)) names
          then name ^ "=REDACTED"
          else p
        in
        String.sub url 0 (q + 1)
        ^ String.concat "&" (List.map param (String.split_on_char '&' query))

  let map_url f = function
    | Request r -> Request { r with url = f r.url }
    | Response r -> Response { r with url = f r.url }
    | Retry r -> Retry { r with url = f r.url }
    | Failure r -> Failure { r with url = f r.url }
    | Redirect r -> Redirect { r with url = f r.url; location = f r.location }

  let redacting names log =
    match log with
    | None -> None
    | Some f -> Some (fun e -> f (map_url (redact_url names) e))
end

module Config = struct
  type t = {
    auth : auth;
    base_url : string option;
    timeout : float;
    retry : Retry.t;
    log : (Log.event -> unit) option;
    user_agent : string option;
  }

  let make ?base_url ?(timeout = 60.) ?(retry = Retry.default) ?log ?user_agent
      auth =
    { auth; base_url; timeout; retry; log; user_agent }
end

(* GitHub support: poll intervals, conditional requests. *)

let poll_interval headers =
  Option.bind
    (List.find_map
       (fun (k, v) ->
         if String.lowercase_ascii k = "x-poll-interval" then Some v else None)
       headers)
    (fun v ->
      match float_of_string_opt (String.trim v) with
      | Some d when Float.is_finite d && d >= 0. -> Some d
      | _ -> None)

module Cache = struct
  type entry = { status : int; headers : (string * string) list; body : string }
  type t = { find : string -> entry option; add : string -> entry -> unit }

  let lru ?(size = 256) ?(max_body = 1_048_576) () =
    let table = Hashtbl.create 64
    and clock = ref 0
    and lock = Openapi_runtime.lock () in
    let locked f = Openapi_runtime.locked lock f in
    let find key =
      locked (fun () ->
          match Hashtbl.find_opt table key with
          | Some (e, _) ->
              incr clock;
              Hashtbl.replace table key (e, !clock);
              Some e
          | None -> None)
    in
    let add key (e : entry) =
      if String.length e.body <= max_body && size > 0 then
        locked (fun () ->
            incr clock;
            Hashtbl.replace table key (e, !clock);
            if Hashtbl.length table > size then
              (* Out with the least recently used. *)
              let oldest =
                Hashtbl.fold
                  (fun k (_, t) acc ->
                    match acc with
                    | Some (_, t') when t' <= t -> acc
                    | _ -> Some (k, t))
                  table None
              in
              Option.iter (fun (k, _) -> Hashtbl.remove table k) oldest)
    in
    { find; add }

  let header name headers =
    List.find_map
      (fun (k, v) -> if String.lowercase_ascii k = name then Some v else None)
      headers

  (* Method, URL and every header as sent (credentials, Accept, ...), the
     headers digested: different users or representations never share an
     entry, and no credential is kept in a key. *)
  let key (r : http_request) =
    let hs =
      List.sort compare
        (List.map (fun (k, v) -> (String.lowercase_ascii k, v)) r.headers)
    in
    let digest =
      Digest.to_hex
        (Digest.string
           (String.concat "\n" (List.map (fun (k, v) -> k ^ ": " ^ v) hs)))
    in
    r.meth ^ " " ^ r.url ^ " " ^ digest

  let validators = [ "if-none-match"; "if-modified-since" ]

  let prepare cache (r : http_request) =
    let plain =
      (r, fun ~status ~headers body -> ((status, headers, body), false))
    in
    match cache with
    | None -> plain
    | Some _ when r.meth <> "GET" -> plain
    | Some _
      when List.exists
             (fun (k, _) -> List.mem (String.lowercase_ascii k) validators)
             r.headers ->
        plain
    | Some cache ->
        let key = key r in
        let entry = cache.find key in
        let sent =
          match entry with
          | None -> r
          | Some e ->
              let v =
                match
                  (header "etag" e.headers, header "last-modified" e.headers)
                with
                | Some etag, _ -> [ ("If-None-Match", etag) ]
                | None, Some date -> [ ("If-Modified-Since", date) ]
                | None, None -> []
              in
              { r with headers = r.headers @ v }
        in
        let received ~status ~headers body =
          match entry with
          | Some e when status = 304 ->
              (* The stored response, its headers refreshed by the 304's. *)
              let names =
                List.map (fun (k, _) -> String.lowercase_ascii k) headers
              in
              let refreshed =
                List.filter
                  (fun (k, _) ->
                    not (List.mem (String.lowercase_ascii k) names))
                  e.headers
                @ List.filter
                    (fun (k, _) ->
                      not
                        (List.mem (String.lowercase_ascii k)
                           [ "content-length"; "transfer-encoding" ]))
                    headers
              in
              let e = { e with headers = refreshed } in
              cache.add key e;
              ((e.status, e.headers, e.body), true)
          | _ ->
              (* In any of the Cache-Control headers, which are one list. *)
              let no_store =
                List.exists
                  (fun (k, cc) ->
                    String.lowercase_ascii k = "cache-control"
                    && List.exists
                         (fun d ->
                           String.trim (String.lowercase_ascii d) = "no-store")
                         (String.split_on_char ',' cc))
                  headers
              in
              if
                status >= 200 && status < 300 && (not no_store)
                && (header "etag" headers <> None
                   || header "last-modified" headers <> None)
              then cache.add key { status; headers; body };
              ((status, headers, body), false)
        in
        (sent, received)
end

(* The retry and redirect loop of every runner, over its I/O monad. *)
(* The request with the headers of a credentials provider, which replace
   its headers of the same names, but not those named in [keep], a call's
   own. A Content-Type or User-Agent is dropped, as a client's. *)
let add_credentials ~keep headers (request : http_request) =
  match headers with
  | [] -> request
  | _ ->
      let keep = List.map String.lowercase_ascii keep in
      let headers =
        List.filter
          (fun (k, _) ->
            let k = String.lowercase_ascii k in
            not (List.mem k keep || k = "content-type" || k = "user-agent"))
          headers
      in
      List.iter
        (fun (k, v) ->
          check_header_name ~what:"credentials provider" k;
          check_header_value ~what:"credentials provider" v)
        headers;
      let names = List.map (fun (k, _) -> String.lowercase_ascii k) headers in
      {
        request with
        headers =
          List.filter
            (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names))
            request.headers
          @ headers;
      }

module Loop (M : sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val fail : exn -> 'a t
end) =
struct
  type 'a outcome =
    | Done of 'a
    | Failed of error * Retry.verdict
    | Redirect of int * http_request
    | Continue of (unit -> 'a outcome M.t)

  let report log event = match log with Some f -> f (event ()) | None -> ()

  (* For exchange, whose 401 is a response, the error of the renewal's
     Retry event. *)
  let rejected_error =
    Unexpected { status = 401; reason = "credentials rejected"; body = "" }

  (* The same headers, whatever their order and the case of their names. *)
  let same_headers a b =
    let norm l =
      List.sort compare
        (List.map (fun (k, v) -> (String.lowercase_ascii k, v)) l)
    in
    norm a = norm b

  let run ?cache ?(on_response = fun ~status:_ ~headers:_ -> ()) ?provider
      ?(keep = []) ?mutation ?verdict ~log ~retry ~rules ~idempotent ~on_retry
      ~follow ~credentials ~now ~sleep ~pace (request : http_request) once =
    (* The operation's own classification holds for its method; a 303's
       GET is classified by its method. *)
    let mutating meth =
      match mutation with
      | Some m when String.equal meth request.meth -> m
      | Some _ | None -> Pacing.mutating meth
    in
    let fail ~meth ~url ~attempt error =
      report log (fun () -> Log.Failure { meth; url; attempt; error });
      M.fail (Error error)
    in
    (* [provide]: whether the provider's headers go with [request], until a
       redirect to another origin. [rejected]: the provider's headers that
       the previous attempt sent, answered by a 401, with that attempt's
       outcome. [renewed]: whether that happened already (once per
       call). *)
    (* The time left of the call's budget, [retry.max_elapsed], and
       whether something that starts after [delay] fits in it. *)
    let call_started = now () in
    let time_left () =
      Option.map
        (fun b -> b -. (now () -. call_started))
        retry.Retry.max_elapsed
    in
    let fits delay =
      match time_left () with None -> true | Some left -> delay < left
    in
    (* [Retry.decide_within] makes the same check, for retries. *)
    let rec loop ~attempt ~hops ~idempotent ~provide ~rejected ~renewed
        (request : http_request) =
      let meth = request.meth and url = request.url in
      let redirect ~status ~headers =
        if follow then Redirect.next ~credentials request ~status ~headers
        else None
      in
      let provided = ref []
      and status_seen = ref None
      and declined = ref None in
      let attempt_once () =
        (* Asked for once the pacing allows the attempt, just before it; a
           failure of the provider is not an attempt. After a 401, the
           provider declines to renew the credentials by giving the same
           headers again: the request is not sent again. *)
        let with_provider k =
          match (provider, rejected) with
          | Some f, Some (headers, previous) when provide ->
              M.bind (f ?rejected:(Some headers) ()) (fun renewed ->
                  if same_headers renewed headers then (
                    declined := Some previous;
                    M.return previous)
                  else
                    let error =
                      match previous with
                      | Failed (error, _) -> error
                      | Done _ | Redirect _ | Continue _ -> rejected_error
                    in
                    report log (fun () ->
                        Log.Retry
                          {
                            meth;
                            url;
                            attempt = attempt - 1;
                            delay = 0.;
                            error;
                          });
                    on_retry ~attempt:(attempt - 1) ~delay:0. error;
                    k renewed)
          | Some f, None when provide -> M.bind (f ?rejected:None ()) k
          | Some _, _ | None, _ -> k []
        in
        with_provider @@ fun headers ->
        let request = add_credentials ~keep headers request in
        provided := headers;
        report log (fun () ->
            Log.Request { meth; url; attempt; body = request.body });
        let started = now () in
        let report_response ~cached ~status ~headers ~body =
          status_seen := Some status;
          report log (fun () ->
              Log.Response
                {
                  meth;
                  url;
                  attempt;
                  status;
                  duration = now () -. started;
                  headers = rate_limit_headers headers;
                  cached;
                  body;
                });
          on_response ~status ~headers
        in
        let response ~status ~headers ~body =
          report_response ~cached:false ~status ~headers ~body
        in
        (* Validators go in the request sent, not in [request] (redirects,
           retries). *)
        let sent, from_cache = Cache.prepare cache request in
        let received ~status ~headers body =
          let effective, cached = from_cache ~status ~headers body in
          report_response ~cached ~status ~headers ~body:(Some body);
          effective
        in
        once ~attempt ~time_left:(time_left ()) ~response ~received ~redirect
          sent
      in
      (* The retries' count leaves out the attempt after a 401. *)
      let counted = if renewed then attempt - 1 else attempt in
      (* [Continue k]: the attempt goes on with [k], out of the pacing. *)
      let rec settled outcome =
        match outcome with
        | Continue k -> M.bind (k ()) settled
        | o -> M.return o
      in
      M.bind
        (M.bind (pace ~mutation:(mutating meth) attempt_once) settled)
        (fun outcome ->
          match outcome with
          | _ when Option.is_some !declined -> (
              (* The previous attempt's answer, the 401, as it was. *)
              match outcome with
              | Done v -> M.return v
              | Failed (error, _) ->
                  fail ~meth ~url ~attempt:(attempt - 1) error
              | Redirect _ | Continue _ ->
                  fail ~meth ~url ~attempt:(attempt - 1) rejected_error)
          | (Done _ | Failed _)
            when !status_seen = Some 401 && Option.is_some provider && provide
                 && (not renewed) && fits 0. ->
              (* The credentials were rejected: the provider renews them, and
                 the request, which was not performed, is sent again without
                 a retry delay, whatever its method (the Retry event and
                 on_retry come once the provider has given new headers). *)
              loop ~attempt:(attempt + 1) ~hops ~idempotent ~provide
                ~rejected:(Some (!provided, outcome))
                ~renewed:true request
          | Done v -> M.return v
          | Redirect (status, next) ->
              if hops >= Redirect.max then
                fail ~meth ~url ~attempt (Redirect.too_many ~status)
              else (
                report log (fun () ->
                    Log.Redirect
                      { meth; url; attempt; status; location = next.url });
                (* A 303 turns a POST into a GET, which may be sent again. *)
                let idempotent =
                  idempotent
                  || (next.meth <> meth && not (Pacing.mutating next.meth))
                in
                let provide = provide && Redirect.same_origin url next.url in
                loop ~attempt ~hops:(hops + 1) ~idempotent ~provide
                  ~rejected:None ~renewed next)
          | Failed (error, v) -> (
              let v = match verdict with Some f -> f error v | None -> v in
              match
                Retry.decide_within retry rules ~idempotent ~attempt:counted
                  ~time_left:(time_left ()) v
              with
              | Some delay ->
                  report log (fun () ->
                      Log.Retry { meth; url; attempt; delay; error });
                  on_retry ~attempt ~delay error;
                  M.bind (sleep delay) (fun () ->
                      loop ~attempt:(attempt + 1) ~hops ~idempotent ~provide
                        ~rejected:None ~renewed request)
              | None -> fail ~meth ~url ~attempt error)
          | Continue _ -> (* [settled] has gone through them. *) assert false)
    in
    loop ~attempt:1 ~hops:0 ~idempotent ~provide:true ~rejected:None
      ~renewed:false request
end

module type IO = sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val map : ('a -> 'b) -> 'a t -> 'b t

  val fail : exn -> 'a t
  (** A failure with this exception. *)

  val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
  (** [catch f h] is [f ()], or [h e] if it fails with [e]. *)
end

module Retry_loop (M : IO) = struct
  let run ?(rules = Retry.default_rules) ?(idempotent = false)
      ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ?(progress = fun _ -> false)
      ~classify ~retry ~sleep ~now f =
    let time_left started =
      Option.map (fun b -> b -. (now () -. started)) retry.Retry.max_elapsed
    in
    let rec go ~started attempt =
      M.catch
        (fun () -> f ~attempt ~time_left:(time_left started))
        (fun e ->
          (* After progress, the failed attempt counts as the first, and the
             budget starts again. *)
          let attempt, started =
            if progress e then (1, now ()) else (attempt, started)
          in
          match
            Retry.decide_within retry rules ~idempotent ~attempt
              ~time_left:(time_left started) (classify e)
          with
          | Some delay ->
              on_retry ~attempt ~delay e;
              M.bind (sleep delay) (fun () -> go ~started (attempt + 1))
          | None -> M.fail e)
    in
    go ~started:(now ()) 1
end

module Stream_reader (M : IO) = struct
  type ('i, 'r) t = {
    s : ('i, 'r) Stream.t option;
    read : unit -> string option M.t;
    queue : 'i Queue.t;
    mutable ended : bool;
    mutable result : 'r option;
    mutable failed : exn option;
    mutable closed : bool;
    on_fail : exn -> exn;
    on_item : unit -> unit;
    before : unit -> exn option;
  }

  let none () = None

  let make ?(on_fail = Fun.id) ?(on_item = ignore) ?(before = none) ~read s =
    {
      s = Some s;
      read;
      queue = Queue.create ();
      ended = false;
      result = None;
      failed = None;
      closed = false;
      on_fail;
      on_item;
      before;
    }

  let of_result ?(on_fail = Fun.id) ?(before = none) r =
    {
      s = None;
      read = (fun () -> M.return None);
      queue = Queue.create ();
      ended = true;
      result = Some r;
      failed = None;
      closed = false;
      on_fail;
      on_item = ignore;
      before;
    }

  (* Reads until an item is decoded or the body ends. [feed ""] first: an
     error kept by the decoder, before a read. The recursion is in tail
     position, for a runner in direct style. *)
  let rec fill st =
    match st.s with
    | None -> M.return ()
    | Some s ->
        if st.ended || not (Queue.is_empty st.queue) then M.return ()
        else
          let push l = List.iter (fun i -> Queue.add i st.queue) l in
          push (s.feed "");
          if not (Queue.is_empty st.queue) then M.return ()
          else
            M.bind (st.read ()) (function
              | Some c ->
                  push (s.feed c);
                  fill st
              | None ->
                  push (s.finish ());
                  st.ended <- true;
                  M.return ())

  let first st = M.catch (fun () -> fill st) M.fail

  let rec take st =
    match Queue.take_opt st.queue with
    | Some i ->
        st.on_item ();
        M.return (Some i)
    | None when st.ended && Option.is_some st.failed ->
        M.fail (Option.get st.failed)
    | None when st.ended ->
        (match (st.result, st.s) with
        | None, Some s -> st.result <- Some (s.result ())
        | _ -> ());
        M.return None
    | None -> M.bind (fill st) (fun () -> take st)

  let fail st e =
    if st.closed then M.return None
    else
      let e = match st.failed with Some e -> e | None -> st.on_fail e in
      st.failed <- Some e;
      M.fail e

  let next st =
    if st.closed then M.return None
    else
      match st.failed with
      | Some e -> M.fail e
      | None -> (
          match st.before () with
          | Some e -> fail st e
          | None -> M.catch (fun () -> take st) (fail st))

  let abort st e = if Option.is_none st.failed then st.failed <- Some e
  let failed st = st.failed

  let active st =
    not
      (st.closed || Option.is_some st.failed
      || (st.ended && Queue.is_empty st.queue))

  let result st = st.result
  let close st = st.closed <- true

  module Loop = Retry_loop (M)

  let with_retries ?rules ?idempotent ?on_retry ?(close = true) ~classify ~retry
      ~sleep ~now ~attempt make_decoder f =
    let close st = if close then st.closed <- true in
    (* Once [f] has the reader, its failure is the call's, as it is. *)
    let given = ref false in
    let classify e = if !given then Retry.Fail else classify e in
    Loop.run ?rules ?idempotent ?on_retry ~classify ~retry ~sleep ~now
      (fun ~attempt:n ~time_left ->
        attempt ~attempt:n ~time_left (fun read ->
            M.bind
              (M.catch
                 (fun () ->
                   let st = make ~read (make_decoder ()) in
                   M.map (fun () -> st) (first st))
                 M.fail)
              (fun st ->
                given := true;
                M.catch
                  (fun () ->
                    M.map
                      (fun v ->
                        close st;
                        v)
                      (f st))
                  (fun e ->
                    close st;
                    M.fail e))))
end

module type RUNNER = sig
  module Io : IO

  type client

  val run : client -> 'a op -> ('a, error) result Io.t
  (** Run an operation, with the client's settings. *)
end

module type API = sig
  val base_url : string option
  val user_agent : string
  val headers : (string * string) list
  val log : (Log.event -> unit) option -> (Log.event -> unit) option
  val pacing : Pacing.t
  val log_redact : string list
  val timeout : float
  val retry_rules : Retry.rules

  val config_from_env :
    ?getenv:(string -> string option) ->
    ?timeout:float ->
    ?retry:Retry.t ->
    ?log:(Log.event -> unit) ->
    ?user_agent:string ->
    unit ->
    Config.t
end

module Env_api (P : sig
  val name : string
  val base_url : string option
  val credentials : (string * (string -> auth)) list
  val headers : (string * string) list
end) =
struct
  let var suffix = String.uppercase_ascii P.name ^ "_" ^ suffix

  let env_get getenv k =
    match getenv k with
    | Some v when String.trim v <> "" -> Some (String.trim v)
    | _ -> None

  (* NAME_BASE_URL wherever the API's base URL is used (as NAME_LOG for
     the logger); read once, here: [base_url] is a value. *)
  let base_url =
    match env_get Sys.getenv_opt (var "BASE_URL") with
    | Some _ as b -> b
    | None -> P.base_url

  let user_agent = default_user_agent
  let headers = P.headers
  let log_name = String.lowercase_ascii P.name

  let log_from_env ?getenv () =
    Log.from_env ~var:(var "LOG") ~name:log_name ?getenv ()

  let log = Log.resolver (fun () -> log_from_env ())
  let retry_rules = Retry.default_rules
  let pacing = Pacing.none
  let log_redact = Log.default_redact
  let timeout = 60.

  let config_from_env ?(getenv = Sys.getenv_opt) ?(timeout = 60.)
      ?(retry = Retry.default) ?log ?user_agent () =
    let get = env_get getenv in
    let auth =
      match
        List.find_map (fun (v, f) -> Option.map f (get v)) P.credentials
      with
      | Some a -> a
      | None when P.credentials = [] -> Headers []
      | None ->
          failwith
            (Printf.sprintf "Openapi_runner.Env_api.config_from_env: set %s"
               (String.concat " or " (List.map fst P.credentials)))
    in
    let log =
      match log with Some _ -> log | None -> log_from_env ~getenv ()
    in
    (* The client's base URL, overriding the operations' own (unlike the
       API's, which [base_url] also takes from NAME_BASE_URL). *)
    {
      Config.auth;
      base_url = get (var "BASE_URL");
      timeout;
      retry;
      log;
      user_agent;
    }
end

module Default_api = Env_api (struct
  let name = "OPENAPI"
  let base_url = None
  let credentials = [ ("OPENAPI_TOKEN", fun t -> Token t) ]
  let headers = []
end)

(* The Content-Type of an upload: given, else the op's raw body's, else
   application/octet-stream; checked as headers are by [to_http]. *)
let upload_content_type ?content_type (op : _ op) =
  let ct =
    match (content_type, op.body) with
    | Some ct, _ -> ct
    | None, Some (Raw_body { content_type; _ }) -> content_type
    | None, _ -> "application/octet-stream"
  in
  check_header_value ~what:"upload: content type" ct;
  ct

let check_upload_length = function
  | Some n when n < 0 ->
      invalid_arg (Printf.sprintf "upload: negative length (%d)" n)
  | _ -> ()

module Call = struct
  type t = {
    headers : (string * string) list;
    follow_redirects : bool option;
    credentials : bool;
    on_response : (status:int -> headers:(string * string) list -> unit) option;
    on_retry : (attempt:int -> delay:float -> error -> unit) option;
    verdict : (error -> Retry.verdict -> Retry.verdict) option;
  }

  let default =
    {
      headers = [];
      follow_redirects = None;
      credentials = true;
      on_response = None;
      on_retry = None;
      verdict = None;
    }

  let then_ both old f =
    match (old, f) with
    | None, f | f, None -> f
    | Some old, Some f -> Some (both old f)

  let derive ?(headers = []) ?follow_redirects ?credentials ?on_response
      ?on_retry ?verdict c =
    let names = List.map (fun (k, _) -> String.lowercase_ascii k) headers in
    {
      headers =
        List.filter
          (fun (k, _) -> not (List.mem (String.lowercase_ascii k) names))
          c.headers
        @ headers;
      follow_redirects =
        (match follow_redirects with None -> c.follow_redirects | f -> f);
      credentials = Option.value credentials ~default:c.credentials;
      on_response =
        then_
          (fun f g ~status ~headers ->
            f ~status ~headers;
            g ~status ~headers)
          c.on_response on_response;
      on_retry =
        then_
          (fun f g ~attempt ~delay e ->
            f ~attempt ~delay e;
            g ~attempt ~delay e)
          c.on_retry on_retry;
      verdict = then_ (fun f g e v -> g e (f e v)) c.verdict verdict;
    }

  let headers c = match c.headers with [] -> None | hs -> Some hs
end
