(* The headers of a Log.Response from /x (fault_server.py): only
   x-ratelimit-remaining, besides the request id (not the cookie). *)
let rate_limit_headers headers =
  let s =
    String.concat ", "
      (List.map
         (fun (k, v) -> k ^ "=" ^ v)
         (List.filter (fun (k, _) -> k <> "x-github-request-id") headers))
  in
  if
    s = "x-ratelimit-remaining=59"
    && List.mem_assoc "x-github-request-id" headers
  then "ok, " ^ s
  else "error: unexpected headers: " ^ s

(* The URLs of the Request events of a request with [key=secret] in its
   query: the key redacted. *)
let redacted urls =
  let contains sub s =
    let n = String.length sub and m = String.length s in
    let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
    go 0
  in
  match urls with
  | [ u ] when contains "key=REDACTED" u && not (contains "secret" u) ->
      "ok, key=REDACTED"
  | l -> "error: logged " ^ String.concat " " l

(* Whether [sub] occurs in [s]. *)
let contains sub s =
  let n = String.length sub and m = String.length s in
  let rec go i = i + n <= m && (String.sub s i n = sub || go (i + 1)) in
  go 0

(* A token request's form: [secret_op] marks it as holding secrets. *)
let secret_op ~secret path =
  Openapi_runtime.make ~meth:`POST ~path
    ~body:(Form_body [ ("client_secret", "s3cret") ])
    ~secret ~response:Openapi_runtime.Text ()

(* A logger that keeps the bodies of the events, as the trace level of
   [Openapi_runner.Log.from_env] prints them. *)
let body_log () =
  let bodies = ref [] in
  let log e =
    Option.iter (fun b -> bodies := b :: !bodies) (Openapi_runner.Log.body e)
  in
  (bodies, log)

(* The bodies logged for the same request, [plain] and [secret]: the
   request's and the response's for the first, none for the second. *)
let secret_bodies ~plain ~secret =
  match (List.rev plain, secret) with
  | [ request; _response ], [] when contains "s3cret" request ->
      "ok, only the plain request's bodies"
  | plain, secret ->
      Printf.sprintf "error: logged [%s] and, marked secret, [%s]"
        (String.concat " | " plain)
        (String.concat " | " secret)

(* A request answered with a 400 and an error body. *)
let bad_op ~secret path =
  Openapi_runtime.make ~meth:`GET ~path ~secret ~response:Openapi_runtime.Text
    ()

(* The body of an answer that an error keeps. *)
let rec error_body = function
  | Openapi_runner.Status { body; _ }
  | Unexpected { body; _ }
  | Redirected { body; _ } ->
      body
  | Rate_limited { error; _ } -> error_body error
  | Api _ | Transport _ | Not_sent _ | Unsendable _ | Runtime _ | Page_cycle _
  | Poll_timeout _ | Deadline _ ->
      ""

(* A logger that keeps the error bodies of [Retry] and [Failure] events. *)
let error_log () =
  let bodies = ref [] in
  let log = function
    | Openapi_runner.Log.Retry { error; _ } | Failure { error; _ } ->
        let b = error_body error in
        if b <> "" then bodies := b :: !bodies
    | Request _ | Response _ | Redirect _ -> ()
  in
  (bodies, log)

(* The error bodies logged for the same failed request, [plain] and
   [secret]: the 400's for the first, none for the second. *)
let secret_error_bodies ~plain ~secret =
  match (plain, secret) with
  | [ b ], [] when contains "bad request" b ->
      "ok, only the plain request's error body"
  | plain, secret ->
      Printf.sprintf "error: logged [%s] and, marked secret, [%s]"
        (String.concat " | " plain)
        (String.concat " | " secret)

(* The bodies logged for the same upload, [plain] and [secret]: the
   response's for the first, none for the second. *)
let secret_upload_bodies ~plain ~secret =
  match (plain, secret) with
  | [ response ], [] when contains "hits" response ->
      "ok, only the plain upload's response body"
  | plain, secret ->
      Printf.sprintf "error: logged [%s] and, marked secret, [%s]"
        (String.concat " | " plain)
        (String.concat " | " secret)

(* An upload that failed, after [d] seconds, with message [m]: at once
   (well within its 5 s timeout), not by timing out. *)
let failed_at_once d m =
  if d < 2. && not (contains "timed out" m) then "ok, failed at once"
  else Printf.sprintf "error: after %.1fs: %s" d m

(* The port of a base URL. *)
let port base_url =
  String.sub base_url
    (String.rindex base_url ':' + 1)
    (String.length base_url - String.rindex base_url ':' - 1)

let links_op id =
  let module R = Openapi_runtime in
  R.make ~meth:`GET ~path:("/links/" ^ id)
    ~paging:
      {
        R.default_paging with
        cursor_param = Some "page";
        page_param = None;
        offset_param = None;
      }
    ~response:(R.Link_page (Jsont.int, None))
    ()

let pages l =
  if l = [ 1; 2 ] then "ok, 2 pages"
  else "error: " ^ String.concat "," (List.map string_of_int l)

(* The two pages of a client derived twice, each with an [on_response]:
   [seen], the calls in order, must be both callbacks, the first one's
   first, for each page. *)
let callbacks l seen =
  match pages l with
  | "ok, 2 pages" when seen = [ "a"; "b"; "a"; "b" ] ->
      "ok, both callbacks, in order"
  | p -> Printf.sprintf "error: %s, callbacks %s" p (String.concat " " seen)

(* The statuses that on_response saw: a run and a download, each through
   a 302 that is followed. *)
let redirect_statuses ~run ~download =
  let s l = String.concat " " (List.map string_of_int l) in
  if run = [ 302; 200 ] && download = [ 302; 200 ] then
    "ok, 302 then 200, twice"
  else Printf.sprintf "error: run %s, download %s" (s run) (s download)

(* Two GETs of /etag through a cache: the second a 304, answered with the
   first's body, its X-Poll-Interval seen by the hook. *)
let conditional a b poll =
  if a = 1 && b = 1 && poll = Some 60. then "ok, the first body twice, poll 60s"
  else
    Printf.sprintf "error: %d then %d, poll %s" a b
      (match poll with Some p -> string_of_float p | None -> "-")

(* Two tokens, one cache: the second gets its own 200. *)
let fresh a b =
  if a = 1 && b = 2 then "ok, 1 then 2"
  else Printf.sprintf "error: %d then %d" a b

(* A request target with escapes of unreserved characters, sub-delimiters,
   ':', '@', '/' and '%': sent as is, the server sees it as is. *)
let target_path id = "/target/a%41b%2Bc%3Ad%40e%21f%2Fg%25h~i/" ^ id

let target_op id =
  let module R = Openapi_runtime in
  R.make ~meth:`GET ~path:(target_path id)
    ~query:[ ("q", "+A") ]
    ~response:R.Text ()

(* What to_http makes of it (the query value encoded: "%2BA"). *)
let same_target id got =
  if got = target_path id ^ "?q=%2BA" then "ok, sent as built"
  else "error: the server saw " ^ got

(* An error that is an HTTP status [status], not a transport error (such
   as a timeout, or a broken pipe while the request body is written). *)
let http_status status e =
  let m = Format.asprintf "%a" Openapi_runner.pp_error e in
  match e with
  | Openapi_runner.Transport _ | Not_sent _ | Unsendable _ -> "error: " ^ m
  | _ when String.starts_with ~prefix:(Printf.sprintf "HTTP %d" status) m ->
      "ok, HTTP " ^ string_of_int status
  | _ -> "error: " ^ m

(* A client's headers, replacing an operation's, a call's replacing them;
   the same client with other credentials ([Client.with_auth]). *)
let client_headers l =
  if
    l
    = [
        "Bearer a; client";
        "Bearer a; client";
        "Bearer a; call";
        "Bearer b; client";
      ]
  then "ok, its headers over the op's, the call's over them, other credentials"
  else "error: " ^ String.concat " | " l

(* A body of 100,000 bytes, decoded, and how it was sent (X-Encoded). *)
let decoded n headers =
  let encoding =
    Option.value ~default:"-"
      (List.find_map
         (fun (k, v) ->
           if String.lowercase_ascii k = "x-encoded" then Some v else None)
         headers)
  in
  if n = 100000 then Printf.sprintf "ok, %d bytes, sent %s" n encoding
  else Printf.sprintf "error: %d bytes, sent %s" n encoding

(* A download of 100,000 bytes, asked for with Accept-Encoding: gzip:
   its body as sent (gzip's magic bytes), or decoded (fetch). *)
let downloaded body headers =
  let encoding =
    Option.value ~default:"-"
      (List.find_map
         (fun (k, v) ->
           if String.lowercase_ascii k = "x-encoded" then Some v else None)
         headers)
  in
  let n = String.length body in
  if n = 100000 then Printf.sprintf "ok, decoded, sent %s" encoding
  else if encoding = "gzip" && n > 2 && body.[0] = '\x1f' && body.[1] = '\x8b'
  then "ok, as sent, sent gzip"
  else Printf.sprintf "error: %d bytes, sent %s" n encoding

(* The request target of a URL with a fragment and no path: "/". *)
let fragment_target got =
  if got = "/" then "ok, sent /" else "error: the server saw " ^ got

(* A credentials provider for /fresh (fault_server.py): it keeps a token,
   "stale" at first, and renews it, to "fresh", only if the rejected
   headers hold it, as a provider shared by concurrent requests should. *)
type provider = { mutable token : string; mutable renewals : int }

let provider () = { token = "stale"; renewals = 0 }

let provide p ?rejected () =
  (match rejected with
  | Some h when List.assoc_opt "Authorization" h = Some ("Bearer " ^ p.token) ->
      p.token <- "fresh";
      p.renewals <- p.renewals + 1
  | Some _ | None -> ());
  [ ("Authorization", "Bearer " ^ p.token) ]

(* The outcome of a /fresh case: [answer] if the provider renewed its token
   once, and no log line shows a token. *)
let renewed ?(logged = []) p answer =
  if List.exists (contains "Bearer") logged then "error: a token in the log"
  else if p.renewals <> 1 then Printf.sprintf "error: %d renewals" p.renewals
  else answer ^ ", 1 renewal"

(* Plain http to a host that is not local (not-local.invalid): without
   allow_http, refused before it is sent, as the first request and as a
   redirect's; with it, tried, and failing otherwise (there is no such
   host). *)
let cleartext ~direct ~redirect ~allowed =
  let refused = function
    | Error (Openapi_runner.Transport m) ->
        String.starts_with ~prefix:"plain http to not-local.invalid" m
    | _ -> false
  in
  let show = function
    | Ok () -> "done"
    | Error e -> Format.asprintf "%a" Openapi_runner.pp_error e
  in
  match allowed with
  | Error (Openapi_runner.Transport _ | Not_sent _)
    when refused direct && refused redirect && not (refused allowed) ->
      "ok, refused twice, tried with allow_http"
  | _ ->
      Printf.sprintf "error: direct %s; redirect %s; allowed %s" (show direct)
        (show redirect) (show allowed)
