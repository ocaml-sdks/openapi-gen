(* The runtime: pages, server-sent events, decoding, requests (User-Agent,
   credentials), Retry-After and retry predicates, errors, settings from
   the environment and log events. *)

module R = Openapi_runtime

let base_url = "https://api.example.com/v1"

let op ?headers () =
  R.make ~meth:`GET ~path:"/things" ?headers ~response:R.Empty ()

let header name (r : R.http_request) = List.assoc_opt name r.headers
let show = function Some s -> s | None -> "-"

(* [default_user_agent] holds versions: replace it with a placeholder. *)
let ua s =
  let d = R.default_user_agent in
  let n = String.length d and m = String.length s in
  if m >= n && String.sub s (m - n) n = d then
    String.sub s 0 (m - n) ^ "<default>"
  else s

let user_agent () =
  print_endline "== User-Agent";
  Printf.printf "default_user_agent prefix: %b\n"
    (String.starts_with ~prefix:"ocaml-openapi/" R.default_user_agent);
  let auth = R.Token "t" in
  Printf.printf "default: %s\n"
    (ua (show (header "User-Agent" (R.to_http ~base_url ~auth (op ())))));
  Printf.printf "app: %s\n"
    (ua
       (show
          (header "User-Agent"
             (R.to_http ~base_url ~user_agent:"my-app/1.2" ~auth (op ())))));
  Printf.printf "agent: %s\n"
    (show
       (header "User-Agent"
          (R.to_http ~base_url ~agent:"lib/2" ~user_agent:"my-app/1.2" ~auth (op ()))));
  let r =
    R.to_http ~base_url ~user_agent:"my-app/1.2" ~auth
      (op ~headers:[ ("User-Agent", "mine") ] ())
  in
  Printf.printf "set by the op: %s (%d)\n"
    (show (header "User-Agent" r))
    (List.length
       (List.filter
          (fun (k, _) -> String.lowercase_ascii k = "user-agent")
          r.headers))

let getenv vars name = List.assoc_opt name vars

let pp_auth = function
  | R.Token t -> "Token " ^ t
  | R.Headers h -> "Headers " ^ String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) h)

let auth_headers () =
  print_endline "== Auth headers";
  List.iter
    (fun (name, auth) ->
      let r = R.to_http ~base_url:(base_url ^ "/") ~auth (op ()) in
      let hs = List.filter (fun (k, _) -> k <> "User-Agent") r.headers in
      Printf.printf "%s: %s %s\n" name r.url
        (String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) hs)))
    [ ("token", R.Token "tok"); ("headers", R.Headers [ ("x-api-key", "k") ]) ]

let pp_delay = function None -> "none" | Some d -> Printf.sprintf "%.3f" d

let retry_after () =
  print_endline "== Retry-After";
  let now = 784111777. (* Sun, 06 Nov 1994 08:49:37 GMT *) in
  List.iter
    (fun hs ->
      Printf.printf "%s -> %s\n"
        (String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ v) hs))
        (pp_delay (R.Retry.retry_after ~now hs)))
    [
      [];
      [ ("Retry-After", "3") ];
      [ ("retry-after", "1.5") ];
      [ ("retry-after-ms", "250") ];
      [ ("retry-after-ms", "250"); ("Retry-After", "3") ];
      [ ("Retry-After", "0x10") ];
      [ ("Retry-After", "1e3") ];
      [ ("retry-after-ms", "-5") ];
      [ ("Retry-After", "Sun, 06 Nov 1994 08:49:47 GMT") ];
      [ ("Retry-After", "Sun, 06 Nov 1994 08:49:30 GMT") ];
      [ ("Retry-After", "soon") ];
    ];
  Printf.printf "date without now -> %s\n"
    (pp_delay
       (R.Retry.retry_after
          [ ("Retry-After", "Sun, 06 Nov 1994 08:49:47 GMT") ]));
  List.iter
    (fun d ->
      Printf.printf "http_date %S -> %s\n" d
        (match R.Retry.http_date d with
        | None -> "none"
        | Some t -> Printf.sprintf "%.0f" t))
    [
      "Sun, 06 Nov 1994 08:49:37 GMT";
      "Thu, 01 Jan 1970 00:00:00 GMT";
      "Tue, 29 Feb 2028 23:59:59 GMT";
      "06 Nov 1994";
    ]

let retryable () =
  print_endline "== Retry predicates";
  let body = {|{"error":{"type":"overloaded","message":"no"}}|} in
  let decode ?retryable status =
    match
      R.Retry.decode ?retryable
        ~headers:[ ("Retry-After", "2") ]
        (op ()) ~status body
    with
    | `Ok () -> "ok"
    | `Retry (_, d) -> "retry " ^ pp_delay d
    | `Fail _ -> "fail"
  in
  List.iter
    (fun status ->
      Printf.printf "%d: default %s; only 503 %s\n" status (decode status)
        (decode ~retryable:(( = ) 503) status))
    [ 400; 409; 429; 500; 503 ];
  let r = R.Retry.make ~max_retries:5 ~retryable:(fun s -> s = 429) () in
  Printf.printf "make: %d retries, %.1fs, %.1fs, 429 %b, 500 %b\n" r.max_retries
    r.initial_delay r.max_delay (r.retryable 429) (r.retryable 500);
  (* Retry-After: waited for exactly, up to max_retry_after (not capped by
     max_delay); beyond it, give up rather than retry inside the window. *)
  List.iter
    (fun (policy, name, ra) ->
      Printf.printf "%s, Retry-After %s: %s\n" name
        (match ra with Some d -> Printf.sprintf "%.0fs" d | None -> "none")
        (match R.Retry.delay policy ~attempt:1 ~retry_after:ra with
        | Some d when ra <> None -> Printf.sprintf "retry after %.1fs" d
        | Some d -> Printf.sprintf "retry after backoff (%b)" (d >= 0. && d <= policy.max_delay)
        | None -> "give up"))
    [
      (R.Retry.default, "default", Some 2.);
      (R.Retry.default, "default", Some 30.);
      (R.Retry.default, "default", Some 120.);
      (R.Retry.default, "default", None);
      (R.Retry.make ~max_retry_after:300. (), "max_retry_after 300", Some 120.);
    ]

(* Decoding errors: plain text (no ANSI escapes), and the start of a large
   body only. *)
let op_get () = R.make ~meth:`GET ~path:"/v1/models" ~response:R.Empty ()

let errors () =
  print_endline "== Errors";
  let op = R.make ~meth:`GET ~path:"/x" ~response:(R.Json Jsont.int) () in
  (match R.of_http op ~status:200 {|"no"|} with
  | Error (R.Unexpected { reason; _ }) -> Printf.printf "reason has escapes: %b\n" (String.contains reason '\027')
  | _ -> print_endline "decoded?!");
  (match R.of_http op ~status:503 (String.make 200_000 'x') with
  | Error (R.Unexpected { body; _ }) -> Printf.printf "error body kept: %d of 200000 bytes\n" (String.length body)
  | _ -> print_endline "no error?!");
  (* Error bodies: error lists (Cloudflare's), the general forms
     (Anthropic's...), other. *)
  List.iter
    (fun (status, body) ->
      match R.of_http op ~status body with
      | Error e -> Format.printf "%d %-70s %a@." status body R.pp_error e
      | Ok _ -> print_endline "no error?!")
    [
      (400, {|{"success":false,"errors":[{"code":10013,"message":"namespace not found"}],"messages":[]}|});
      (429, {|{"type":"error","error":{"type":"rate_limit_error","message":"Rate limited"},"request_id":"req_1"}|});
      (400, {|{"error":"bad thing"}|});
      (404, {|{"message":"Not Found"}|});
      (400, {|{"success":false,"error":"Not allowed"}|});
      (422, {|{"detail":"Unprocessable"}|});
      (400, {|{"error":{"type":"invalid"},"message":"top-level message"}|});
      (502, {|<html>Bad Gateway</html>|});
    ];
  (* Credentials as headers. *)
  let r = R.to_http ~base_url ~auth:(R.Headers [ ("x-api-key", "k"); ("anthropic-version", "2023-06-01"); ("User-Agent", "mine") ]) (op_get ()) in
  Printf.printf "User-Agent headers: %s\n"
    (String.concat ", " (List.filter_map (fun (k, v) -> if String.lowercase_ascii k = "user-agent" then Some v else None) r.headers));
  print_endline
    (String.concat "; "
       (List.filter_map (fun (k, v) -> if k = "x-api-key" || k = "anthropic-version" then Some (k ^ ": " ^ v) else None) r.headers))

(* An API configured by environment variables. *)
module Github = R.Env_api (struct
  let name = "GITHUB"
  let base_url = Some "https://api.github.com"
  let credentials = [ ("GITHUB_TOKEN", fun t -> R.Token t) ]
  let headers = []
end)

(* An API key in a header, and a version header sent by default. *)
module Anthropic = R.Env_api (struct
  let name = "ANTHROPIC"
  let base_url = Some "https://api.anthropic.com"
  let credentials = [ ("ANTHROPIC_API_KEY", fun k -> R.Headers [ ("x-api-key", k) ]) ]
  let headers = [ ("anthropic-version", "2023-06-01") ]
end)

let config () =
  print_endline "== Env_api";
  let c =
    Github.config_from_env
      ~getenv:(getenv [ ("GITHUB_TOKEN", "tok"); ("GITHUB_BASE_URL", "http://localhost:8787") ])
      ~timeout:5. ~user_agent:"app/1" ~log:ignore ()
  in
  Printf.printf "%s, %s, %.0fs, %s, log %b\n" (pp_auth c.auth) (show c.base_url) c.timeout (show c.user_agent)
    (c.log <> None);
  let c = Github.config_from_env ~getenv:(getenv [ ("GITHUB_TOKEN", "tok") ]) () in
  Printf.printf "default base URL: %s\n" (show c.base_url);
  (match Github.config_from_env ~getenv:(getenv []) () with
  | _ -> print_endline "no credentials: accepted?"
  | exception Failure m -> Printf.printf "no credentials: %s\n" m);
  Printf.printf "Default_api base URL: %s\n" (show R.Default_api.base_url);
  let c = Anthropic.config_from_env ~getenv:(getenv [ ("ANTHROPIC_API_KEY", "k") ]) () in
  Printf.printf "API key: %s; default headers: %s\n" (pp_auth c.auth)
    (pp_auth (R.with_headers Anthropic.headers c.auth));
  Printf.printf "set by the credentials: %s\n"
    (pp_auth (R.with_headers Anthropic.headers (R.Headers [ ("Anthropic-Version", "2024-01-01") ])));
  Printf.printf "with a token: %s\n" (pp_auth (R.with_headers Anthropic.headers (R.Token "t")));
  match Anthropic.config_from_env ~getenv:(getenv []) () with
  | _ -> print_endline "no credentials: accepted?"
  | exception Failure m -> Printf.printf "no credentials: %s\n" m

let log () =
  print_endline "== Log";
  let levels = [ None; Some "debug"; Some "info"; Some "DEBUG"; Some "off" ] in
  List.iter
    (fun level ->
      let vars = match level with None -> [] | Some l -> [ ("OPENAPI_LOG", l) ] in
      Printf.printf "OPENAPI_LOG=%s: %b\n" (show level) (R.Log.from_env ~getenv:(getenv vars) () <> None))
    levels;
  Printf.printf "GITHUB_LOG=debug: %b\n"
    (R.Log.from_env ~var:"GITHUB_LOG" ~getenv:(getenv [ ("GITHUB_LOG", "debug") ]) () <> None);
  let error = R.Retry.timed_out 2. in
  let meth = "GET" and url = "https://api.example.com/v1/things" in
  List.iter
    (fun e -> Format.printf "%a@." R.Log.pp e)
    [
      R.Log.Request { meth; url; attempt = 1 };
      R.Log.Request { meth; url; attempt = 2 };
      R.Log.Response { meth; url; attempt = 1; status = 200; duration = 0.1234 };
      R.Log.Retry { meth; url; attempt = 1; delay = 0.5; error };
      R.Log.Failure { meth; url; attempt = 3; error };
    ]

(* decode_json: error messages on one line, with the path of the value. *)
let decode_json () =
  print_endline "== decode_json";
  let codec =
    Jsont.Object.map (fun notes -> notes)
    |> Jsont.Object.mem "notes"
         (Jsont.list (Jsont.Object.map Fun.id |> Jsont.Object.mem "title" Jsont.string ~enc:Fun.id |> Jsont.Object.finish))
         ~enc:Fun.id
    |> Jsont.Object.finish
  in
  List.iter
    (fun s ->
      Printf.printf "  %-48s %s\n" s
        (match R.decode_json codec s with Ok l -> "ok: " ^ String.concat "," l | Error e -> "error: " ^ e))
    [ {|{"notes":[{"title":"a"},{"title":"b"}]}|}; {|{"notes":[{"title":"a"},{"title":1}]}|}; {|{"notes":1}|}; {|[}|}; {|{}|} ]

(* Pages without envelope: integer cursors, backward paging, Link headers. *)
let pages () =
  print_endline "== Pages";
  let item = Jsont.int in
  let list_op ?(query = []) ?backward () =
    R.make ~meth:`GET ~path:"/items" ~query
      ~paging:{ R.cursor_param = Some "after_id"; page_param = None; offset_param = None; backward }
      ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"last_id" ~more:"has_more" item))
      ()
  in
  let next name op body =
    match R.of_http op ~status:200 body with
    | Error e -> Format.printf "  %s: %a@." name R.pp_error e
    | Ok page -> (
        match R.next_page op page with
        | Some op' -> Printf.printf "  %s: next %s\n" name (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
        | None -> Printf.printf "  %s: last page\n" name)
  in
  let body = {|{"data":[3,4],"has_more":true,"first_id":"3","last_id":"4"}|} in
  next "forward" (list_op ()) body;
  next "backward" (list_op ~query:[ ("before_id", "5") ] ~backward:("before_id", "first_id") ()) body;
  next "not an object" (list_op ()) {|[1,2]|};
  let token_op =
    R.make ~meth:`GET ~path:"/files"
      ~paging:{ R.default_paging with cursor_param = Some "page"; page_param = None; offset_param = None }
      ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"next_page" item))
      ()
  in
  next "integer cursor" token_op {|{"data":[1],"next_page":2}|};
  let link_op =
    R.make ~meth:`GET ~path:"/repos/o/r/issues" ~query:[ ("per_page", "2") ]
      ~paging:{ R.default_paging with cursor_param = Some "page"; page_param = None; offset_param = None }
      ~response:(R.Link_page (item, None)) ()
  in
  let link next_page =
    match
      R.of_http link_op ~status:200
        ~headers:
          [ ("Link", Printf.sprintf {|<https://api.github.com/repos/o/r/issues?per_page=2&page=%s>; rel="next", <https://api.github.com/repos/o/r/issues?per_page=2&page=9>; rel="last"|} next_page) ]
        "[1,2]"
    with
    | Error e -> Format.printf "  link: %a@." R.pp_error e
    | Ok page -> (
        match R.next_page link_op page with
        | Some op' -> Printf.printf "  link: %d items, next %s\n" (List.length page.items) (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
        | None -> print_endline "  link: last page")
  in
  link "3";
  (match R.of_http link_op ~status:200 ~headers:[ ("link", {|<https://x/?page=1>; rel="prev"|}) ] "[5]" with
  | Ok page -> Printf.printf "  link, no next: %s\n" (match R.next_page link_op page with Some _ -> "more?!" | None -> "last page")
  | Error e -> Format.printf "  %a@." R.pp_error e);
  (* The list inside an object, with its total count. *)
  let wrapped_op =
    R.make ~meth:`GET ~path:"/repos/o/r/actions/runs"
      ~paging:{ R.default_paging with cursor_param = Some "page"; page_param = None; offset_param = None }
      ~response:(R.Link_page (item, Some "workflow_runs")) ()
  in
  let wrapped body =
    match R.of_http wrapped_op ~status:200 ~headers:[ ("Link", {|<https://x/?page=2>; rel="next"|}) ] body with
    | Error e -> Format.printf "  wrapped: %a@." R.pp_error e
    | Ok page ->
        Printf.printf "  wrapped: %s, total %s, next %s\n"
          (String.concat "," (List.map string_of_int page.items))
          (match page.info with Some { total_count = Some n; _ } -> string_of_int n | _ -> "-")
          (match R.next_page wrapped_op page with Some op' -> List.assoc "page" op'.query | None -> "-")
  in
  wrapped {|{"total_count":7,"workflow_runs":[1,2]}|};
  wrapped {|{"workflow_runs":[3]}|};
  wrapped {|{"total_count":7}|};
  wrapped {|{"total_count":7,"workflow_runs":["x"]}|};
  wrapped {|{"total_count":null,"workflow_runs":null}|};
  (* The next page is the next URL's query: whatever its parameter (page
     here, the op takes after), with commas in it. *)
  let after_op =
    R.make ~meth:`GET ~path:"/repos/o/r/code-scanning/alerts" ~query:[ ("per_page", "1") ]
      ~paging:{ R.default_paging with cursor_param = Some "after"; page_param = None; offset_param = None }
      ~response:(R.Link_page (item, None)) ()
  in
  (match
     R.of_http after_op ~status:200
       ~headers:[ ("Link", {|<https://x/repos/o/r/issues?labels=a,b&per_page=1&page=2>; rel="next", <https://x/?page=5>; rel="last"|}) ]
       "[1]"
   with
  | Ok page -> (
      match R.next_page after_op page with
      | Some op' -> Printf.printf "  next URL's query: %s\n" (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
      | None -> print_endline "  next URL's query: none?!")
  | Error e -> Format.printf "  %a@." R.pp_error e);
  (* Empty 2xx bodies: null for an optional response, an empty page. *)
  let opt_op = R.make ~meth:`PUT ~path:"/x" ~response:(R.Json (Jsont.option Jsont.int)) () in
  (match R.of_http opt_op ~status:204 "" with
  | Ok None -> print_endline "  204, empty: None"
  | Ok (Some _) -> print_endline "  204, empty: Some?!"
  | Error e -> Format.printf "  204, empty: %a@." R.pp_error e);
  (match R.of_http link_op ~status:204 "" with
  | Ok p -> Printf.printf "  204, empty list: %d items\n" (List.length p.items)
  | Error e -> Format.printf "  204, empty list: %a@." R.pp_error e);
  (* A redirect, for an op that only answers with one. *)
  let raw_op = R.make ~meth:`GET ~path:"/zipball" ~response:R.Raw () in
  match R.of_http raw_op ~status:302 ~headers:[ ("Location", "https://codeload.example/z") ] "" with
  | Ok r -> Printf.printf "  302: %d %s\n" r.status (Option.value ~default:"-" (List.assoc_opt "location" r.headers))
  | Error e -> Format.printf "  302: %a@." R.pp_error e

(* Server-sent events: an empty chunk after a lone CR, a byte order mark. *)
let sse () =
  print_endline "== Sse";
  let events chunks =
    let p = R.Sse.parser () in
    let fed = List.concat_map (R.Sse.feed p) chunks in
    let all = fed @ R.Sse.finish p in
    String.concat " | " (List.map (fun (e : R.Sse.event) -> Printf.sprintf "%S" e.data) all)
  in
  Printf.printf "  CR, empty chunk, LF: %s\n" (events [ "data: a\r"; ""; "\ndata: b\r\n\r\n" ]);
  Printf.printf "  BOM: %s\n" (events [ "\xEF\xBB\xBFdata: a\n\n" ]);
  Printf.printf "  BOM in pieces: %s\n" (events [ "\xEF"; "\xBB\xBFda"; "ta: b\n\n" ])

let () =
  pages ();
  sse ();
  decode_json ();
  user_agent ();
  auth_headers ();
  retry_after ();
  retryable ();
  errors ();
  config ();
  log ()
