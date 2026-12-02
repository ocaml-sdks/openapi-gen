(* native_async BASE_URL: the GraphQL checks (cases.ml) with openapi-async. *)
module Api = struct
  include Openapi_runtime.Default_api

  let retry_rules = Cases.rules
end

module M = Openapi_async.Make (Api)
module C = Cases.Make (M.Runner)

let () =
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  Async_unix.Thread_safe.block_on_async_exn (fun () ->
      Async_kernel.Deferred.map
        ~f:print_string
        (C.run (M.Client.make ~base_url:Sys.argv.(1) (Openapi_runtime.Headers [])) ~id))
