(* native BASE_URL: the GraphQL checks (cases.ml) with openapi-lwt (curl;
   native_cohttp: cohttp-lwt-unix). *)
module Api = struct
  include Openapi_runtime.Default_api

  let retry_rules = Cases.rules
end

module M = Openapi_lwt.Make (Api)
module C = Cases.Make (M.Runner)

let () =
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  print_string (Lwt_main.run (C.run (M.Client.make ~base_url:Sys.argv.(1) (Openapi_runtime.Headers [])) ~id))
