(* native_eio BASE_URL: the GraphQL checks (cases.ml) with openapi-eio. *)
module Api = struct
  include Openapi_runtime.Default_api

  let retry_rules = Cases.rules
end

module M = Openapi_eio.Make (Api)
module C = Cases.Make (M.Runner)

let () =
  Eio_main.run @@ fun env ->
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  let conn = Openapi_eio.make ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) () in
  print_string (C.run (M.Client.make ~base_url:Sys.argv.(1) (Openapi_runtime.Headers []) conn) ~id)
