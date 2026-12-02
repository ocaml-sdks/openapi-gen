(* node node.bc.js BASE_URL: the GraphQL checks (cases.ml) with the fetch
   backend (openapi-lwt-js). *)
module Api = struct
  include Openapi_runtime.Default_api

  let retry_rules = Cases.rules
end

module M = Openapi_lwt.Make (Api)
module C = Cases.Make (M.Runner)

let () =
  let argv = Js_of_ocaml.Js.to_array (Js_of_ocaml.Js.Unsafe.js_expr "process.argv") in
  let base_url = Js_of_ocaml.Js.to_string argv.(2) in
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  Lwt.async (fun () ->
      Lwt.map
        (fun s ->
          print_string s;
          flush stdout)
        (C.run (M.Client.make ~base_url (Openapi_runtime.Headers [])) ~id))
