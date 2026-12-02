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

let () =
  print_endline "reserved expansion:";
  List.iter
    (fun name -> Printf.printf "  %s -> %s\n" name (url ~default:(Some "https://api.example/v1") (T.publish ~name ())))
    [ "projects/p/topics/t"; "a b/c?d#e%f/"; "" ];
  Printf.printf "  path_segment: %s\n" (R.path_segment "projects/p")

let () =
  print_endline "custom response:";
  match R.of_http (T.count ()) ~status:200 {|{"count":3}|} with
  | Ok n -> Printf.printf "  %d\n" n
  | Error e -> Format.printf "  %a@." R.pp_error e
