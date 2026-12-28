(* The runtime: pages, server-sent events, decoding, requests (User-Agent,
   credentials), Retry-After and retry predicates, errors, settings from
   the environment and log events. *)

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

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
          (R.to_http ~base_url ~agent:"lib/2" ~user_agent:"my-app/1.2" ~auth
             (op ()))));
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
  | R.Headers h ->
      "Headers " ^ String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) h)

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
      (* RFC 9110's obsolete forms, which a recipient must read. *)
      "Sunday, 06-Nov-94 08:49:37 GMT";
      "Sun Nov  6 08:49:37 1994";
      "Fri, 29 Feb 2019 00:00:00 GMT";
    ]

let retryable () =
  print_endline "== Retry predicates";
  let body = {|{"error":{"type":"overloaded","message":"no"}}|} in
  let decode ?rules status =
    match
      R.Retry.decode ?rules ~now:0.
        ~headers:[ ("Retry-After", "2") ]
        (op ()) ~status body
    with
    | `Ok () -> "ok"
    | `Error (_, R.Retry.Retry { delay; safe }) ->
        Printf.sprintf "retry %s%s" (pp_delay delay)
          (if safe then " (safe)" else "")
    | `Error (_, R.Retry.Rate_limit { delay; _ }) ->
        "rate limit " ^ pp_delay delay
    | `Error (_, R.Retry.Fail) -> "fail"
  in
  let conflict =
    { R.Retry.default_rules with classify = R.Retry.classify ~conflict:true }
  in
  let github = R.Retry.github_rules in
  (* The wrapper over another classification: 403 rate limits, and 409s. *)
  let both =
    {
      conflict with
      classify = R.Retry.forbidden_rate_limits (R.Retry.classify ~conflict:true);
    }
  in
  List.iter
    (fun status ->
      Printf.printf
        "%d: default %s; retrying 409 %s; GitHub's %s; 403s and 409s %s\n"
        status (decode status)
        (decode ~rules:conflict status)
        (decode ~rules:github status)
        (decode ~rules:both status))
    [ 200; 400; 403; 408; 409; 429; 500; 503 ];
  let r = R.Retry.make ~max_retries:5 ~rate_limit_delay:2. () in
  Printf.printf "make: %d retries, %.1fs, %.1fs, rate limits %s\n" r.max_retries
    r.initial_delay r.max_delay
    (pp_delay r.rate_limit_delay);
  (* Retry-After: waited for exactly, up to max_retry_after (not capped by
     max_delay); beyond it, give up rather than retry inside the window. *)
  List.iter
    (fun (policy, name, ra) ->
      Printf.printf "%s, Retry-After %s: %s\n" name
        (match ra with Some d -> Printf.sprintf "%.0fs" d | None -> "none")
        (match R.Retry.delay policy ~attempt:1 ~retry_after:ra with
        | Some d when ra <> None -> Printf.sprintf "retry after %.1fs" d
        | Some d ->
            Printf.sprintf "retry after backoff (%b)"
              (d >= 0. && d <= policy.max_delay)
        | None -> "give up"))
    [
      (R.Retry.default, "default", Some 2.);
      (R.Retry.default, "default", Some 30.);
      (R.Retry.default, "default", Some 120.);
      (R.Retry.default, "default", None);
      (R.Retry.make ~max_retry_after:300. (), "max_retry_after 300", Some 120.);
    ]

(* Rate limits: GitHub's primary (403 or 429 with x-ratelimit-remaining: 0
   and x-ratelimit-reset) and secondary limits (a message, maybe a
   Retry-After), other 429s. *)
let rate_limits () =
  print_endline "== Rate limits";
  let now = 1_764_670_000. in
  let reset = Printf.sprintf "%.0f" (now +. 30.) in
  let primary =
    {|{"message":"API rate limit exceeded for 192.0.2.1.","documentation_url":"https://docs.github.com/rest/overview/rate-limits-for-the-rest-api"}|}
  in
  let secondary =
    {|{"message":"You have exceeded a secondary rate limit. Please wait a few minutes before you try again.","documentation_url":"https://docs.github.com/"}|}
  in
  let gh =
    [
      ("x-ratelimit-limit", "60");
      ("x-ratelimit-used", "60");
      ("x-github-request-id", "C0DE:1234");
      ("Server", "github.com");
      ("Set-Cookie", "secret");
    ]
  in
  let show_verdict = function
    | R.Retry.Fail -> "fail"
    | R.Retry.Retry { delay; safe } ->
        Printf.sprintf "retry %s, safe %b" (pp_delay delay) safe
    | R.Retry.Rate_limit { delay; reset; minimum } ->
        Printf.sprintf "rate limit, delay %s, reset %s%s" (pp_delay delay)
          (match reset with Some r -> R.utc r | None -> "-")
          (match minimum with
          | Some m -> Printf.sprintf ", minimum %.0f" m
          | None -> "")
  in
  List.iter
    (fun (name, status, headers, body) ->
      match
        R.Retry.decode ~rules:R.Retry.github_rules ~now ~headers (op ()) ~status
          body
      with
      | `Ok () -> Printf.printf "  %s: ok?!\n" name
      | `Error (e, v) -> (
          Format.printf "  %s: %s@.    %a@." name (show_verdict v) R.pp_error e;
          match e with
          | R.Rate_limited { headers; _ } ->
              Printf.printf "    headers: %s\n"
                (String.concat ", "
                   (List.map (fun (k, v) -> k ^ "=" ^ v) headers))
          | _ -> ()))
    [
      ( "primary, 403",
        403,
        gh @ [ ("X-RateLimit-Remaining", "0"); ("X-RateLimit-Reset", reset) ],
        primary );
      ( "primary, 429",
        429,
        gh @ [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", reset) ],
        primary );
      ( "primary, reset passed",
        403,
        [
          ("x-ratelimit-remaining", "0");
          ("x-ratelimit-reset", Printf.sprintf "%.0f" (now -. 5.));
        ],
        primary );
      ( "primary, reset in seconds",
        429,
        [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "12") ],
        primary );
      ( "primary and Retry-After",
        403,
        [
          ("x-ratelimit-remaining", "0");
          ("x-ratelimit-reset", reset);
          ("retry-after", "7");
        ],
        primary );
      ( "secondary, Retry-After",
        403,
        gh @ [ ("x-ratelimit-remaining", "4990"); ("retry-after", "5") ],
        secondary );
      ( "secondary, no delay",
        403,
        gh @ [ ("x-ratelimit-remaining", "4990"); ("x-ratelimit-reset", reset) ],
        secondary );
      ( "abuse detection (older)",
        403,
        [],
        {|{"message":"You have triggered an abuse detection mechanism."}|} );
      ( "429, nothing else",
        429,
        [],
        {|{"error":{"type":"rate_limit_error","message":"slow down"}}|} );
      ( "429, reset without remaining",
        429,
        [ ("x-ratelimit-reset", reset) ],
        {|{"message":"rate limited"}|} );
      ( "429, reset, remaining 5",
        429,
        [ ("x-ratelimit-remaining", "5"); ("x-ratelimit-reset", reset) ],
        {|{"message":"rate limited"}|} );
      ( "429, the IETF draft's RateLimit field",
        429,
        [ ("RateLimit", "\"hour\";r=100;t=3000, \"minute\";r=0;t=12") ],
        {|{"message":"rate limited"}|} );
      ( "429, Cloudflare's",
        429,
        [ ("cf-ray", "8f00-AMS") ],
        {|{"success":false,"errors":[{"code":10000,"message":"Rate limited"}],"messages":[]}|}
      );
      ( "403, forbidden",
        403,
        gh @ [ ("x-ratelimit-remaining", "4990") ],
        {|{"message":"Resource not accessible by integration"}|} );
      ( "403, remaining 0 elsewhere",
        404,
        [ ("x-ratelimit-remaining", "0") ],
        {|{"message":"Not Found"}|} );
    ];
  (* The same 403s under the default rules: permission errors. *)
  let verdict rules status headers body =
    match R.Retry.decode ~rules ~now ~headers (op ()) ~status body with
    | `Error (_, v) -> show_verdict v
    | `Ok () -> "ok?!"
  in
  Printf.printf "  default rules: primary 403 %s, secondary 403 %s, 429 %s\n"
    (verdict R.Retry.default_rules 403
       [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", reset) ]
       primary)
    (verdict R.Retry.default_rules 403 [ ("retry-after", "5") ] secondary)
    (verdict R.Retry.default_rules 429 [] secondary);
  let wrapped =
    R.Retry.forbidden_rate_limits (R.Retry.classify ~conflict:true)
  in
  let rules = { R.Retry.default_rules with classify = wrapped } in
  Printf.printf
    "  wrapper over classify ~conflict:true: primary 403 %s, plain 403 %s, 409 \
     %s\n"
    (verdict rules 403
       [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", reset) ]
       primary)
    (verdict rules 403 [] {|{"message":"Must have admin rights"}|})
    (verdict rules 409 [] "{}");
  (* Stripe's: Stripe-Should-Retry decides first, then 409 and 5xx. *)
  let stripe =
    R.Retry.should_retry_header "Stripe-Should-Retry"
      (R.Retry.classify ~conflict:true)
  in
  List.iter
    (fun (name, status, headers) ->
      Printf.printf "  Stripe-Should-Retry, %s: %s\n" name
        (show_verdict (stripe ~now ~status ~headers "{}")))
    [
      ("500, false", 500, [ ("Stripe-Should-Retry", "false") ]);
      ("400, true", 400, [ ("stripe-should-retry", "true") ]);
      ( "429, true",
        429,
        [ ("stripe-should-retry", "true"); ("retry-after", "2") ] );
      ("409, none", 409, []);
      ("503, none", 503, []);
      ("400, other value", 400, [ ("stripe-should-retry", "maybe") ]);
    ];
  (* RateLimit-Remaining and RateLimit-Reset, without x- (the IETF
     draft's), and Hetzner's errors: a 409 retried for the code conflict
     only. *)
  let hetzner =
    R.Retry.retry_error_codes [ "conflict" ] (R.Retry.classify ~conflict:false)
  in
  List.iter
    (fun (name, status, headers, body) ->
      Printf.printf "  Error codes, %s: %s\n" name
        (show_verdict (hetzner ~now ~status ~headers body)))
    [
      ( "429, RateLimit-Reset",
        429,
        [ ("RateLimit-Remaining", "0"); ("RateLimit-Reset", reset) ],
        {|{"error":{"code":"rate_limit_exceeded","message":"limit reached"}}|}
      );
      ( "409 conflict",
        409,
        [],
        {|{"error":{"code":"conflict","message":"The resource has changed","details":{}}}|}
      );
      ( "409 uniqueness_error",
        409,
        [],
        {|{"error":{"code":"uniqueness_error","message":"already exists"}}|} );
      ( "423 locked",
        423,
        [],
        {|{"error":{"code":"locked","message":"an action is running"}}|} );
      ("503", 503, [], {|{"error":{"code":"unavailable","message":"later"}}|});
    ];
  (* GraphQL's rate limits, in a 200: GitHub's primary (RATE_LIMITED,
     remaining 0), its secondary (the message), and a message about it in
     the data, which is not one. *)
  let graphql = R.Retry.graphql_rate_limits wrapped in
  List.iter
    (fun (name, headers, body) ->
      Printf.printf "  GraphQL, %s: %s\n" name
        (show_verdict (graphql ~now ~status:200 ~headers body)))
    [
      ( "primary",
        [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", reset) ],
        {|{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}|}
      );
      ( "secondary",
        [ ("x-ratelimit-remaining", "4990"); ("x-ratelimit-reset", reset) ],
        {|{"errors":[{"message":"You have exceeded a secondary rate limit. Please wait a few minutes before you try again."}]}|}
      );
      ( "secondary, Retry-After",
        [ ("x-ratelimit-remaining", "4990"); ("retry-after", "5") ],
        {|{"errors":[{"message":"You have exceeded a secondary rate limit."}]}|}
      );
      ( "secondary, remaining 0",
        [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", reset) ],
        {|{"errors":[{"message":"You have exceeded a secondary rate limit."}]}|}
      );
      ( "the message in the data",
        [ ("x-ratelimit-remaining", "4990") ],
        {|{"data":{"title":"secondary rate limit"},"errors":[{"type":"NOT_FOUND","message":"Could not resolve"}]}|}
      );
      (* Shopify's: the wait for 502 points at 100 a second, with 2
         available. *)
      ( "Shopify, throttled",
        [],
        {|{"errors":[{"message":"Throttled","extensions":{"code":"THROTTLED"}}],"extensions":{"cost":{"requestedQueryCost":502,"actualQueryCost":null,"throttleStatus":{"maximumAvailable":2000.0,"currentlyAvailable":2,"restoreRate":100.0}}}}|}
      );
      ( "Shopify, throttled, the points there",
        [],
        {|{"errors":[{"message":"Throttled","extensions":{"code":"THROTTLED"}}],"extensions":{"cost":{"requestedQueryCost":50,"actualQueryCost":null,"throttleStatus":{"maximumAvailable":2000.0,"currentlyAvailable":80,"restoreRate":100.0}}}}|}
      );
      ( "Shopify, throttled, more than the bucket",
        [],
        {|{"errors":[{"message":"Throttled","extensions":{"code":"THROTTLED"}}],"extensions":{"cost":{"requestedQueryCost":2500,"actualQueryCost":null,"throttleStatus":{"maximumAvailable":2000.0,"currentlyAvailable":80,"restoreRate":100.0}}}}|}
      );
      ( "Shopify, throttled, no cost",
        [],
        {|{"errors":[{"message":"Throttled","extensions":{"code":"THROTTLED"}}]}|}
      );
      (* Linear's: the complexity of the hour spent, whole again in 30 s
         (milliseconds); then requests left, which is not a rate limit by
         itself. *)
      ( "Linear, complexity spent",
        [
          ("x-ratelimit-requests-remaining", "4000");
          ("x-ratelimit-requests-reset", reset ^ "000");
          ("x-ratelimit-complexity-remaining", "0");
          ("x-ratelimit-complexity-reset", reset ^ "000");
        ],
        {|{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}|}
      );
      ( "Linear, budgets left",
        [
          ("x-ratelimit-requests-remaining", "4000");
          ("x-ratelimit-requests-reset", reset ^ "000");
        ],
        {|{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}|}
      );
    ];
  (* A 429, classified by the base rules, given the reset of Linear's spent
     budget. *)
  Printf.printf "  GraphQL, Linear, a 429, requests spent: %s\n"
    (show_verdict
       (graphql ~now ~status:429
          ~headers:
            [
              ("x-ratelimit-requests-remaining", "0");
              ("x-ratelimit-requests-reset", reset ^ "000");
            ]
          ""));
  (* Delays: the server's (up to max_retry_after, else fail at once), else
     the minimum delay doubling (GitHub's 60 s), else backoff. *)
  let github = { R.Retry.default_rules with rate_limit_delay = 60. } in
  let decide ?(policy = R.Retry.default) ?(rules = R.Retry.default_rules)
      ?(idempotent = true) attempt v =
    match R.Retry.decide policy rules ~idempotent ~attempt v with
    | None -> "give up"
    | Some d -> Printf.sprintf "%.1fs" d
  in
  let limit delay =
    R.Retry.Rate_limit { delay; reset = None; minimum = None }
  in
  Printf.printf
    "  reset in 30s: %s; in 3600s: %s; with max_retry_after 4000: %s\n"
    (decide 1 (limit (Some 31.)))
    (decide 1 (limit (Some 3601.)))
    (decide
       ~policy:(R.Retry.make ~max_retry_after:4000. ())
       1 (limit (Some 3601.)));
  Printf.printf
    "  no delay, GitHub's rules: %s, %s, %s (max_retry_after 300: %s, %s; 3 \
     retries: %s)\n"
    (decide ~rules:github 1 (limit None))
    (decide ~rules:github 2 (limit None))
    (decide ~rules:github 3 (limit None))
    (decide ~rules:github
       ~policy:(R.Retry.make ~max_retry_after:300. ())
       2 (limit None))
    (decide ~rules:github
       ~policy:(R.Retry.make ~max_retry_after:300. ~max_retries:3 ())
       3 (limit None))
    (decide ~rules:github
       ~policy:(R.Retry.make ~max_retry_after:300. ~max_retries:3 ())
       4 (limit None));
  Printf.printf "  no delay, rate_limit_delay 1 in the policy: %s, %s\n"
    (decide ~rules:github
       ~policy:(R.Retry.make ~rate_limit_delay:1. ())
       1 (limit None))
    (decide ~rules:github
       ~policy:(R.Retry.make ~rate_limit_delay:1. ())
       2 (limit None));
  let backoff d = match d with Some d -> d >= 0. && d <= 8. | None -> false in
  Printf.printf "  no delay, default rules: backoff %b\n"
    (backoff
       (R.Retry.decide R.Retry.default R.Retry.default_rules ~idempotent:true
          ~attempt:1 (limit None)));
  (* GitHub's secondary limit without Retry-After: 60 s, then 120 s, with
     the default rules too; the policy's minimum still wins. *)
  let secondary_verdict =
    R.Retry.classify ~now ~status:429 ~headers:[] secondary
  in
  Printf.printf
    "  secondary message (429), default rules: %s, %s, %s; policy's 1s: %s; 0 \
     (backoff): %b\n"
    (decide
       ~policy:(R.Retry.make ~max_retry_after:300. ~max_retries:3 ())
       1 secondary_verdict)
    (decide
       ~policy:(R.Retry.make ~max_retry_after:300. ~max_retries:3 ())
       2 secondary_verdict)
    (decide 2 secondary_verdict)
    (decide ~policy:(R.Retry.make ~rate_limit_delay:1. ()) 1 secondary_verdict)
    (backoff
       (R.Retry.decide
          (R.Retry.make ~rate_limit_delay:0. ())
          R.Retry.default_rules ~idempotent:true ~attempt:1 secondary_verdict));
  Printf.printf "  rate limit, not idempotent: %s; no_retry: %s\n"
    (decide ~idempotent:false 1 (limit (Some 2.)))
    (decide ~policy:R.Retry.none 1 (limit (Some 2.)))

(* Idempotency: by method, the API's rules, the op, the caller; an
   idempotency key, made once per request and kept by every attempt. *)
let idempotency () =
  print_endline "== Idempotency";
  let stripe =
    { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
  in
  let cloudflare =
    {
      R.Retry.default_rules with
      classify = R.Retry.classify ~conflict:true;
      retry_all_methods = true;
    }
  in
  let auth = R.Token "t" in
  let show ?rules ?idempotent ?op_idempotent ?(headers = []) meth =
    let op =
      R.make ~meth ~path:"/x" ~headers ?idempotent:op_idempotent
        ~response:R.Empty ()
    in
    let r, idem =
      R.Retry.prepare ?rules ?idempotent op (R.to_http ~base_url ~auth op)
    in
    let key =
      List.find_map
        (fun (k, v) ->
          if String.lowercase_ascii k = "idempotency-key" then Some v else None)
        r.headers
    in
    let after verdict =
      match
        R.Retry.decide R.Retry.default
          (Option.value rules ~default:R.Retry.default_rules)
          ~idempotent:idem ~attempt:1 verdict
      with
      | Some _ -> "retry"
      | None -> "fail"
    in
    Printf.sprintf "%b (503: %s, transport: %s, 429: %s)%s" idem
      (after (R.Retry.Retry { delay = None; safe = false }))
      (after R.Retry.transport)
      (after
         (R.Retry.Rate_limit { delay = Some 1.; reset = None; minimum = None }))
      (match key with
      | None -> ""
      | Some k when String.length k = 36 && k.[14] = '4' -> ", a new key"
      | Some k -> ", key " ^ k)
  in
  List.iter
    (fun (name, m) -> Printf.printf "  %s: %s\n" name (show m))
    [
      ("GET", `GET);
      ("PUT", `PUT);
      ("DELETE", `DELETE);
      ("POST", `POST);
      ("PATCH", `PATCH);
    ];
  Printf.printf "  POST, retrying all methods: %s\n"
    (show ~rules:cloudflare `POST);
  Printf.printf "  POST, op idempotent: %s\n" (show ~op_idempotent:true `POST);
  Printf.printf "  POST, caller idempotent: %s\n" (show ~idempotent:true `POST);
  Printf.printf "  GET, caller not idempotent: %s\n"
    (show ~idempotent:false `GET);
  Printf.printf "  PUT, op not idempotent, caller idempotent: %s\n"
    (show ~op_idempotent:false ~idempotent:true `PUT);
  Printf.printf "  POST, idempotency key: %s\n" (show ~rules:stripe `POST);
  Printf.printf "  GET, idempotency key: %s\n" (show ~rules:stripe `GET);
  Printf.printf "  POST, the op's key: %s\n"
    (show ~rules:stripe ~headers:[ ("idempotency-key", "mine") ] `POST);
  Printf.printf "  POST, the op's key, no rules: %s\n"
    (show ~headers:[ ("Idempotency-Key", "mine") ] `POST);
  (* One key per request: the same for every attempt (the runners send
     the prepared request), another for the next request. *)
  let op = R.make ~meth:`POST ~path:"/charges" ~response:R.Empty () in
  let r1, _ = R.Retry.prepare ~rules:stripe op (R.to_http ~base_url ~auth op) in
  let r2, _ = R.Retry.prepare ~rules:stripe op (R.to_http ~base_url ~auth op) in
  let key (r : R.http_request) = List.assoc "Idempotency-Key" r.headers in
  Printf.printf "  two requests, two keys: %b\n" (key r1 <> key r2);
  (* 409, per API. *)
  let conflict rules =
    match R.Retry.decode ~rules ~now:0. ~headers:[] op ~status:409 "{}" with
    | `Error (_, R.Retry.Fail) -> "fail"
    | `Error (_, R.Retry.Retry { safe; _ }) ->
        Printf.sprintf "retry (safe %b)" safe
    | _ -> "?"
  in
  Printf.printf "  409: default %s, Cloudflare's %s\n"
    (conflict R.Retry.default_rules)
    (conflict cloudflare)

(* Redirects: Location resolution, origins, methods, bodies and
   credentials. *)
let redirects () =
  print_endline "== Redirects";
  let base = "https://api.example.com/v1/repos/o/r?x=1" in
  List.iter
    (fun l ->
      Printf.printf "  %-40s %s\n" l (show (R.Redirect.resolve ~base l)))
    [
      "https://codeload.example.com/o/r/zip/main#frag";
      "//other.example.com/a/b";
      "/v2/repos/o/r";
      "../r2";
      "./a/./b/../c";
      "r3?y=2";
      "?y=2";
      "";
      "#top";
      "HTTP://Example.COM";
    ];
  List.iter
    (fun (a, b) ->
      Printf.printf "  same origin %s %s: %b\n" a b (R.Redirect.same_origin a b))
    [
      ("https://API.example.com/a", "https://api.example.com:443/b");
      ("http://h/a", "http://h:80/b");
      ("https://h/a", "http://h/a");
      ("http://127.0.0.1:8797/a", "http://127.0.0.1:8798/a");
      ("http://[::1]:8797/a", "http://[::1]:8797/b");
      ("https://user@h/a", "https://h/a");
    ];
  let request ?(meth = "POST") ?(body = Some "{}") headers =
    {
      R.meth;
      url = "https://api.example.com/v1/things";
      headers;
      body;
      secret = false;
    }
  in
  let show_request = function
    | None -> "not followed"
    | Some (r : R.http_request) ->
        Printf.sprintf "%s %s [%s]%s" r.meth r.url
          (String.concat "; " (List.map fst r.headers))
          (match r.body with Some b -> " body " ^ b | None -> "")
  in
  let headers =
    [
      ("Authorization", "Bearer t");
      ("x-api-key", "k");
      ("Idempotency-Key", "i");
      ("Content-Type", "application/json");
      ("User-Agent", "u");
    ]
  in
  let credentials = R.Redirect.credentials (R.Headers [ ("x-api-key", "k") ]) in
  List.iter
    (fun (name, status, location) ->
      Printf.printf "  %s: %s\n" name
        (show_request
           (R.Redirect.next ~credentials (request headers) ~status
              ~headers:
                (match location with
                | Some l -> [ ("Location", l) ]
                | None -> []))))
    [
      ("301, same host", 301, Some "/v1/things2");
      ("302, other host", 302, Some "https://elsewhere.example.com/things");
      ( "307 to http: (a downgrade)",
        307,
        Some "http://api.example.com/v1/things" );
      ("303", 303, Some "/v1/status/1");
      ("308", 308, Some "things3");
      ("308 without Location", 308, None);
      ("302 to file:", 302, Some "file:///etc/passwd");
      ("302 to FTP:", 302, Some "FTP://ftp.example.com/x");
      ("302 to //host (same scheme)", 302, Some "//other.example.com/x");
      ("302 to javascript:", 302, Some "javascript:alert(1)");
      ("304", 304, Some "/x");
      ("302, empty Location", 302, Some "");
      ("302, Location with a fragment", 302, Some "/v1/x#part");
      ("302, Location with CR LF", 302, Some "/x\r\nX-Injected: y");
      ( "302, Location with userinfo",
        302,
        Some "https://u:p@elsewhere.example.com/" );
    ];
  Printf.printf "  302, other host, from a GET: %s\n"
    (show_request
       (R.Redirect.next ~credentials
          (request ~meth:"GET" ~body:None headers)
          ~status:302
          ~headers:[ ("location", "https://elsewhere.example.com/things") ]));
  Printf.printf "  303 from a GET: %s\n"
    (show_request
       (R.Redirect.next
          (request ~meth:"GET" ~body:None [])
          ~status:303
          ~headers:[ ("location", "/y") ]));
  Printf.printf "  token credentials: %s\n"
    (String.concat ", " (R.Redirect.credentials (R.Token "t")));
  Format.printf "  too many: %a@." R.pp_error (R.Redirect.too_many ~status:302);
  let raw = R.make ~meth:`GET ~path:"/zipball" ~response:R.Raw ()
  and json = R.make ~meth:`GET ~path:"/x" ~response:R.Empty () in
  Printf.printf "  follows: Raw %b, other %b\n" (R.Redirect.follows raw)
    (R.Redirect.follows json);
  (* A redirect that is not followed: an error of its own, whatever its
     body, but not a 304, a 308 without Location, nor a Raw op's 3xx. *)
  let json_op = R.make ~meth:`GET ~path:"/x" ~response:(R.Json Jsont.int) () in
  let show name result =
    match result with
    | Ok _ -> Printf.printf "  %s: ok\n" name
    | Error (R.Redirected { location; _ } as e) ->
        Format.printf "  %s: Redirected (%s): %a@." name location R.pp_error e
    | Error e -> Format.printf "  %s: %a@." name R.pp_error e
  in
  show "302, relative Location"
    (R.of_http json_op ~status:302 ~headers:[ ("Location", "/v2/x") ] "");
  show "301, JSON error body"
    (R.of_http json_op ~status:301
       ~headers:[ ("location", "https://b.example/x") ]
       {|{"message": "moved"}|});
  show "304" (R.of_http json_op ~status:304 ~headers:[ ("Location", "/x") ] "");
  show "308 without Location" (R.of_http json_op ~status:308 "");
  show "302 for a Raw op"
    (R.of_http raw ~status:302 ~headers:[ ("Location", "/x") ] "");
  let e, v =
    R.Retry.failure ~now:0.
      ~headers:[ ("Location", "/elsewhere") ]
      ~status:307 ""
  in
  show
    (Printf.sprintf "failure, 307 (%s)"
       (match v with R.Retry.Fail -> "fail" | _ -> "retry?!"))
    (Error e);
  let e, _ = R.Retry.failure ~now:0. ~headers:[] ~status:302 "" in
  show "failure, 302 without Location" (Error e);
  (* Through the rules, as run decodes: a redirect is never a rate limit,
     whatever its headers say. *)
  let limited =
    [
      ("Location", "/x");
      ("x-ratelimit-remaining", "0");
      ("x-ratelimit-reset", "60");
    ]
  in
  List.iter
    (fun (name, rules) ->
      match
        R.Retry.decode ~rules ~now:0. ~headers:limited json_op ~status:302 ""
      with
      | `Ok _ -> Printf.printf "  decode, %s: ok?!\n" name
      | `Error (e, v) ->
          show
            (Printf.sprintf "decode, %s rules (%s)" name
               (match v with R.Retry.Fail -> "fail" | _ -> "not fail"))
            (Error e))
    [ ("default", R.Retry.default_rules); ("GitHub", R.Retry.github_rules) ]

(* The runners' loop, over the identity monad, with scripted attempts:
   retries after a redirect, the redirect limit, the events. *)
module L = R.Loop (struct
  type 'a t = 'a

  let return x = x
  let bind x f = f x
  let fail e = raise e
end)

(* Poll.Make, the runners' poll, over the identity monad (as Eio's) and
   a clock of its own: each request takes 1 s; the job is done at the
   request [done_at]; [fail] makes the second request and those after it
   fail, after their whole timeout. *)
module P = R.Poll.Make (struct
  type 'a t = 'a

  let return x = x
  let bind x f = f x
  let fail e = raise e
  let catch f h = try f () with e -> h e
end)

(* An SDK's own failure without a response. *)
exception Sdk_timeout

let poll_loop () =
  print_endline "== Poll.Make";
  let clock = ref 0. in
  let run ?deadline ?first ?(done_at = max_int) ?fail ?raise_ ?no_response name
      =
    clock := 0.;
    let n = ref 0 and seen = ref [] in
    let send ~timeout ~retry =
      incr n;
      let r = retry R.Retry.default in
      seen :=
        Printf.sprintf "%.0f s (budget %s)" (timeout 60.)
          (match r.R.Retry.max_elapsed with
          | Some b -> Printf.sprintf "%.0f s" b
          | None -> "none")
        :: !seen;
      match (fail, raise_) with
      | Some e, _ when !n >= 2 ->
          (* A failure after the request's whole timeout. *)
          clock := !clock +. timeout 60.;
          raise (R.Error e)
      | None, Some e when !n >= 2 ->
          clock := !clock +. timeout 60.;
          raise e
      | _ ->
          clock := !clock +. 1.;
          (!n, !n >= done_at)
    in
    let result =
      match
        P.poll
          ~sleep:(fun d -> clock := !clock +. d)
          ~now:(fun () -> !clock)
          ?deadline ?first ?no_response
          ~backoff:{ R.Poll.initial = 2.; multiplier = 1.; max_delay = 2. }
          ~path:"/jobs/1" ~send
          (fun (n, d) -> if d then Some n else None)
      with
      | n -> Printf.sprintf "done at request %d" n
      | exception R.Error e -> Format.asprintf "%a" R.pp_error e
      | exception Sdk_timeout -> "the SDK's own timeout"
    in
    Printf.printf "  %s: %s; requests: %s\n" name result
      (String.concat ", " (List.rev !seen))
  in
  run ~done_at:3 "done at the third request";
  run ~first:(0, true) "an answer in hand, done";
  run ~first:(0, false) ~done_at:1 "an answer in hand, not done";
  run ~deadline:5. "a deadline of 5 s";
  run ~deadline:5. ~fail:(R.Transport "timed out")
    "no response, past the deadline";
  run ~fail:(R.Transport "timed out") "no response, no deadline";
  run ~deadline:5.
    ~fail:(R.Unexpected { status = 404; reason = "Not Found"; body = "" })
    "a 404, past the deadline";
  run ~deadline:5. ~raise_:Sdk_timeout "an SDK's own timeout, past the deadline";
  run ~deadline:5. ~raise_:Sdk_timeout
    ~no_response:(function Sdk_timeout -> true | _ -> false)
    "the same, with the SDK's no_response"

(* Plain http without allow_http: the hosts that it reaches, by their
   names; and the loop, which checks the first request and each
   redirect's, before sending it. *)
let cleartext () =
  print_endline "== Plain http";
  List.iter
    (fun url ->
      let show allow_http =
        match R.cleartext_refusal ~allow_http url with
        | None -> "allowed"
        | Some e -> Format.asprintf "%a" R.pp_error e
      in
      Printf.printf "  %s: %s%s\n" url (show false)
        (if show true = "allowed" then "" else "; refused with allow_http?!"))
    [
      "http://localhost:8080/";
      "http://LocalHost/";
      "http://api.localhost/";
      "http://127.0.0.1/";
      "http://127.9.8.7:99/";
      "http://169.254.169.254/computeMetadata/v1/";
      "http://[::1]:8080/";
      "http://[0:0:0:0:0:0:0:1]/";
      "http://[fe80::1]/";
      "http://[::ffff:127.0.0.1]/";
      "http://[::ffff:10.0.0.1]/";
      "http://[::2]/";
      "http://10.0.0.1/";
      "http://127.0.0.1.example.com/";
      "http://localhost.example.com/";
      "http://pubsub-emulator:8085/";
      "http://metadata.google.internal/";
      "https://api.example.com/";
    ];
  let run name ~allow_http ~first ~location =
    let request =
      R.to_http ~base_url:first ~auth:(R.Headers [])
        (R.make ~meth:`GET ~path:"/x" ~response:R.Text ())
    in
    let sent = ref [] and events = ref [] in
    let once ~attempt:_ ~time_left:_ ~response:_ ~received:_ ~redirect
        (r : R.http_request) =
      sent := r.url :: !sent;
      match location with
      | Some l when List.length !sent = 1 -> (
          match redirect ~status:302 ~headers:[ ("Location", l) ] with
          | Some next -> L.Redirect (302, next)
          | None -> L.Done "not followed (a downgrade)")
      | _ -> L.Done "done"
    in
    let result =
      match
        L.run ~allow_http
          ~log:
            (Some
               (fun e ->
                 events :=
                   (match e with
                   | R.Log.Request _ -> "Request"
                   | Redirect _ -> "Redirect"
                   | Failure _ -> "Failure"
                   | _ -> "other")
                   :: !events))
          ~retry:R.Retry.default ~rules:R.Retry.default_rules ~idempotent:true
          ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
          ~follow:true ~credentials:[]
          ~now:(fun () -> 0.)
          ~sleep:(fun _ -> ())
          ~pace:(fun ~mutation:_ f -> f ())
          request once
      with
      | r -> r
      | exception R.Error e -> Format.asprintf "%a" R.pp_error e
    in
    Printf.printf "  %s: %s; sent %s; events %s\n" name result
      (String.concat ", " (List.rev !sent))
      (String.concat ", " (List.rev !events))
  in
  run "to another host" ~allow_http:false ~first:"http://emulator:8085"
    ~location:None;
  run "to another host, allowed" ~allow_http:true ~first:"http://emulator:8085"
    ~location:None;
  run "redirected from localhost to another host" ~allow_http:false
    ~first:"http://localhost:8085" ~location:(Some "http://emulator:8085/y");
  run "redirected from https to another host's http" ~allow_http:true
    ~first:"https://api.example.com" ~location:(Some "http://emulator/y");
  run "redirected from localhost to localhost" ~allow_http:false
    ~first:"http://localhost:8085" ~location:(Some "/y")

(* A call's time budget (Retry.max_elapsed), with a clock of its own:
   each attempt takes 1 s and fails with a transport error; the delays are
   0.75 s to 1 s. *)
let budget () =
  print_endline "== A call's time budget";
  let clock = ref 0. in
  let request =
    R.to_http ~base_url:"https://api.example.com" ~auth:(R.Headers [])
      (R.make ~meth:`GET ~path:"/x" ~response:R.Text ())
  in
  let run name retry =
    clock := 0.;
    let attempts = ref [] in
    let once ~attempt ~time_left ~response:_ ~received:_ ~redirect:_
        (_ : R.http_request) =
      attempts := (attempt, time_left) :: !attempts;
      clock := !clock +. 1.;
      L.Failed (R.Transport "connection reset", R.Retry.transport)
    in
    let result =
      match
        L.run ~log:None ~retry ~rules:R.Retry.default_rules ~idempotent:true
          ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
          ~follow:true ~credentials:[]
          ~now:(fun () -> !clock)
          ~sleep:(fun d -> clock := !clock +. d)
          ~pace:(fun ~mutation:_ f -> f ())
          request once
      with
      | _ -> "done?!"
      | exception R.Error e -> Format.asprintf "%a" R.pp_error e
    in
    Printf.printf "  %s: attempts %d (%s), then %s\n" name
      (List.length !attempts)
      (String.concat ", "
         (List.rev_map
            (fun (a, l) ->
              Printf.sprintf "%d: %s" a
                (match l with
                | None -> "no budget"
                | Some l ->
                    if l = 2.5 then "2.5 s left"
                    else if l > 0. && l < 1.5 then "less than 1.5 s left"
                    else Printf.sprintf "%.2f s left?!" l))
            !attempts))
      result
  in
  let retry = R.Retry.make ~max_retries:5 ~initial_delay:1. ~max_delay:1. () in
  run "no budget, 5 retries" retry;
  run "a budget of 2.5 s" { retry with max_elapsed = Some 2.5 };
  run "a budget of 0.5 s" { retry with max_elapsed = Some 0.5 };
  Printf.printf
    "  cut: 60 s, 2.5 s left: %.1f; none left: %.1f; no budget: %.0f\n"
    (R.Retry.cut 60. (Some 2.5))
    (R.Retry.cut 60. (Some (-1.)))
    (R.Retry.cut 60. None);
  let r = R.Poll.retry ~deadline:40. ~started:100. ~now:130. R.Retry.default in
  Printf.printf "  poll, 10 s before the deadline: budget %s\n"
    (match r.max_elapsed with
    | Some b -> Printf.sprintf "%.0f s" b
    | None -> "none");
  let r = R.Poll.retry ~deadline:40. ~started:100. ~now:139.9 R.Retry.default in
  Printf.printf "  poll, 0.1 s before the deadline: budget %s (min_timeout)\n"
    (match r.max_elapsed with
    | Some b -> Printf.sprintf "%.0f s" b
    | None -> "none");
  let r = R.Poll.retry ~started:100. ~now:130. R.Retry.default in
  Printf.printf "  poll, no deadline: budget %s\n"
    (match r.max_elapsed with
    | Some b -> Printf.sprintf "%.0f s" b
    | None -> "none")

let loop () =
  print_endline "== Loop";
  let events = ref [] in
  let log e = events := Format.asprintf "%a" R.Log.pp e :: !events in
  let run ?(idempotent = false) ?cache ?on_response name script
      (request : R.http_request) =
    events := [];
    let script = ref script in
    let once ~attempt:_ ~time_left:_ ~response ~received ~redirect
        (r : R.http_request) =
      match !script with
      | [] -> L.Done "out of script"
      | step :: rest ->
          script := rest;
          step ~response ~received ~redirect r
    in
    let result =
      match
        L.run ?cache ?on_response ~log:(Some log)
          ~retry:(R.Retry.make ~initial_delay:0. ())
          ~rules:R.Retry.default_rules ~idempotent
          ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
          ~follow:true ~credentials:[]
          ~now:(fun () -> 0.)
          ~sleep:ignore
          ~pace:(fun ~mutation:_ f -> f ())
          request once
      with
      | v -> "done: " ^ v
      | exception R.Error e -> Format.asprintf "error: %a" R.pp_error e
    in
    Printf.printf "  %s: %s\n" name result;
    List.iter (fun e -> Printf.printf "    %s\n" e) (List.rev !events)
  in
  let redirect_to status location ~response ~received:_ ~redirect
      (_ : R.http_request) =
    let headers = [ ("Location", location) ] in
    response ~status ~headers ~body:None;
    match redirect ~status ~headers with
    | Some next -> L.Redirect (status, next)
    | None -> L.Done "not followed"
  in
  let transport ~response:_ ~received:_ ~redirect:_ (_ : R.http_request) =
    L.Failed (R.Transport "connection reset", R.Retry.transport)
  in
  let ok ~response ~received:_ ~redirect:_ (r : R.http_request) =
    response ~status:200 ~headers:[] ~body:None;
    L.Done (r.meth ^ " " ^ r.url)
  in
  let post =
    {
      R.meth = "POST";
      url = "https://api.example.com/v1/jobs";
      headers = [];
      body = Some "{}";
      secret = false;
    }
  in
  run "POST, 303, then a transport error"
    [ redirect_to 303 "/v1/jobs/1"; transport; ok ]
    post;
  run "POST, a transport error" [ transport; ok ] post;
  run "302 six times"
    (List.init 6 (fun _ -> redirect_to 302 "/v1/again"))
    { post with meth = "GET"; body = None };
  (* Conditional requests: a 304 answered from the cache, with the hook
     seeing the 304's headers; validators never follow a redirect. *)
  let validator (r : R.http_request) =
    match List.assoc_opt "If-None-Match" r.headers with
    | Some v -> "If-None-Match " ^ v
    | None -> "no validator"
  in
  let fresh tag body ~response:_ ~received ~redirect:_ (r : R.http_request) =
    let _, _, b =
      received ~status:200
        ~headers:
          [ ("ETag", tag); ("Link", {|<https://h/?page=2>; rel="next"|}) ]
        body
    in
    L.Done (Printf.sprintf "%s, sent with %s" b (validator r))
  in
  let not_modified ~response:_ ~received ~redirect:_ (r : R.http_request) =
    let status, headers, b =
      received ~status:304
        ~headers:[ ("ETag", {|"v1"|}); ("X-Poll-Interval", "60") ]
        ""
    in
    L.Done
      (Printf.sprintf "%d %s, Link kept %b, sent with %s" status b
         (List.mem_assoc "Link" headers)
         (validator r))
  in
  let seen ~response:_ ~received:_ ~redirect:_ (r : R.http_request) =
    L.Done ("after the redirect: " ^ validator r)
  in
  let cache = R.Cache.lru () in
  let get =
    {
      R.meth = "GET";
      url = "https://api.github.com/notifications";
      headers = [ ("Authorization", "Bearer a") ];
      body = None;
      secret = false;
    }
  in
  let on_response ~status ~headers =
    Printf.printf "    on_response: %d, poll interval %s\n" status
      (match R.poll_interval headers with
      | Some d -> Printf.sprintf "%.0fs" d
      | None -> "-")
  in
  run ~cache ~on_response "GET, an ETag" [ fresh {|"v1"|} "first" ] get;
  run ~cache ~on_response "GET again, 304" [ not_modified ] get;
  run ~cache "GET again, redirected" [ redirect_to 302 "/elsewhere"; seen ] get

(* A credentials provider in the loop: its headers at each attempt, a
   renewal after a 401, with the rejected headers, once per call. *)
let credentials () =
  print_endline "== Credentials provider";
  let events = ref [] in
  let log e = events := Format.asprintf "%a" R.Log.pp e :: !events in
  let auth r =
    Option.value (List.assoc_opt "Authorization" r.R.headers) ~default:"none"
  in
  let headers (r : R.http_request) =
    String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ v) r.headers)
  in
  (* A provider that keeps its token, numbered, and renews it only if it is
     still the rejected one; with [fixed], never. *)
  let make_provider ?(fail = false) ?(fixed = false) ?(first = 1) () =
    let token = ref first and calls = ref [] in
    let current () =
      [
        ("Authorization", Printf.sprintf "Bearer t%d" !token);
        ("X-Goog-User-Project", "p");
      ]
    in
    let provider ?rejected () =
      (match rejected with
      | Some h ->
          calls :=
            Printf.sprintf "rejected %s"
              (Option.value (List.assoc_opt "Authorization" h) ~default:"-")
            :: !calls;
          if h = current () && not fixed then incr token
      | None -> calls := "asked" :: !calls);
      if fail then failwith "no token";
      current ()
    in
    (provider, calls)
  in
  let run ?(idempotent = false) ?cache ?keep
      ?(retry = R.Retry.make ~initial_delay:0. ()) ?(provider_fails = false)
      ?fixed ?first name script (request : R.http_request) =
    events := [];
    let provider, calls = make_provider ~fail:provider_fails ?fixed ?first () in
    let script = ref script in
    let once ~attempt:_ ~time_left:_ ~response ~received ~redirect
        (r : R.http_request) =
      match !script with
      | [] -> L.Done "out of script"
      | step :: rest ->
          script := rest;
          step ~response ~received ~redirect r
    in
    let result =
      match
        L.run ?cache ~provider ?keep ~log:(Some log) ~retry
          ~rules:R.Retry.default_rules ~idempotent
          ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
          ~follow:true ~credentials:[ "authorization" ]
          ~now:(fun () -> 0.)
          ~sleep:ignore
          ~pace:(fun ~mutation:_ f -> f ())
          request once
      with
      | v -> "done: " ^ v
      | exception R.Error e -> Format.asprintf "error: %a" R.pp_error e
      | exception Failure m -> "raised: " ^ m
    in
    Printf.printf "  %s: %s\n" name result;
    Printf.printf "    provider: %s\n"
      (match !calls with
      | [] -> "not called"
      | l -> String.concat ", " (List.rev l));
    List.iter (fun e -> Printf.printf "    %s\n" e) (List.rev !events)
  in
  (* A server that accepts the token t2 only. *)
  let server ~response ~received:_ ~redirect:_ (r : R.http_request) =
    if auth r = "Bearer t2" then (
      response ~status:200 ~headers:[] ~body:None;
      L.Done (Printf.sprintf "%s with %s" r.meth (headers r)))
    else (
      response ~status:401 ~headers:[] ~body:None;
      L.Failed
        ( fst
            (R.Retry.failure ~now:0. ~headers:[] ~status:401
               {|{"message":"expired"}|}),
          R.Retry.Fail ))
  in
  let reject ~response ~received:_ ~redirect:_ (_ : R.http_request) =
    response ~status:401 ~headers:[] ~body:None;
    L.Failed
      ( fst
          (R.Retry.failure ~now:0. ~headers:[] ~status:401
             {|{"message":"revoked"}|}),
        R.Retry.Fail )
  in
  (* As [exchange]: any status is an answer. *)
  let answer ~response ~received:_ ~redirect:_ (r : R.http_request) =
    let status = if auth r = "Bearer t2" then 200 else 401 in
    response ~status ~headers:[] ~body:None;
    L.Done (Printf.sprintf "%d with %s" status (auth r))
  in
  let unavailable ~response ~received:_ ~redirect:_ (_ : R.http_request) =
    response ~status:503 ~headers:[] ~body:None;
    L.Failed (R.Transport "503", R.Retry.transport)
  in
  let redirect_to location ~response ~received:_ ~redirect (_ : R.http_request)
      =
    let headers = [ ("Location", location) ] in
    response ~status:302 ~headers ~body:None;
    match redirect ~status:302 ~headers with
    | Some next -> L.Redirect (302, next)
    | None -> L.Done "not followed"
  in
  let seen ~response ~received:_ ~redirect:_ (r : R.http_request) =
    response ~status:200 ~headers:[] ~body:None;
    L.Done (Printf.sprintf "%s with [%s]" r.url (headers r))
  in
  let post =
    {
      R.meth = "POST";
      url = "https://api.example.com/v1/jobs";
      headers = [ ("User-Agent", "a") ];
      body = Some "{}";
      secret = false;
    }
  in
  let get = { post with meth = "GET"; body = None } in
  run "POST, 401, renewed and sent again" [ server; server ] post;
  run "401 twice: a failure" [ reject; reject; seen ] get;
  run "exchange: a 401 answer, renewed" [ answer; answer ] get;
  (* The renewal does not count as a retry: one retry is allowed. *)
  run ~idempotent:true
    ~retry:(R.Retry.make ~max_retries:1 ~initial_delay:0. ())
    "401, then 503, one retry allowed"
    [ server; unavailable; server ]
    get;
  run "a call's Authorization wins" ~keep:[ "authorization" ] [ seen ]
    { get with headers = get.headers @ [ ("Authorization", "Bearer call") ] };
  run "302, same origin: provided again" [ redirect_to "/v1/y"; seen ] get;
  run "302, other origin: none"
    [ redirect_to "https://other.example.com/y"; seen ]
    get;
  run "302 to another origin, then 401: not renewed"
    [ redirect_to "https://other.example.com/y"; server ]
    get;
  run ~provider_fails:true "the provider fails: no attempt" [ seen ] get;
  (* A provider that gives the rejected headers again declines to renew
     them: the request is not sent again. *)
  run ~fixed:true "kept headers after a 401: not sent again" [ reject; seen ]
    post;
  run ~fixed:true "exchange: kept headers, the 401 answer" [ answer; seen ] get;
  (* The provider's headers count in the cache's keys. *)
  let cache = R.Cache.lru () in
  let fresh ~response:_ ~received ~redirect:_ (r : R.http_request) =
    let _, _, b =
      received ~status:200 ~headers:[ ("ETag", {|"v1"|}) ] "first"
    in
    L.Done
      (Printf.sprintf "%s, If-None-Match %b" b
         (List.mem_assoc "If-None-Match" r.headers))
  in
  run ~cache "cache: stored with t1" [ fresh ] get;
  run ~cache "cache: t1 again, a conditional request" [ fresh ] get;
  run ~cache ~first:5 "cache: t5, not" [ fresh ] get;
  (* Invalid headers are refused. *)
  Printf.printf "  invalid header: %s\n"
    (match
       R.add_credentials ~keep:[] [ ("Authorization", "Bearer a\r\nX: y") ] get
     with
    | _ -> "accepted"
    | exception Invalid_argument _ -> "Invalid_argument");
  Printf.printf "  Content-Type, User-Agent and kept names dropped: %s\n"
    (headers
       (R.add_credentials ~keep:[ "X-Call" ]
          [
            ("content-type", "text/plain");
            ("user-agent", "b");
            ("x-call", "provider");
            ("Authorization", "Bearer p");
          ]
          {
            get with
            headers =
              [
                ("User-Agent", "a");
                ("X-Call", "call");
                ("authorization", "Bearer static");
              ];
          }))

(* The cache's rules, request by request. *)
let cache () =
  print_endline "== Cache";
  let get
      ?(headers =
        [ ("Authorization", "Bearer a"); ("Accept", "application/json") ])
      ?(meth = "GET") url =
    { R.meth; url; headers; body = None; secret = false }
  in
  (* [exchange c r ~status ~headers body]: what is sent, and what is
     decoded. *)
  let exchange c r ~status ~headers body =
    let sent, received = R.Cache.prepare (Some c) r in
    let (status, _, body), hit = received ~status ~headers body in
    let v =
      List.filter_map
        (fun (k, v) ->
          if
            List.mem (String.lowercase_ascii k)
              [ "if-none-match"; "if-modified-since" ]
          then Some (k ^ ": " ^ v)
          else None)
        sent.headers
    in
    Printf.sprintf "sent [%s], got %d %S%s" (String.concat "; " v) status body
      (if hit then " (cached)" else "")
  in
  let show name s = Printf.printf "  %s: %s\n" name s in
  let c = R.Cache.lru () in
  let u = "https://api.github.com/repos/o/r" in
  show "first"
    (exchange c (get u) ~status:200 ~headers:[ ("ETag", {|W/"1"|}) ] "one");
  show "then 304" (exchange c (get u) ~status:304 ~headers:[] "");
  show "another token"
    (exchange c
       (get
          ~headers:
            [ ("Authorization", "Bearer b"); ("Accept", "application/json") ]
          u)
       ~status:304 ~headers:[] "");
  show "another Accept"
    (exchange c
       (get
          ~headers:
            [
              ("Authorization", "Bearer a");
              ("Accept", "application/vnd.github.raw");
            ]
          u)
       ~status:200 ~headers:[] "raw");
  show "headers in another order"
    (exchange c
       (get
          ~headers:
            [ ("Accept", "application/json"); ("Authorization", "Bearer a") ]
          u)
       ~status:304 ~headers:[] "");
  show "the caller's own validator"
    (exchange c
       (get
          ~headers:
            [
              ("Authorization", "Bearer a");
              ("Accept", "application/json");
              ("If-None-Match", "x");
            ]
          u)
       ~status:304 ~headers:[] "");
  show "a POST"
    (exchange c (get ~meth:"POST" u) ~status:200
       ~headers:[ ("ETag", "p") ]
       "posted");
  show "a 304 without entry"
    (exchange c (get (u ^ "/x")) ~status:304 ~headers:[] "");
  let u2 = u ^ "/issues" in
  show "Last-Modified"
    (exchange c (get u2) ~status:200
       ~headers:[ ("Last-Modified", "Tue, 01 Dec 2026 10:00:00 GMT") ]
       "issues");
  show "then 304" (exchange c (get u2) ~status:304 ~headers:[] "");
  show "no-store"
    (exchange c
       (get (u ^ "/ns"))
       ~status:200
       ~headers:[ ("ETag", "n"); ("Cache-Control", "private, no-store") ]
       "ns");
  show "then" (exchange c (get (u ^ "/ns")) ~status:304 ~headers:[] "");
  show "no-store in a second Cache-Control"
    (exchange c
       (get (u ^ "/ns2"))
       ~status:200
       ~headers:
         [
           ("Cache-Control", "private");
           ("cache-control", "no-store");
           ("ETag", "n");
         ]
       "ns2");
  show "then" (exchange c (get (u ^ "/ns2")) ~status:304 ~headers:[] "");
  show "a 404 with an ETag"
    (exchange c
       (get (u ^ "/404"))
       ~status:404
       ~headers:[ ("ETag", "e") ]
       "missing");
  show "then" (exchange c (get (u ^ "/404")) ~status:304 ~headers:[] "");
  let small = R.Cache.lru ~size:1 ~max_body:3 () in
  show "size 1: a"
    (exchange small
       (get (u ^ "/a"))
       ~status:200
       ~headers:[ ("ETag", "a") ]
       "aaa");
  show "size 1: b"
    (exchange small
       (get (u ^ "/b"))
       ~status:200
       ~headers:[ ("ETag", "b") ]
       "bbb");
  show "size 1: a again (evicted)"
    (exchange small (get (u ^ "/a")) ~status:304 ~headers:[] "");
  show "a body over max_body"
    (exchange small
       (get (u ^ "/c"))
       ~status:200
       ~headers:[ ("ETag", "c") ]
       "cccc");
  show "then" (exchange small (get (u ^ "/c")) ~status:304 ~headers:[] "");
  Printf.printf "  no cache: %s\n"
    (let sent, received = R.Cache.prepare None (get u) in
     let (status, _, _), hit = received ~status:304 ~headers:[] "" in
     Printf.sprintf "%d headers sent, %d, hit %b" (List.length sent.headers)
       status hit);
  (* Per-call headers: the call's replace the op's. *)
  let op =
    R.make ~meth:`GET ~path:"/x"
      ~headers:[ ("Accept", "application/json"); ("X-A", "1") ]
      ~response:R.Empty ()
  in
  Printf.printf "  add_headers: %s\n"
    (String.concat "; "
       (List.map
          (fun (k, v) -> k ^ ": " ^ v)
          (R.add_headers [ ("accept", "application/vnd.github.raw") ] op)
            .headers));
  Printf.printf "  poll_interval: %s, %s, %s\n"
    (Option.fold ~none:"-" ~some:string_of_float
       (R.poll_interval [ ("X-Poll-Interval", "60") ]))
    (Option.fold ~none:"-" ~some:string_of_float
       (R.poll_interval [ ("x-poll-interval", "soon") ]))
    (Option.fold ~none:"-" ~some:string_of_float (R.poll_interval []))

(* Codecs built at first use, as generated codecs are: a chain of lazy
   codecs, each built when the decoder reaches it, decoded for the first
   time by two domains at once. Without a retry, a domain that reaches a
   codec while the other builds it gets [Lazy.Undefined]. *)
type chain = { next : chain option }

let chain_codec () =
  let rec chain i =
    if i = 0 then
      Jsont.rec'
        (lazy
          (Jsont.map
             ~dec:(fun _ -> { next = None })
             ~enc:(fun _ -> None)
             (Jsont.null None)))
    else
      let next = chain (i - 1) in
      Jsont.rec'
        (lazy
          (Jsont.Object.map ~kind:"Chain" (fun next -> { next })
          |> Jsont.Object.mem "next" (Jsont.option next)
               ~enc:(fun r -> r.next)
               ~dec_absent:None
          |> Jsont.Object.finish))
  in
  chain 100

let chain_json =
  String.concat "" (List.init 100 (fun _ -> {|{"next": |}))
  ^ "null" ^ String.make 100 '}'

let decode_twice c =
  let d = Domain.spawn (fun () -> R.decode_json c chain_json) in
  let r = R.decode_json c chain_json in
  [ r; Domain.join d ]
[@@if ocaml_version >= (5, 0, 0)]

let decode_twice c = [ R.decode_json c chain_json; R.decode_json c chain_json ]
[@@if ocaml_version < (5, 0, 0)]

let first_use () =
  print_endline "== Codecs built at first use";
  let failures = ref 0 in
  for _ = 1 to 300 do
    List.iter
      (function Ok _ -> () | Error _ -> incr failures)
      (try decode_twice (chain_codec ())
       with Lazy.Undefined -> [ Error "Lazy.Undefined" ])
  done;
  Printf.printf "  two domains, 300 new codecs: %d failures\n" !failures;
  (* A codec whose build needs itself: no other build to wait for. *)
  let rec itself = lazy (Lazy.force itself) in
  match R.decode_json (Jsont.rec' itself) "1" with
  | _ -> print_endline "  a codec whose build needs itself: decoded?!"
  | exception Lazy.Undefined ->
      print_endline "  a codec whose build needs itself: Lazy.Undefined"

(* 1000 reservations from 4 domains at once. OCaml 4.14 has one domain:
   the same reservations, one after the other. *)
let reserve_from_domains t s =
  let ds =
    List.init 4 (fun _ ->
        Domain.spawn (fun () ->
            List.init 250 (fun _ -> R.Pacing.reserve t s ~mutation:true ~now:0.)))
  in
  List.concat_map Domain.join ds
[@@if ocaml_version >= (5, 0, 0)]

let reserve_from_domains t s =
  List.init 1000 (fun _ -> R.Pacing.reserve t s ~mutation:true ~now:0.)
[@@if ocaml_version < (5, 0, 0)]

(* Pacing: mutations reserve their start, an interval apart. *)
let pacing () =
  print_endline "== Pacing";
  let t = R.Pacing.make ~mutation_interval:1. () in
  let s = R.Pacing.schedule () in
  Printf.printf "  waits at 0, 0, 0.5, 5: %s\n"
    (String.concat ", "
       (List.map
          (fun now ->
            Printf.sprintf "%.1f" (R.Pacing.reserve t s ~mutation:true ~now))
          [ 0.; 0.; 0.5; 5. ]));
  Printf.printf "  not a mutation: %.1f\n"
    (R.Pacing.reserve t s ~mutation:false ~now:0.);
  (* Every request, two a second, and mutations a second apart. *)
  let t2 = R.Pacing.make ~interval:0.5 ~mutation_interval:1. () in
  let s2 = R.Pacing.schedule () in
  Printf.printf "  two a second, mutations a second apart: %s\n"
    (String.concat ", "
       (List.map
          (fun (mutation, now) ->
            Printf.sprintf "%s %.2f"
              (if mutation then "M" else "R")
              (R.Pacing.reserve t2 s2 ~mutation ~now))
          [ (false, 0.); (true, 0.); (true, 0.); (false, 0.); (false, 3.) ]));
  let t4 = R.Pacing.per_second 4. in
  let s4 = R.Pacing.schedule () in
  Printf.printf "  per_second 4: %s\n"
    (String.concat ", "
       (List.map
          (fun now ->
            Printf.sprintf "%.2f" (R.Pacing.reserve t4 s4 ~mutation:false ~now))
          [ 0.; 0.; 0.; 0.1 ]));
  (* From several domains at once: every start reserved once. *)
  let waits =
    List.sort compare (reserve_from_domains t (R.Pacing.schedule ()))
  in
  Printf.printf "  4 domains, 1000 reservations: distinct %b, last %.0f\n"
    (List.sort_uniq compare waits = waits)
    (List.nth waits 999);
  Printf.printf "  none: %.1f\n"
    (R.Pacing.reserve R.Pacing.none (R.Pacing.schedule ()) ~mutation:true
       ~now:0.);
  Printf.printf "  mutating: %s\n"
    (String.concat ", "
       (List.map
          (fun m -> Printf.sprintf "%s %b" m (R.Pacing.mutating m))
          [ "GET"; "HEAD"; "POST"; "PUT"; "PATCH"; "DELETE" ]));
  match R.Pacing.make ~max_concurrent:0 () with
  | _ -> print_endline "  max_concurrent 0 accepted?!"
  | exception Invalid_argument m -> Printf.printf "  %s\n" m

(* Pacing by operation: what [pace] is told of each attempt, for an
   operation's [mutation] (None: by method), redirects included. *)
let pacing_by_operation () =
  print_endline "== Pacing by operation";
  let case name ?mutation meth script =
    let seen = ref [] in
    let script = ref script in
    let once ~attempt:_ ~time_left:_ ~response ~received:_ ~redirect
        (_ : R.http_request) =
      match !script with
      | [] -> L.Done "done"
      | `Redirect (status, location) :: rest -> (
          script := rest;
          let headers = [ ("Location", location) ] in
          response ~status ~headers ~body:None;
          match redirect ~status ~headers with
          | Some next -> L.Redirect (status, next)
          | None -> L.Done "not followed")
    in
    let request =
      {
        R.meth;
        url = "https://api.example.com/graphql";
        headers = [];
        body = Some "{}";
        secret = false;
      }
    in
    ignore
      (L.run ?mutation ~log:None ~retry:R.Retry.default
         ~rules:R.Retry.default_rules ~idempotent:false
         ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
         ~follow:true ~credentials:[]
         ~now:(fun () -> 0.)
         ~sleep:ignore
         ~pace:(fun ~mutation f ->
           seen := mutation :: !seen;
           f ())
         request once);
    Printf.printf "  %s: %s\n" name
      (String.concat ", " (List.rev_map string_of_bool !seen))
  in
  case "POST" "POST" [];
  case "POST, mutation false" ~mutation:false "POST" [];
  case "GET, mutation true" ~mutation:true "GET" [];
  case "POST, mutation false, 307" ~mutation:false "POST"
    [ `Redirect (307, "https://api.example.com/v2/graphql") ];
  case "POST, mutation true, 303" ~mutation:true "POST"
    [ `Redirect (303, "https://api.example.com/result") ];
  case "POST, 307" "POST"
    [ `Redirect (307, "https://api.example.com/v2/graphql") ];
  let op = R.make ~meth:`POST ~path:"/graphql" ~response:R.Empty () in
  Printf.printf "  make: %s; make ~mutation:false: %s\n"
    (match op.mutation with None -> "None" | Some b -> string_of_bool b)
    (match
       (R.make ~meth:`POST ~mutation:false ~path:"/graphql" ~response:R.Empty ())
         .mutation
     with
    | None -> "None"
    | Some b -> string_of_bool b)

(* Decoding errors: plain text (no ANSI escapes), and the start of a large
   body only. *)
let op_get () = R.make ~meth:`GET ~path:"/v1/models" ~response:R.Empty ()

let errors () =
  print_endline "== Errors";
  let op = R.make ~meth:`GET ~path:"/x" ~response:(R.Json Jsont.int) () in
  (match R.of_http op ~status:200 {|"no"|} with
  | Error (R.Unexpected { reason; _ }) ->
      Printf.printf "reason has escapes: %b\n" (String.contains reason '\027')
  | _ -> print_endline "decoded?!");
  (match R.of_http op ~status:503 (String.make 200_000 'x') with
  | Error (R.Unexpected { body; _ }) ->
      Printf.printf "error body kept: %d of 200000 bytes\n" (String.length body)
  | _ -> print_endline "no error?!");
  (* Error bodies: error lists (Cloudflare's), the general forms
     (Anthropic's...), a string of errors (Shopify's), other. *)
  List.iter
    (fun (status, body) ->
      match R.of_http op ~status body with
      | Error e -> Format.printf "%d %-70s %a@." status body R.pp_error e
      | Ok _ -> print_endline "no error?!")
    [
      ( 400,
        {|{"success":false,"errors":[{"code":10013,"message":"namespace not found"}],"messages":[]}|}
      );
      ( 429,
        {|{"type":"error","error":{"type":"rate_limit_error","message":"Rate limited"},"request_id":"req_1"}|}
      );
      (400, {|{"error":"bad thing"}|});
      (404, {|{"message":"Not Found"}|});
      (400, {|{"success":false,"error":"Not allowed"}|});
      (422, {|{"detail":"Unprocessable"}|});
      (400, {|{"error":{"type":"invalid"},"message":"top-level message"}|});
      (502, {|<html>Bad Gateway</html>|});
      ( 402,
        {|{"error":{"type":"card_error","code":"card_declined","decline_code":"insufficient_funds","param":"source","message":"Your card was declined.","doc_url":"https://stripe.com/docs/error-codes/card-declined","charge":"ch_1"}}|}
      );
      ( 404,
        {|{"error":{"code":404,"message":"Not found","status":"NOT_FOUND","details":[]}}|}
      );
      ( 400,
        {|{"error":{"type":"invalid_request_error","code":null,"param":null,"message":"Missing"}}|}
      );
      (403, {|{"errors":"User does not have access"}|});
      (400, {|{"errors":{"query":"Required parameter missing or invalid"}}|});
      ( 422,
        {|{"errors":{"title":["can't be blank"],"handle":["is taken","is too long"]}}|}
      );
    ];
  (* Stripe's error object: code, param, and the other string members. *)
  (match
     R.of_http op ~status:402
       {|{"error":{"type":"card_error","code":"card_declined","decline_code":"insufficient_funds","param":"source","message":"Your card was declined.","doc_url":"https://stripe.com/docs/error-codes/card-declined","payment_intent":{"id":"pi_1"}}}|}
   with
  | Error (R.Status { code; param; details; _ }) ->
      Printf.printf "code %s, param %s, details: %s\n" (show code) (show param)
        (String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) details))
  | _ -> print_endline "not a Status?!");
  (* Discord's: a top-level code, an integer, next to the message; its
     nested errors are no message of their own. *)
  (match
     R.of_http op ~status:400
       {|{"code":50035,"message":"Invalid Form Body","errors":{"content":{"_errors":[{"code":"BASE_TYPE_MAX_LENGTH","message":"Must be 2000 or fewer in length."}]}}}|}
   with
  | Error (R.Status { code; message; _ }) ->
      Printf.printf "top-level code %s, message %s\n" (show code) message
  | _ -> print_endline "not a Status?!");
  (* Credentials as headers. *)
  let r =
    R.to_http ~base_url
      ~auth:
        (R.Headers
           [
             ("x-api-key", "k");
             ("anthropic-version", "2023-06-01");
             ("User-Agent", "mine");
           ])
      (op_get ())
  in
  Printf.printf "User-Agent headers: %s\n"
    (String.concat ", "
       (List.filter_map
          (fun (k, v) ->
            if String.lowercase_ascii k = "user-agent" then Some v else None)
          r.headers));
  print_endline
    (String.concat "; "
       (List.filter_map
          (fun (k, v) ->
            if k = "x-api-key" || k = "anthropic-version" then
              Some (k ^ ": " ^ v)
            else None)
          r.headers))

(* An API configured by environment variables. *)
module Github = R.Env_api (struct
  let name = "GITHUB"
  let base_url = Some "https://api.github.com"
  let credentials = [ ("GITHUB_TOKEN", fun t -> R.Token t) ]
  let headers = []
end)

(* Its base URL from OPENAPI_TEST_BASE_URL (see the dune file). *)
module Env_test = R.Env_api (struct
  let name = "openapi_test"
  let base_url = Some "https://api.example.com"
  let credentials = []
  let headers = []
end)

(* An SDK's User-Agent, retry rules and pacing, replacing Env_api's. *)
module Custom : R.API = struct
  include R.Env_api (struct
    let name = "CUSTOM"
    let base_url = Some "https://api.example.com"
    let credentials = [ ("CUSTOM_TOKEN", fun t -> R.Token t) ]
    let headers = []
  end)

  let user_agent = "custom-sdk/1.0 " ^ R.default_user_agent
  let retry_rules = { R.Retry.default_rules with retry_all_methods = true }
  let pacing = R.Pacing.make ~max_concurrent:4 ()
end

(* An API key in a header, and a version header sent by default. *)
module Anthropic = R.Env_api (struct
  let name = "ANTHROPIC"
  let base_url = Some "https://api.anthropic.com"

  let credentials =
    [ ("ANTHROPIC_API_KEY", fun k -> R.Headers [ ("x-api-key", k) ]) ]

  let headers = [ ("anthropic-version", "2023-06-01") ]
end)

let config () =
  print_endline "== Env_api";
  let c =
    Github.config_from_env
      ~getenv:
        (getenv
           [
             ("GITHUB_TOKEN", "tok");
             ("GITHUB_BASE_URL", "http://localhost:8787");
           ])
      ~timeout:5. ~user_agent:"app/1" ~log:ignore ()
  in
  Printf.printf "%s, %s, %.0fs, %s, log %b\n" (pp_auth c.auth) (show c.base_url)
    c.timeout (show c.user_agent) (c.log <> None);
  let c =
    Github.config_from_env ~getenv:(getenv [ ("GITHUB_TOKEN", "tok") ]) ()
  in
  (* None: the operations', else the API's. *)
  Printf.printf "default base URL: %s (the API's: %s)\n" (show c.base_url)
    (show Github.base_url);
  (match Github.config_from_env ~getenv:(getenv []) () with
  | _ -> print_endline "no credentials: accepted?"
  | exception Failure m -> Printf.printf "no credentials: %s\n" m);
  Printf.printf "Default_api base URL: %s\n" (show R.Default_api.base_url);
  (* OPENAPI_TEST_BASE_URL is set by the test's action (with blanks
     around it): the API's base URL, an explicit one winning. *)
  Printf.printf
    "replaced: User-Agent %s, all methods retried %b, at most %d at once\n"
    (ua Custom.user_agent) Custom.retry_rules.retry_all_methods
    (Option.value ~default:0 Custom.pacing.max_concurrent);
  let c =
    Custom.config_from_env ~getenv:(getenv [ ("CUSTOM_TOKEN", "c") ]) ()
  in
  Printf.printf "  their config_from_env: %s, %s\n" (pp_auth c.auth)
    (show c.base_url);
  let get = R.make ~meth:`GET ~path:"/x" ~response:R.Empty () in
  Printf.printf
    "NAME_BASE_URL: the API's %s, a request's %s (with its own: %s), with \
     ~base_url %s\n"
    (show Env_test.base_url)
    (show (R.request_base_url ~default:Env_test.base_url get))
    (show
       (R.request_base_url ~default:Env_test.base_url
          { get with base_url = Some "https://own.example.com" }))
    (show
       (R.request_base_url ~override:"https://explicit.example.com"
          ~default:Env_test.base_url get));
  let c =
    Env_test.config_from_env
      ~getenv:(getenv [ ("OPENAPI_TEST_BASE_URL", "http://localhost:9999") ])
      ()
  in
  Printf.printf "  config_from_env: %s\n" (show c.base_url);
  let c =
    Anthropic.config_from_env ~getenv:(getenv [ ("ANTHROPIC_API_KEY", "k") ]) ()
  in
  Printf.printf "API key: %s; default headers: %s\n" (pp_auth c.auth)
    (pp_auth (R.with_headers Anthropic.headers c.auth));
  Printf.printf "set by the credentials: %s\n"
    (pp_auth
       (R.with_headers Anthropic.headers
          (R.Headers [ ("Anthropic-Version", "2024-01-01") ])));
  Printf.printf "with a token: %s\n"
    (pp_auth (R.with_headers Anthropic.headers (R.Token "t")));
  (* Default headers yield to the body's Content-Type, the User-Agent, the
     credentials and a call's headers. *)
  let defaults =
    [
      ("content-type", "text/plain");
      ("User-Agent", "defaults/1");
      ("accept", "application/vnd.github+json");
      ("x-github-api-version", "2022-11-28");
      ("x-api-key", "default");
    ]
  in
  let post =
    R.make ~meth:`POST ~path:"/x"
      ~body:(R.Json_body (Jsont.int, 1))
      ~response:R.Empty ()
  in
  let headers ?(call = []) op =
    let r =
      R.to_http ~base_url ~user_agent:"app/1"
        ~auth:(R.with_headers defaults (R.Headers [ ("x-api-key", "k") ]))
        (R.add_headers call op)
    in
    print_endline
      ("  "
      ^ String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ ua v) r.headers)
      )
  in
  print_endline "default headers:";
  headers post;
  headers (op ());
  headers
    ~call:
      [
        ("Accept", "application/octet-stream");
        ("Content-Type", "application/x-ndjson");
      ]
    post;
  match Anthropic.config_from_env ~getenv:(getenv []) () with
  | _ -> print_endline "no credentials: accepted?"
  | exception Failure m -> Printf.printf "no credentials: %s\n" m

let log () =
  print_endline "== Log";
  let levels =
    [ None; Some "debug"; Some "info"; Some "trace"; Some "DEBUG"; Some "off" ]
  in
  List.iter
    (fun level ->
      let vars =
        match level with None -> [] | Some l -> [ ("OPENAPI_LOG", l) ]
      in
      Printf.printf "OPENAPI_LOG=%s: %b\n" (show level)
        (R.Log.from_env ~getenv:(getenv vars) () <> None))
    levels;
  Printf.printf "GITHUB_LOG=debug: %b\n"
    (R.Log.from_env ~var:"GITHUB_LOG"
       ~getenv:(getenv [ ("GITHUB_LOG", "debug") ])
       ()
    <> None);
  let error = R.Retry.timed_out 2. in
  let meth = "GET" and url = "https://api.example.com/v1/things" in
  List.iter
    (fun e -> Format.printf "%a@." R.Log.pp e)
    [
      R.Log.Request { meth; url; attempt = 1; body = Some "{}" };
      R.Log.Request { meth; url; attempt = 2; body = None };
      R.Log.Response
        {
          meth;
          url;
          attempt = 1;
          status = 200;
          duration = 0.1234;
          headers = [];
          cached = false;
          body = Some "{\"id\": 1}";
        };
      R.Log.Response
        {
          meth;
          url;
          attempt = 1;
          status = 304;
          duration = 0.1234;
          headers = [];
          cached = true;
          body = Some "";
        };
      R.Log.Retry { meth; url; attempt = 1; delay = 0.5; error };
      R.Log.Failure { meth; url; attempt = 3; error };
      R.Log.Redirect
        {
          meth;
          url;
          attempt = 1;
          status = 301;
          location = "https://api.example.com/v2/things";
        };
    ]

(* Bodies, printed by the trace level only. *)
let log_bodies () =
  print_endline "== Log bodies";
  let show b = Format.asprintf "%a" (R.Log.pp_body ?limit:None) b in
  List.iter
    (fun (name, b) -> Printf.printf "  %s: %s\n" name (show b))
    [
      ("json", "{\"name\": \"caf\xc3\xa9\",\n \"tab\": \"a\\tb\"}");
      ("crlf", "a\r\nb\tc\\d");
      ("empty", "");
      ("binary", "\x89PNG\r\n\x1a\n\x00\x00");
      ("escape", "red: \x1b[31m");
      ("latin-1", "caf\xe9");
    ];
  let long = String.make 4094 'a' ^ "\xc3\xa9\xc3\xa9" in
  Printf.printf "  cut between characters: %s\n"
    (let s = show long in
     String.sub s (String.length s - 40) 40);
  Printf.printf "  limit 5: %s\n"
    (Format.asprintf "%a" (R.Log.pp_body ~limit:5) "abcd\xc3\xa9fgh");
  Printf.printf "  limit 0: %s\n"
    (Format.asprintf "%a" (R.Log.pp_body ~limit:0) "abc");
  (* The loop's events carry the request's body and the response's,
     unless the operation's bodies hold secrets. *)
  let logged ~secret =
    let events = ref [] in
    let log e =
      events :=
        Format.asprintf "%a | %s" R.Log.pp e
          (match R.Log.body e with Some b -> show b | None -> "-")
        :: !events
    in
    let script =
      ref
        [
          (fun ~response ~received:_ ~redirect:_ ->
            response ~status:503 ~headers:[] ~body:(Some "busy");
            L.Failed (R.Transport "503", R.Retry.transport));
          (fun ~response:_ ~received ~redirect:_ ->
            let _, _, body = received ~status:200 ~headers:[] "{\"id\": 1}" in
            L.Done body);
        ]
    in
    let once ~attempt:_ ~time_left:_ ~response ~received ~redirect
        (_ : R.http_request) =
      match !script with
      | [] -> L.Done "out of script"
      | step :: rest ->
          script := rest;
          step ~response ~received ~redirect
    in
    let result =
      L.run ~log:(Some log)
        ~retry:(R.Retry.make ~initial_delay:0. ())
        ~rules:R.Retry.default_rules ~idempotent:true
        ~on_retry:(fun ~attempt:_ ~delay:_ _ -> ())
        ~follow:true ~credentials:[]
        ~now:(fun () -> 0.)
        ~sleep:ignore
        ~pace:(fun ~mutation:_ f -> f ())
        {
          R.meth = "PUT";
          url = "https://api.example.com/v1/things/1";
          headers = [ ("Authorization", "Bearer secret") ];
          body = Some "{\"name\": \"x\"}";
          secret;
        }
        once
    in
    Printf.printf "  result%s: %s\n" (if secret then ", secret" else "") result;
    List.iter (Printf.printf "    %s\n") (List.rev !events)
  in
  logged ~secret:false;
  logged ~secret:true

(* A secret operation's request says so, and so does the request that a
   redirect gives. *)
let secret_requests () =
  print_endline "== Secret requests";
  let op secret =
    R.make ~meth:`POST ~path:"/token"
      ~body:(R.Form_body [ ("client_secret", "s") ])
      ~secret ~response:R.Raw ()
  in
  List.iter
    (fun secret ->
      let r =
        R.to_http ~base_url:"https://auth.example.com" ~auth:(R.Headers [])
          (op secret)
      in
      let next =
        R.Redirect.next r ~status:307
          ~headers:[ ("Location", "https://auth.example.com/v2/token") ]
      in
      Printf.printf "  secret %b: request %b, after a 307 %s\n" secret r.secret
        (match next with
        | Some n -> string_of_bool n.secret
        | None -> "not followed"))
    [ false; true ]

(* Secrets out of logged URLs. *)
let redact () =
  print_endline "== Log redaction";
  List.iter
    (fun url ->
      Printf.printf "  %s\n    %s\n" url
        (R.Log.redact_url R.Log.default_redact url))
    [
      "https://storage.googleapis.com/upload/storage/v1/b/b/o?uploadType=resumable&upload_id=ADPycdt_secret";
      "https://www.googleapis.com/x?KEY=AIza_secret&alt=json&key";
      "https://s3.example.com/o?X-Amz-Credential=AKIA%2Fx&X-Amz-Signature=abc&x-id=GetObject";
      "https://api.example.com/v1/things?api%5Fkey=s&page=2";
      "https://api.example.com/v1/things";
      "https://user:pass@api.example.com/v1/things?key=k";
      "https://ghp_token@api.example.com";
      "https://h/users/a@b?email=a@b";
      "https://h?q=a@b";
    ];
  Printf.printf "  no names: %s, %s\n"
    (R.Log.redact_url [] "https://h/?key=k")
    (R.Log.redact_url [] "https://u:p@h/x");
  let seen = ref [] in
  let log =
    R.Log.redacting [ "upload_id" ]
      (Some (fun e -> seen := Format.asprintf "%a" R.Log.pp e :: !seen))
  in
  Option.iter
    (fun f ->
      f
        (R.Log.Redirect
           {
             meth = "PUT";
             url = "https://h/u?upload_id=1";
             attempt = 1;
             status = 308;
             location = "https://h/u?upload_id=2";
           });
      f
        (R.Log.Failure
           {
             meth = "PUT";
             url = "https://h/u?upload_id=1&x=y";
             attempt = 1;
             error = R.Transport "reset";
           }))
    log;
  Option.iter
    (fun f ->
      f
        (R.Log.Request
           {
             meth = "GET";
             url = "https://u:p@h/x?key=k";
             attempt = 1;
             body = Some "kept";
           }))
    (R.Log.redacting []
       (Some
          (fun e ->
            seen :=
              Format.asprintf "%a, body %s" R.Log.pp e
                (Option.value ~default:"none" (R.Log.body e))
              :: !seen)));
  List.iter (Printf.printf "  %s\n") (List.rev !seen)

(* decode_json: error messages on one line, with the path of the value. *)
let decode_json () =
  print_endline "== decode_json";
  let codec =
    Jsont.Object.map (fun notes -> notes)
    |> Jsont.Object.mem "notes"
         (Jsont.list
            (Jsont.Object.map Fun.id
            |> Jsont.Object.mem "title" Jsont.string ~enc:Fun.id
            |> Jsont.Object.finish))
         ~enc:Fun.id
    |> Jsont.Object.finish
  in
  List.iter
    (fun s ->
      Printf.printf "  %-48s %s\n" s
        (match R.decode_json codec s with
        | Ok l -> "ok: " ^ String.concat "," l
        | Error e -> "error: " ^ e))
    [
      {|{"notes":[{"title":"a"},{"title":"b"}]}|};
      {|{"notes":[{"title":"a"},{"title":1}]}|};
      {|{"notes":1}|};
      {|[}|};
      {|{}|};
    ]

(* Pages without envelope: integer cursors, backward paging, Link headers. *)
let pages () =
  print_endline "== Pages";
  let item = Jsont.int in
  let list_op ?(query = []) ?backward () =
    R.make ~meth:`GET ~path:"/items" ~query
      ~paging:
        {
          R.cursor_param = Some "after_id";
          page_param = None;
          offset_param = None;
          backward;
        }
      ~response:
        (R.Json
           (R.list_page_jsont ~items:"data" ~next:"last_id" ~more:"has_more"
              item))
      ()
  in
  let next name op body =
    match R.of_http op ~status:200 body with
    | Error e -> Format.printf "  %s: %a@." name R.pp_error e
    | Ok page -> (
        match R.next_page op page with
        | Some op' ->
            Printf.printf "  %s: next %s\n" name
              (String.concat "&"
                 (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
        | None -> Printf.printf "  %s: last page\n" name)
  in
  let body = {|{"data":[3,4],"has_more":true,"first_id":"3","last_id":"4"}|} in
  next "forward" (list_op ()) body;
  next "backward"
    (list_op
       ~query:[ ("before_id", "5") ]
       ~backward:("before_id", "first_id") ())
    body;
  next "not an object" (list_op ()) {|[1,2]|};
  let token_op =
    R.make ~meth:`GET ~path:"/files"
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "page";
          page_param = None;
          offset_param = None;
        }
      ~response:
        (R.Json (R.list_page_jsont ~items:"data" ~next:"next_page" item))
      ()
  in
  next "integer cursor" token_op {|{"data":[1],"next_page":2}|};
  (* Stripe's: has_more in the page, the cursor (id) in its last item. *)
  let stripe_op =
    R.make ~meth:`GET ~path:"/v1/customers"
      ~query:[ ("limit", "2") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "starting_after";
          page_param = None;
          offset_param = None;
        }
      ~response:
        (R.Json
           (R.list_page_jsont ~items:"data" ~next:"id" ~more:"has_more"
              ~in_last_item:true
              (Jsont.Object.map Fun.id
              |> Jsont.Object.mem "id" Jsont.string ~enc:Fun.id
              |> Jsont.Object.skip_unknown |> Jsont.Object.finish)))
      ()
  in
  next "last item, has_more false" stripe_op
    {|{"object":"list","data":[{"id":"cus_1"},{"id":"cus_2"}],"has_more":false}|};
  next "last item, has_more true" stripe_op
    {|{"object":"list","data":[{"id":"cus_1"},{"id":"cus_2"}],"has_more":true}|};
  (* Stripe's v2: the next page's URL, whose [page] is the cursor. *)
  let v2_op =
    R.make ~meth:`GET ~path:"/v2/core/accounts"
      ~query:[ ("limit", "2"); ("closed", "true") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "page";
          page_param = None;
          offset_param = None;
        }
      ~response:
        (R.Json
           (R.list_page_jsont ~items:"data" ~next:"next_page_url"
              ~url_param:"page" item))
      ()
  in
  next "next page URL" v2_op
    {|{"data":[1,2],"next_page_url":"/v2/core/accounts?page=page_a%2Bb&limit=2&closed=true","previous_page_url":null}|};
  next "next page URL null" v2_op
    {|{"data":[1,2],"next_page_url":null,"previous_page_url":"/v2/core/accounts?page=p"}|};
  next "next page URL without page" v2_op
    {|{"data":[1,2],"next_page_url":"/v2/core/accounts?limit=2"}|};
  (* Discord's: the page is the array of items, and the next one starts
     after the last item's user.id; the list ends with an empty page. *)
  let user_id =
    Jsont.Object.map Fun.id
    |> Jsont.Object.mem "id" Jsont.string ~enc:Fun.id
    |> Jsont.Object.finish
  in
  let member =
    Jsont.Object.map Fun.id
    |> Jsont.Object.mem "user" user_id ~enc:Fun.id
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
  in
  let members_op =
    R.make ~meth:`GET ~path:"/guilds/1/members"
      ~query:[ ("limit", "2") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "after";
          page_param = None;
          offset_param = None;
        }
      ~response:
        (R.Json
           (R.list_page_jsont ~items:"" ~in_last_item:true ~next_in:[ "user" ]
              ~next:"id" member))
      ()
  in
  next "array, nested cursor" members_op
    {|[{"user":{"id":"10"},"nick":null},{"user":{"id":"12"},"nick":"b"}]|};
  next "empty array" members_op {|[]|};
  next "array page, an object" members_op {|{"members":[]}|};
  let link_op =
    R.make ~meth:`GET ~path:"/repos/o/r/issues"
      ~query:[ ("per_page", "2") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "page";
          page_param = None;
          offset_param = None;
        }
      ~response:(R.Link_page (item, None))
      ()
  in
  let link next_page =
    match
      R.of_http link_op ~status:200
        ~headers:
          [
            ( "Link",
              Printf.sprintf
                {|<https://api.github.com/repos/o/r/issues?per_page=2&page=%s>; rel="next", <https://api.github.com/repos/o/r/issues?per_page=2&page=9>; rel="last"|}
                next_page );
          ]
        "[1,2]"
    with
    | Error e -> Format.printf "  link: %a@." R.pp_error e
    | Ok page -> (
        match R.next_page link_op page with
        | Some op' ->
            Printf.printf "  link: %d items, next %s\n" (List.length page.items)
              (String.concat "&"
                 (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
        | None -> print_endline "  link: last page")
  in
  link "3";
  (* Several Link headers, a relation in capitals, a fragment. *)
  (match
     R.of_http link_op ~status:200
       ~headers:
         [
           ( "Link",
             {|<https://api.github.com/repos/o/r/issues?per_page=2&page=1>; rel="prev"|}
           );
           ( "link",
             {|<https://api.github.com/repos/o/r/issues?per_page=2&page=3#frag>; REL="NEXT"|}
           );
         ]
       "[1,2]"
   with
  | Ok page -> (
      match R.next_page link_op page with
      | Some op' ->
          Printf.printf "  two Link headers: next %s\n"
            (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
      | None -> print_endline "  two Link headers: last page?!")
  | Error e -> Format.printf "  two Link headers: %a@." R.pp_error e);
  (match
     R.of_http link_op ~status:200
       ~headers:[ ("link", {|<https://x/?page=1>; rel="prev"|}) ]
       "[5]"
   with
  | Ok page ->
      Printf.printf "  link, no next: %s\n"
        (match R.next_page link_op page with
        | Some _ -> "more?!"
        | None -> "last page")
  | Error e -> Format.printf "  %a@." R.pp_error e);
  (* The list inside an object, with its total count. *)
  let wrapped_op =
    R.make ~meth:`GET ~path:"/repos/o/r/actions/runs"
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "page";
          page_param = None;
          offset_param = None;
        }
      ~response:(R.Link_page (item, Some "workflow_runs"))
      ()
  in
  let wrapped body =
    match
      R.of_http wrapped_op ~status:200
        ~headers:[ ("Link", {|<https://x/?page=2>; rel="next"|}) ]
        body
    with
    | Error e -> Format.printf "  wrapped: %a@." R.pp_error e
    | Ok page ->
        Printf.printf "  wrapped: %s, total %s, next %s\n"
          (String.concat "," (List.map string_of_int page.items))
          (match page.info with
          | Some { total_count = Some n; _ } -> string_of_int n
          | _ -> "-")
          (match R.next_page wrapped_op page with
          | Some op' -> List.assoc "page" op'.query
          | None -> "-")
  in
  wrapped {|{"total_count":7,"workflow_runs":[1,2]}|};
  wrapped {|{"workflow_runs":[3]}|};
  wrapped {|{"total_count":7}|};
  wrapped {|{"total_count":7,"workflow_runs":["x"]}|};
  wrapped {|{"total_count":null,"workflow_runs":null}|};
  (* The next page is the next URL's query: whatever its parameter (page
     here, the op takes after), with commas in it. *)
  let after_op =
    R.make ~meth:`GET ~path:"/repos/o/r/code-scanning/alerts"
      ~query:[ ("per_page", "1") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "after";
          page_param = None;
          offset_param = None;
        }
      ~response:(R.Link_page (item, None))
      ()
  in
  (match
     R.of_http after_op ~status:200
       ~headers:
         [
           ( "Link",
             {|<https://x/repos/o/r/issues?labels=a,b&per_page=1&page=2>; rel="next", <https://x/?page=5>; rel="last"|}
           );
         ]
       "[1]"
   with
  | Ok page -> (
      match R.next_page after_op page with
      | Some op' ->
          Printf.printf "  next URL's query: %s\n"
            (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query))
      | None -> print_endline "  next URL's query: none?!")
  | Error e -> Format.printf "  %a@." R.pp_error e);
  (* Page numbers: the next one, until the server ignores it (page 1
     again, for page 2). *)
  let numbered_op query =
    R.make ~meth:`GET ~path:"/items" ~query
      ~paging:
        {
          R.cursor_param = None;
          page_param = Some "page";
          offset_param = None;
          backward = None;
        }
      ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"next" item))
      ()
  in
  let page_1 =
    {
      R.items = [ 1 ];
      info =
        Some
          {
            page = Some 1;
            per_page = None;
            count = None;
            total_count = None;
            total_pages = Some 5;
            cursor = None;
            raw = Jsont.Json.null ();
          };
    }
  in
  List.iter
    (fun query ->
      Printf.printf "  page 1 of 5, for [%s]: %s\n"
        (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) query))
        (match R.next_page (numbered_op query) page_1 with
        | Some op' ->
            "next "
            ^ String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op'.query)
        | None -> "last page"))
    [ []; [ ("page", "2") ] ];
  (* A loop over pages (follow_page), given the next cursor of each page in
     turn: it stops at the last page, or with Page_cycle when it comes back
     to a request already sent. *)
  let cursor_op =
    R.make ~meth:`GET ~path:"/things"
      ~query:[ ("limit", "1") ]
      ~paging:
        {
          R.default_paging with
          cursor_param = Some "cursor";
          page_param = None;
          offset_param = None;
        }
      ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"next" item))
      ()
  in
  let walk name nexts =
    let rec loop sent op nexts acc =
      let next, rest = match nexts with n :: r -> (n, r) | [] -> (None, []) in
      let body =
        match next with
        | Some c -> Printf.sprintf {|{"data":[1],"next":%S}|} c
        | None -> {|{"data":[1],"next":null}|}
      in
      let acc =
        Option.value (List.assoc_opt "cursor" op.R.query) ~default:"-" :: acc
      in
      match R.of_http op ~status:200 body with
      | Error e -> Format.asprintf "%a" R.pp_error e
      | Ok p -> (
          match R.follow_page sent op p with
          | None -> "last page"
          | Some (op, sent) -> loop sent op rest acc
          | exception R.Error (R.Page_cycle { cursor; _ } as e) ->
              Format.asprintf "%s; %a (cursor: %s)"
                (String.concat ", " (List.rev acc))
                R.pp_error e
                (match cursor with Some (k, v) -> k ^ "=" ^ v | None -> "-")
          | exception R.Error e ->
              Format.asprintf "%s; %a"
                (String.concat ", " (List.rev acc))
                R.pp_error e)
    in
    let r = loop (R.first_page cursor_op) cursor_op nexts [] in
    Printf.printf "  follow_page, %s: %s\n" name
      (if r = "last page" then "last page" else r)
  in
  walk "A, B, end" [ Some "A"; Some "B"; None ];
  walk "A, A" [ Some "A"; Some "A" ];
  walk "A, B, A" [ Some "A"; Some "B"; Some "A" ];
  (* page_sent, for a loop of one's own: the query in any order. *)
  let sent =
    R.first_page
      (R.make ~meth:`GET ~path:"/x"
         ~query:[ ("a", "1"); ("b", "2") ]
         ~response:R.Text ())
  in
  (match
     R.page_sent sent
       (R.make ~meth:`GET ~path:"/x"
          ~query:[ ("b", "2"); ("a", "1") ]
          ~response:R.Text ())
   with
  | _ -> print_endline "  page_sent, the same query reordered: accepted?!"
  | exception R.Error e ->
      Format.printf "  page_sent, the same query reordered: %a@." R.pp_error e);
  ignore
    (R.page_sent sent
       (R.make ~meth:`GET ~path:"/x" ~query:[ ("a", "2") ] ~response:R.Text ()));
  print_endline "  page_sent, another query: accepted";
  (* Empty 2xx bodies: null for an optional response, an empty page. *)
  let opt_op =
    R.make ~meth:`PUT ~path:"/x" ~response:(R.Json (Jsont.option Jsont.int)) ()
  in
  (match R.of_http opt_op ~status:204 "" with
  | Ok None -> print_endline "  204, empty: None"
  | Ok (Some _) -> print_endline "  204, empty: Some?!"
  | Error e -> Format.printf "  204, empty: %a@." R.pp_error e);
  (match R.of_http link_op ~status:204 "" with
  | Ok p -> Printf.printf "  204, empty list: %d items\n" (List.length p.items)
  | Error e -> Format.printf "  204, empty list: %a@." R.pp_error e);
  (* A redirect, for an op that only answers with one. *)
  let raw_op = R.make ~meth:`GET ~path:"/zipball" ~response:R.Raw () in
  match
    R.of_http raw_op ~status:302
      ~headers:[ ("Location", "https://codeload.example/z") ]
      ""
  with
  | Ok r ->
      Printf.printf "  302: %d %s\n" r.status
        (Option.value ~default:"-" (List.assoc_opt "location" r.headers))
  | Error e -> Format.printf "  302: %a@." R.pp_error e

(* Server-sent events: an empty chunk after a lone CR, a byte order mark. *)
let sse () =
  print_endline "== Sse";
  let events chunks =
    let p = R.Sse.parser () in
    let fed = List.concat_map (R.Sse.feed p) chunks in
    let all = fed @ R.Sse.finish p in
    String.concat " | "
      (List.map (fun (e : R.Sse.event) -> Printf.sprintf "%S" e.data) all)
  in
  Printf.printf "  CR, empty chunk, LF: %s\n"
    (events [ "data: a\r"; ""; "\ndata: b\r\n\r\n" ]);
  Printf.printf "  BOM: %s\n" (events [ "\xEF\xBB\xBFdata: a\n\n" ]);
  Printf.printf "  BOM in pieces: %s\n"
    (events [ "\xEF"; "\xBB\xBFda"; "ta: b\n\n" ]);
  (* One byte at a time gives what the whole stream gives. *)
  let bytes s = List.init (String.length s) (fun i -> String.make 1 s.[i]) in
  List.iter
    (fun (name, s) ->
      Printf.printf "  %s, whole: %s; byte by byte: %s\n" name (events [ s ])
        (events (bytes s)))
    [
      ("BOM", "\xEF\xBB\xBFdata: hi\n\ndata: two\r\n\r\n");
      ("no BOM", "data: hi\r\rdata: two\n\n");
      ("BOM's first byte only", "\xEFdata: x\n\n");
      ("BOM's first two bytes only", "\xEF\xBBdata: x\n\n");
      ("empty data", "data\n\n");
    ]

(* Scalars carried as strings: 64-bit integers, bytes. *)
let formats () =
  print_endline "== Formats";
  let dec t s =
    match R.decode_json t s with Ok v -> Ok v | Error e -> Error e
  in
  let enc t v = Result.get_ok (Jsont_bytesrw.encode_string t v) in
  let show_i t s =
    match dec t s with
    | Ok v -> Printf.printf "  %s -> %Ld -> %s\n" s v (enc t v)
    | Error e -> Printf.printf "  %s -> error: %s\n" s e
  in
  print_endline "int64_string:";
  List.iter (show_i R.int64_string)
    [
      {|"9007199254740993"|};
      "42";
      {|"-9223372036854775808"|};
      {|"1e3"|};
      {|"x"|};
    ];
  print_endline "uint64_string:";
  List.iter (show_i R.uint64_string)
    [
      {|"18446744073709551615"|};
      {|"9223372036854775808"|};
      "7";
      {|"-1"|};
      {|"18446744073709551616"|};
    ];
  Printf.printf "  uint64_to_string (-1L): %s\n" (R.uint64_to_string (-1L));
  (* Numbers with a fraction are not integers (they were truncated). *)
  print_endline "fractions:";
  List.iter (show_i R.int64) [ "1.5"; "-2.5"; "3.0"; "1e3" ];
  List.iter (show_i R.int64_string) [ "1.5" ];
  List.iter (show_i R.uint64_string) [ "2.25" ];
  List.iter
    (fun s ->
      match dec R.Uint32.jsont s with
      | Ok v -> Printf.printf "  uint32 %s -> %Ld\n" s (R.Uint32.to_int64 v)
      | Error e -> Printf.printf "  uint32 %s -> error: %s\n" s e)
    [ "7"; "7.5"; "4294967296" ];
  (match dec R.unix_time "1.5" with
  | Ok t ->
      Printf.printf "  unix_time 1.5 -> %s (kept)\n"
        (Format.asprintf "%a" (Ptime.pp_rfc3339 ~frac_s:1 ()) t)
  | Error e -> Printf.printf "  unix_time 1.5 -> error: %s\n" e);
  Printf.printf "  Uint32.of_int_exn 3: %Ld; -1: %s\n"
    (R.Uint32.to_int64 (R.Uint32.of_int_exn 3))
    (match R.Uint32.of_int_exn (-1) with
    | _ -> "accepted?!"
    | exception Invalid_argument m -> m);
  (* Reserved paths: pchar and '/' kept, the rest ('%' too) encoded. *)
  List.iter
    (fun s -> Printf.printf "  path_reserved %S -> %s\n" s (R.path_reserved s))
    [
      "projects/p/topics/r+s~t%41";
      "a b?c#d[e]f";
      "users/sa@p.iam.gserviceaccount.com:x";
      "!$&'()*,;=";
      "\xC3\xA9";
    ];
  (* Dot segments are refused: no backend would send them as they are. *)
  let try_path name f s =
    Printf.printf "  %s %S -> %s\n" name s
      (match f s with
      | v -> v
      | exception Invalid_argument m -> "Invalid_argument: " ^ m)
  in
  List.iter
    (try_path "path_segment" R.path_segment)
    [ "."; ".."; "..."; ".a"; "a/.."; "%2E%2E" ];
  List.iter
    (try_path "path_reserved" R.path_reserved)
    [
      "../../tenant-b/secrets/s";
      "projects/p/./x";
      "projects/p/..";
      "projects/..p/x";
      "./";
      "a..b/c";
      "%2E%2E/x";
    ];
  (* Strict paths: only the unreserved characters and '/' kept (Firestore's
     document ids). *)
  List.iter
    (fun s -> Printf.printf "  path_strict %S -> %s\n" s (R.path_strict s))
    [
      "projects/p/databases/(default)/documents/c/a+b:c";
      "a b%41?#[]@!$&'*,;=";
      "\xC3\xA9/~_-.";
    ];
  List.iter (try_path "path_strict" R.path_strict) [ "c/../d"; "./x"; "c/..d" ];
  print_endline "base64:";
  let bytes = String.init 256 Char.chr in
  List.iter
    (fun s ->
      match dec R.base64 s with
      | Ok v -> Printf.printf "  %s -> %S -> %s\n" s v (enc R.base64 v)
      | Error e -> Printf.printf "  %s -> error: %s\n" s e)
    [
      {|"aGVsbG8="|};
      {|"aGVsbG8"|};
      {|"-_8="|};
      {|"+/8="|};
      {|"-_8"|};
      {|"+/8"|};
      {|"YQ"|};
      {|"YQ=="|};
      {|"YR=="|};
      {|"YWJj\r\nZA=="|};
      {|""|};
      {|"a b"|};
      {|"Y"|};
      {|"YQ="|};
      {|"YQ==YQ=="|};
      {|"YQ==="|};
      {|"YWJj="|};
      {|"YWJjZ"|};
    ];
  Printf.printf "  256 bytes: %b; lengths 0-4: %s\n"
    (dec R.base64 (enc R.base64 bytes) = Ok bytes)
    (String.concat " "
       (List.map
          (fun n -> R.base64_encode (String.sub "abcd" 0 n))
          [ 0; 1; 2; 3; 4 ]))

(* A GET that answers 204 for yes and 404 for no. *)
let exists () =
  print_endline "exists:";
  let op = R.make ~meth:`GET ~path:"/user/starred/o/r" ~response:R.Exists () in
  List.iter
    (fun (status, body) ->
      match R.of_http op ~status body with
      | Ok b -> Printf.printf "  %d: %b\n" status b
      | Error e -> Format.printf "  %d: %a@." status R.pp_error e)
    [
      (204, "");
      (200, "{}");
      (404, {|{"message":"Not Found"}|});
      (401, {|{"message":"Requires authentication"}|});
    ]

let () =
  formats ();
  pages ();
  sse ();
  decode_json ();
  user_agent ();
  auth_headers ();
  retry_after ();
  retryable ();
  rate_limits ();
  idempotency ();
  redirects ();
  loop ();
  budget ();
  cleartext ();
  poll_loop ();
  credentials ();
  cache ();
  first_use ();
  pacing ();
  pacing_by_operation ();
  errors ();
  config ();
  log ();
  log_bodies ();
  secret_requests ();
  redact ();
  exists ()

(* Poll's arithmetic: delays within 75% and 100% of the exponential one,
   capped; no delay; the deadline; each request's timeout. *)
let () =
  print_endline "poll:";
  let b = R.Poll.default_backoff in
  List.iter
    (fun attempt ->
      let full = Float.min 20. (1.5 ** float_of_int (attempt - 1)) in
      let ok =
        List.for_all
          (fun _ ->
            let d = R.Poll.delay b ~attempt in
            d >= 0.75 *. full && d <= full)
          (List.init 100 Fun.id)
      in
      Printf.printf
        "  delay after request %d: within 75%%-100%% of %.2f s: %b\n" attempt
        full ok)
    [ 1; 2; 5; 20 ];
  Printf.printf "  no_delay: %.1f\n" (R.Poll.delay R.Poll.no_delay ~attempt:3);
  let next ?deadline now =
    match
      R.Poll.next ?deadline R.Poll.no_delay ~started:100. ~now ~attempt:1
    with
    | `Sleep d -> Printf.sprintf "sleep %.1f" d
    | `Timeout w -> Printf.sprintf "timeout after %.1f s" w
  in
  let slow = { R.Poll.initial = 10.; multiplier = 1.; max_delay = 10. } in
  Printf.printf "  no deadline: %s; deadline 30 s, at 10 s: %s; at 30 s: %s\n"
    (next 110.) (next ~deadline:30. 110.) (next ~deadline:30. 130.);
  (match R.Poll.next ~deadline:30. slow ~started:100. ~now:125. ~attempt:1 with
  | `Sleep d ->
      Printf.printf "  a 10 s delay, 5 s before the deadline: sleep %.1f\n" d
  | `Timeout _ ->
      print_endline "  a 10 s delay, 5 s before the deadline: timeout?!");
  Printf.printf
    "  timeout of a request (60 s): no deadline %.0f; 30 s left %.0f; 0.2 s \
     left %.0f\n"
    (R.Poll.timeout ~started:100. ~now:100. 60.)
    (R.Poll.timeout ~deadline:40. ~started:100. ~now:110. 60.)
    (R.Poll.timeout ~deadline:40. ~started:100. ~now:139.8 60.);
  Printf.printf "  0.2 s left, min_timeout 0.1: %.1f\n"
    (R.Poll.timeout ~deadline:40. ~min_timeout:0.1 ~started:100. ~now:139.8 60.);
  let failed now e =
    Format.asprintf "%a" R.pp_error
      (R.Poll.failed ~deadline:40. ~started:100. ~now ~path:"/jobs/1" e)
  in
  Printf.printf "  no response, before the deadline: %s\n"
    (failed 120. (R.Transport "timed out"));
  Printf.printf "  no response, at the deadline: %s\n"
    (failed 140.2 (R.Transport "timed out"));
  Printf.printf "  a 404, after the deadline: %s\n"
    (failed 140.2
       (R.Unexpected { status = 404; reason = "Not Found"; body = "" }));
  Printf.printf "  no deadline: %s\n"
    (Format.asprintf "%a" R.pp_error
       (R.Poll.failed ~started:100. ~now:1000. ~path:"/jobs/1"
          (R.Transport "timed out")))

(* Stream: the same items and result whatever the chunks, cut at every
   byte; the stop marker, and nothing read after it; JSON Lines with CRLF,
   blank lines and a last line without a newline; fold and map. *)
let () =
  print_endline "Stream:";
  let n =
    Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
  in
  let run make body ~cut =
    let (d : _ R.Stream.t) = make () in
    let items = ref [] in
    let rec go i =
      if i < String.length body then (
        let len = min cut (String.length body - i) in
        items := !items @ d.feed (String.sub body i len);
        go (i + len))
    in
    go 0;
    items := !items @ d.finish ();
    (!items, d.result ())
  in
  let same name make body show =
    let whole = run make body ~cut:max_int in
    let all_cuts =
      List.for_all
        (fun cut -> run make body ~cut = whole)
        (List.init 8 (fun i -> i + 1))
    in
    let items, result = whole in
    Printf.printf "  %s: items %s, %s; the same in chunks of 1 to 8 bytes: %b\n"
      name
      (String.concat " " (List.map string_of_int items))
      (show result) all_cuts
  in
  let sse =
    "data: {\"n\":1}\r\n\
     \r\n\
     event: two\n\
     data: {\"n\":2}\n\n\
     : a comment\n\n\
     data: [DONE]\n\n\
     data: {\"n\":100}\n\n"
  in
  same "events up to [DONE]"
    (fun () -> R.Stream.sse_json ~stop:"[DONE]" n)
    sse
    (Printf.sprintf "stopped %b");
  same "events without a stop marker"
    (fun () -> R.Stream.sse_json n)
    "data: {\"n\":1}\n\ndata: {\"n\":2}"
    (Printf.sprintf "stopped %b");
  same "events kept by a function"
    (fun () ->
      R.Stream.sse ~stop:"[DONE]" (fun e ->
          if e.event = Some "two" then None else Some (String.length e.data)))
    sse
    (Printf.sprintf "stopped %b");
  same "JSON Lines"
    (fun () -> R.Stream.json_lines n)
    "{\"n\":1}\r\n\n{\"n\":2}\n  \n{\"n\":3}"
    (fun () -> "()");
  same "fold, then map"
    (fun () ->
      R.Stream.map
        (fun (s, ()) -> s * 10)
        (R.Stream.fold ( + ) 0 (R.Stream.json_lines n)))
    "{\"n\":1}\n{\"n\":2}\n" string_of_int;
  let fails name make body =
    match run make body ~cut:3 with
    | _ -> Printf.printf "  %s: no error?!\n" name
    | exception R.Error (R.Unexpected { status; body; _ }) ->
        Printf.printf "  %s: Unexpected, status %d, body %s\n" name status body
  in
  fails "an event that does not decode"
    (fun () -> R.Stream.sse_json ~stop:"[DONE]" n)
    "event: x\ndata: {\"n\":\"one\"}\n\n";
  fails "a line that does not decode"
    (fun () -> R.Stream.json_lines n)
    "{\"n\":1}\nnot JSON\n";
  same "a lone data: line, skipped"
    (fun () -> R.Stream.sse_json n)
    "data:\n\ndata: {\"n\":5}\n\n"
    (Printf.sprintf "stopped %b");
  let long = String.make 40 'x' in
  fails "an event longer than max_size (32)"
    (fun () -> R.Stream.sse_json ~max_size:32 n)
    ("data: " ^ long);
  fails "a line longer than max_size (32)"
    (fun () -> R.Stream.json_lines ~max_size:32 n)
    ("{\"n\":1}\n" ^ long);
  same "events under max_size (32)"
    (fun () -> R.Stream.sse_json ~max_size:32 n)
    "data: {\"n\":1}\n\ndata: {\"n\":2}\n\ndata: {\"n\":3}\n\n"
    (Printf.sprintf "stopped %b")

(* Stream: errors as the runners see them, fed whole chunks with [feed ""]
   after each: the items before an error first, then the error; the size
   cap whatever the chunks hold; a body that ends in the middle of an
   event. *)
let () =
  let n =
    Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
  in
  let runner name make chunks =
    let (d : _ R.Stream.t) = make () in
    let items = ref [] in
    let give l = items := !items @ l in
    let show () = String.concat " " (List.map string_of_int !items) in
    match
      List.iter
        (fun c ->
          give (d.feed c);
          give (d.feed ""))
        chunks;
      give (d.finish ());
      d.result ()
    with
    | (_ : bool) -> Printf.printf "  %s: items %s, ended\n" name (show ())
    | exception R.Error (R.Unexpected { reason; _ }) ->
        let reason =
          match String.index_opt reason ':' with
          | Some i -> String.sub reason 0 i
          | None -> reason
        in
        Printf.printf "  %s: items %s, then Unexpected (%s)\n" name (show ())
          reason
  in
  let lines () =
    R.Stream.map (fun () -> false) (R.Stream.json_lines ~max_size:32 n)
  in
  let long = String.make 40 'x' in
  runner "an event that does not decode, after two in its chunk"
    (fun () -> R.Stream.sse_json n)
    [
      "data: {\"n\":1}\n\n\
       data: {\"n\":2}\n\n\
       data: {\"n\":\"three\"}\n\n\
       data: {\"n\":4}\n\n";
    ];
  runner "a line that does not decode, after one in its chunk" lines
    [ "{\"n\":1}\nnot JSON\n{\"n\":3}\n" ];
  runner
    "a whole event longer than max_size (32), in the chunk that ends the one \
     before"
    (fun () -> R.Stream.sse_json ~max_size:32 n)
    [ "data: {\"n\":1}\n\ndata: " ^ long ^ "\n" ];
  runner "an event longer than max_size (32), ended in its chunk"
    (fun () -> R.Stream.sse_json ~max_size:32 n)
    [ "data: {\"n\":1}\n\ndata: " ^ long ^ "\n\ndata: {\"n\":3}\n\n" ];
  runner "a line longer than max_size (32), ended in its chunk" lines
    [ "{\"n\":1}\n" ^ long ^ "\n{\"n\":3}\n" ];
  runner "a body that ends in an event, given"
    (fun () -> R.Stream.sse_json n)
    [ "data: {\"n\":1}\n\ndata: {\"n\":2}" ];
  runner "a body that ends in an event, with ~partial:`Fail"
    (fun () -> R.Stream.sse_json ~partial:`Fail n)
    [ "data: {\"n\":1}\n\ndata: {\"n\":2}" ];
  runner "[DONE] without its blank line, with ~partial:`Fail"
    (fun () -> R.Stream.sse_json ~stop:"[DONE]" ~partial:`Fail n)
    [ "data: {\"n\":1}\n\ndata: [DONE]" ];
  runner "blank data, skipped"
    (fun () -> R.Stream.sse_json n)
    [ "data:   \n\ndata: {\"n\":1}\n\n" ];
  runner "a body that ends in an event that does not decode"
    (fun () -> R.Stream.sse_json n)
    [ "data: {\"n\":1}\n\ndata: {\"n\":\"two\"}" ];
  (* [unterminated] takes the last event when the body ends in it, here
     adding 1000. *)
  let tagged () =
    let num (e : Openapi_runtime.Sse.event) =
      int_of_string (String.trim e.data)
    in
    R.Stream.sse
      ~unterminated:(fun e -> Some (1000 + num e))
      (fun e -> Some (num e))
  in
  runner "an unterminated last event, given to ~unterminated" tagged
    [ "data: 1\n\ndata: 2\n\ndata: 3" ];
  runner "every event ended, none given to ~unterminated" tagged
    [ "data: 1\n\ndata: 2\n\n" ];
  (* [too_long] makes the error of an event or a line too long. *)
  let module E = struct
    exception Too_long of int
  end in
  let own name make chunks =
    match runner name make chunks with
    | () -> ()
    | exception E.Too_long n ->
        Printf.printf "  %s: Too_long %d, the program's own exception\n" name n
  in
  own "an event too long, with ~too_long"
    (fun () ->
      R.Stream.sse_json ~max_size:32 ~too_long:(fun n -> E.Too_long n) n)
    [ "data: {\"n\":1}\n\ndata: " ^ long ^ "\n\n" ];
  own "a line too long, with ~too_long"
    (fun () ->
      R.Stream.map
        (fun () -> false)
        (R.Stream.json_lines ~max_size:32 ~too_long:(fun n -> E.Too_long n) n))
    [ "{\"n\":1}\n" ^ long ^ "\n" ]

(* Retry_loop and Stream_reader.with_retries on a runner in direct style
   whose attempts are scripted, as gcloud's tests run them: a fake clock
   that [sleep] moves, and exceptions of the program's own. *)
module Direct = struct
  type 'a t = 'a

  let return x = x
  let bind x f = f x
  let map f x = f x
  let fail e = raise e
  let catch f h = match f () with v -> v | exception e -> h e
  let protect f ~finally = Fun.protect ~finally f
end

module Retries = R.Retry_loop (Direct)
module Reader = R.Stream_reader (Direct)

exception Transient of string
exception Performed of string
exception Busy of float

let () =
  Printexc.register_printer (function
    | Transient s -> Some (Printf.sprintf "Transient %S" s)
    | Performed s -> Some (Printf.sprintf "Performed %S" s)
    | Busy d -> Some (Printf.sprintf "Busy %g" d)
    | _ -> None)

let () =
  print_endline "Retry_loop:";
  let clock = ref 0. and slept = ref [] in
  let sleep d =
    slept := d :: !slept;
    clock := !clock +. d
  in
  let now () = !clock in
  let classify = function
    | Transient _ -> R.Retry.Retry { delay = None; safe = true }
    | Performed _ -> R.Retry.Retry { delay = None; safe = false }
    | Busy d -> R.Retry.Retry { delay = Some d; safe = true }
    | _ -> R.Retry.Fail
  in
  let case name ?idempotent ?(retry = R.Retry.default) failures =
    clock := 0.;
    slept := [];
    let attempts = ref 0 and lefts = ref [] in
    let raised = ref None in
    let outcome =
      match
        Retries.run ?idempotent ~classify ~retry ~sleep ~now
          (fun ~attempt ~time_left ->
            incr attempts;
            assert (attempt = !attempts);
            lefts := time_left :: !lefts;
            match List.nth_opt failures (attempt - 1) with
            | Some e ->
                raised := Some e;
                raise e
            | None -> "ok")
      with
      | v -> v
      | exception e -> (
          match !raised with
          | Some r when r == e ->
              "failed with the same exception, " ^ Printexc.to_string e
          | _ -> "failed with another exception?!")
    in
    let left = function Some l -> Printf.sprintf "%g" l | None -> "-" in
    Printf.printf "  %s: %s; attempts %d, waits %d; time left %s\n" name outcome
      !attempts (List.length !slept)
      (String.concat " " (List.rev_map left !lefts))
  in
  case "a transient failure, then success" [ Transient "a" ];
  case "always transient: max_retries 2"
    [ Transient "a"; Transient "b"; Transient "c"; Transient "d" ];
  case "a failure that may have been performed, not idempotent"
    [ Performed "a" ];
  case "a failure that may have been performed, idempotent" ~idempotent:true
    [ Performed "a" ];
  case "not to retry" [ Failure "no" ];
  case "the server's delay, 5 s" [ Busy 5. ];
  case "the server's delay, 120 s, over max_retry_after" [ Busy 120. ];
  case "max_elapsed 10 s, delays of 4 s"
    ~retry:(R.Retry.make ~max_retries:5 ~max_elapsed:10. ())
    [ Busy 4.; Busy 4.; Busy 4.; Busy 4. ];
  (* [progress]: a failure that made progress restarts the count and the
     budget. *)
  let progressed = function Performed _ -> true | _ -> false in
  let seen = ref [] in
  let run_progress name ?(retry = R.Retry.default) failures =
    clock := 0.;
    slept := [];
    seen := [];
    let outcome =
      match
        Retries.run ~idempotent:true ~progress:progressed ~classify ~retry
          ~sleep ~now
          ~on_retry:(fun ~attempt ~delay:_ _ -> seen := attempt :: !seen)
          (fun ~attempt:_ ~time_left ->
            let n = List.length !slept in
            match List.nth_opt failures n with
            | Some e ->
                clock := !clock +. 3.;
                ignore time_left;
                raise e
            | None -> "ok")
      with
      | v -> v
      | exception e -> "failed, " ^ Printexc.to_string e
    in
    Printf.printf "  %s: %s; retries after attempts %s\n" name outcome
      (String.concat " " (List.rev_map string_of_int !seen))
  in
  run_progress "progress twice, then 2 transient failures"
    [
      Transient "a";
      Performed "b";
      Transient "c";
      Performed "d";
      Transient "e";
      Transient "f";
    ];
  run_progress "progress, then 3 transient failures"
    [ Performed "a"; Transient "b"; Transient "c"; Transient "d" ];
  run_progress "max_elapsed 10 s, attempts of 3 s, progress each time"
    ~retry:(R.Retry.make ~max_retries:2 ~max_elapsed:10. ())
    [
      Performed "a"; Performed "b"; Performed "c"; Performed "d"; Performed "e";
    ];
  run_progress "max_elapsed 10 s, attempts of 3 s, no progress"
    ~retry:(R.Retry.make ~max_retries:5 ~max_elapsed:10. ())
    [ Busy 0.5; Busy 0.5; Busy 0.5; Busy 0.5; Busy 0.5 ]

let () =
  print_endline "Stream_reader.with_retries:";
  let n =
    Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
  in
  let classify = function
    | R.Error _ | Transient _ -> R.Retry.Retry { delay = None; safe = true }
    | _ -> R.Retry.Fail
  in
  (* Each attempt: a failure of the request, or the body's pieces, where
     [None] is a failure of the read. *)
  let case name
      ?(f = fun r -> List.of_seq (Seq.of_dispenser (fun () -> Reader.next r)))
      attempts =
    let tried = ref 0 in
    let attempt ~attempt:_ ~time_left:_ k =
      incr tried;
      match List.nth attempts (!tried - 1) with
      | `Fails e -> raise e
      | `Body pieces ->
          let rest = ref pieces in
          k (fun () ->
              match !rest with
              | [] -> None
              | Some p :: tl ->
                  rest := tl;
                  Some p
              | None :: _ -> raise (Transient "the connection was reset"))
    in
    match
      Reader.with_retries ~classify
        ~retry:(R.Retry.make ~initial_delay:0. ())
        ~sleep:ignore
        ~now:(fun () -> 0.)
        ~attempt
        (fun () -> R.Stream.sse_json n)
        f
    with
    | items ->
        Printf.printf "  %s: items %s; attempts %d\n" name
          (String.concat " " (List.map string_of_int items))
          !tried
    | exception R.Error (R.Unexpected { reason; _ }) ->
        let reason =
          match String.index_opt reason ':' with
          | Some i -> String.sub reason 0 i
          | None -> reason
        in
        Printf.printf "  %s: Unexpected (%s); attempts %d\n" name reason !tried
    | exception e ->
        Printf.printf "  %s: %s; attempts %d\n" name (Printexc.to_string e)
          !tried
  in
  case "the request fails, then the stream comes"
    [ `Fails (Transient "503"); `Body [ Some "data: {\"n\":1}\n\n" ] ];
  case "an event that does not decode first, retried"
    [
      `Body [ Some "data: {\"n\":\"one\"}\n\n" ];
      `Body [ Some "data: {\"n\":1}\n\ndata: {\"n\":2}\n\n" ];
    ];
  case "the read fails before the first item, retried"
    [ `Body [ None ]; `Body [ Some "data: {\"n\":1}\n\n" ] ];
  case "the read fails after the first item, not retried"
    [
      `Body [ Some "data: {\"n\":1}\n\n"; None ];
      `Body [ Some "data: {\"n\":1}\n\n" ];
    ];
  case "an event that does not decode after the first, not retried"
    [
      `Body [ Some "data: {\"n\":1}\n\n"; Some "data: {\"n\":\"two\"}\n\n" ];
      `Body [];
    ];
  case "an empty stream" [ `Body [] ];
  case "f fails, not retried"
    ~f:(fun _ -> raise (Transient "f"))
    [ `Body [ Some "data: {\"n\":1}\n\n" ]; `Body [] ];
  case "f stops early; next once closed"
    ~f:(fun r ->
      let first = Reader.next r in
      [ Option.get first ])
    [ `Body [ Some "data: {\"n\":7}\n\ndata: {\"n\":8}\n\n" ] ];
  (* The reader given to [f] is closed once [f] is done. *)
  let kept = ref None in
  case "the reader kept after f"
    ~f:(fun r ->
      kept := Some r;
      [])
    [ `Body [ Some "data: {\"n\":1}\n\ndata: {\"n\":2}\n\n" ] ];
  Printf.printf "  next on it: %s\n"
    (match Reader.next (Option.get !kept) with
    | None -> "None"
    | Some _ -> "an item?!");
  (* With [~close:false], the reader reads on after [f]. *)
  let tried = ref 0 in
  let r =
    Reader.with_retries ~close:false ~classify ~retry:R.Retry.none ~sleep:ignore
      ~now:(fun () -> 0.)
      ~attempt:(fun ~attempt:_ ~time_left:_ k ->
        incr tried;
        let rest = ref [ "data: {\"n\":1}\n\n"; "data: {\"n\":2}\n\n" ] in
        k (fun () ->
            match !rest with
            | [] -> None
            | p :: tl ->
                rest := tl;
                Some p))
      (fun () -> R.Stream.sse_json n)
      Fun.id
  in
  let a = Reader.next r in
  let b = Reader.next r in
  let c = Reader.next r in
  let show = function Some i -> string_of_int i | None -> "None" in
  Printf.printf "  ~close:false, next after f: %s %s %s; attempts %d\n" (show a)
    (show b) (show c) !tried

(* Without a clock: what depends on the time is left out, and the rest
   kept. A 429 with a Retry-After date and an absolute reset: no delay,
   the reset; with Retry-After in seconds, its delay. *)
let () =
  print_endline "Retry.failure without ~now:";
  let show name headers =
    let e, v =
      R.Retry.failure ~headers ~status:429 {|{"message": "slow down"}|}
    in
    let opt = function Some f -> Printf.sprintf "%.0f" f | None -> "-" in
    (match v with
    | R.Retry.Rate_limit { delay; reset; _ } ->
        Printf.printf "  %s: rate limit, delay %s, reset %s\n" name (opt delay)
          (opt reset)
    | _ -> Printf.printf "  %s: not a rate limit?!\n" name);
    Format.printf "    %a@." R.pp_error e
  in
  show "a date and a reset"
    [
      ("Retry-After", "Wed, 21 Oct 2026 07:28:00 GMT");
      ("x-ratelimit-remaining", "0");
      ("x-ratelimit-reset", "1792567680");
    ];
  show "a reset in seconds from now"
    [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "60") ];
  show "Retry-After: 5" [ ("Retry-After", "5") ];
  (* Through decode, as the runners do: a 2xx is classified when it fails
     to decode, as a GraphQL answer with only errors. *)
  let show_rules name rules status headers body =
    let opt = function Some f -> Printf.sprintf "%.0f" f | None -> "-" in
    let op =
      R.make ~meth:`POST ~path:"/graphql" ~response:(R.Json Jsont.int) ()
    in
    match R.Retry.decode ~rules ~headers op ~status body with
    | `Error (_, R.Retry.Rate_limit { delay; reset; minimum }) ->
        Printf.printf "  %s: rate limit, delay %s, reset %s, minimum %s\n" name
          (opt delay) (opt reset) (opt minimum)
    | `Error (_, R.Retry.Retry _) -> Printf.printf "  %s: retry\n" name
    | `Error (_, R.Retry.Fail) -> Printf.printf "  %s: fail\n" name
    | `Ok _ -> Printf.printf "  %s: ok?!\n" name
  in
  let exhausted =
    [ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "1792567680") ]
  in
  show_rules "GitHub's rules, a 403 at the limit" R.Retry.github_rules 403
    exhausted {|{"message": "API rate limit exceeded"}|};
  show_rules "GraphQL, RATE_LIMITED"
    {
      R.Retry.default_rules with
      classify = R.Retry.graphql_rate_limits R.Retry.default_rules.classify;
    }
    200 exhausted {|{"errors": [{"type": "RATE_LIMITED", "message": "limit"}]}|};
  show_rules "GraphQL, a secondary limit"
    {
      R.Retry.default_rules with
      classify = R.Retry.graphql_rate_limits R.Retry.default_rules.classify;
    }
    200
    [ ("x-ratelimit-remaining", "10") ]
    {|{"errors": [{"message": "You have exceeded a secondary rate limit."}]}|};
  print_endline "Retry.retryable:";
  List.iter
    (fun (name, rules) ->
      Printf.printf "  %s: %s\n" name
        (String.concat ", "
           (List.map
              (fun status ->
                Printf.sprintf "%d %b" status (R.Retry.retryable rules ~status))
              [ 200; 404; 408; 409; 429; 500; 503 ])))
    [
      ("default", R.Retry.default_rules);
      ( "409 retried",
        {
          R.Retry.default_rules with
          classify = R.Retry.classify ~conflict:true;
        } );
    ]
