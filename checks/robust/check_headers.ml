(* The headers of a Log.Response from /x (fault_server.py): only
   x-ratelimit-remaining, besides the request id (not the cookie). *)
let rate_limit_headers headers =
  let s =
    String.concat ", "
      (List.map (fun (k, v) -> k ^ "=" ^ v) (List.filter (fun (k, _) -> k <> "x-github-request-id") headers))
  in
  if s = "x-ratelimit-remaining=59" && List.mem_assoc "x-github-request-id" headers then "ok, " ^ s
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
  | [ u ] when contains "key=REDACTED" u && not (contains "secret" u) -> "ok, key=REDACTED"
  | l -> "error: logged " ^ String.concat " " l
