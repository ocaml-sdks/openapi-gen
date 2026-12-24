(* Which generated operations are marked as holding secrets in their
   bodies (spec.json, overrides.json), and the requests made from them. *)
module V = Gen_test_secret.Vault

let show name (op : _ Openapi_runtime.op) =
  let r =
    Openapi_runner.to_http ~base_url:"https://vault.example/v1"
      ~auth:(Openapi_runner.Headers []) op
  in
  Printf.printf "%s: operation %b, request %b\n" name op.secret r.secret

let () =
  show "token, marked in the specification"
    (V.token ~body:(V.Token_body.make ~key:"k" ()) ());
  show "access, marked by the overrides" (V.access ~name:"db" ());
  show "list, not marked" (V.list ())
