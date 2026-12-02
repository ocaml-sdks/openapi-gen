(* Code generated with the hooks of other front ends (hooks_gen.ml). *)
module T = Gen_test_hooks.Things
module R = Openapi_runtime

let auth = R.Headers []

(* The URL a runner sends an operation to: its override, else the
   operation's own base URL, else the API's. *)
let url ?override ~default op =
  match R.request_base_url ?override ~default op with
  | Some base_url -> (R.to_http ~base_url ~auth op).url
  | None -> "no base URL"

let () =
  print_endline "base URLs:";
  let default = Some "https://api.example/v1" in
  Printf.printf "  own: %s\n" (url ~default (T.get ~id:"a/b" ()));
  Printf.printf "  the API's: %s\n" (url ~default (T.list ()));
  Printf.printf "  overridden: %s, %s\n"
    (url ~override:"http://localhost:8080" ~default (T.get ~id:"a" ()))
    (url ~override:"http://localhost:8080" ~default (T.list ()));
  Printf.printf "  no API default: %s, %s\n" (url ~default:None (T.get ~id:"a" ())) (url ~default:None (T.list ()))
