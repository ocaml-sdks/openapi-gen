(* The headers of a Log.Response from /x (fault_server.py): only
   x-ratelimit-remaining, besides the request id (not the cookie). *)
let rate_limit_headers headers =
  let s =
    String.concat ", "
      (List.map (fun (k, v) -> k ^ "=" ^ v) (List.filter (fun (k, _) -> k <> "x-github-request-id") headers))
  in
  if s = "x-ratelimit-remaining=59" && List.mem_assoc "x-github-request-id" headers then "ok, " ^ s
  else "error: unexpected headers: " ^ s
