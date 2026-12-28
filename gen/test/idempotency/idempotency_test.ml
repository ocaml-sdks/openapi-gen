(* Whether generated operations are idempotent (spec.json): with their
   idempotency key or without it. *)
module M = Gen_test_idempotency.Mail

let show name (op : _ Openapi_runtime.op) =
  Printf.printf "%s: %s\n" name
    (match op.idempotent with
    | None -> "as its method says"
    | Some b -> string_of_bool b)

let () =
  let body = M.Send_body.make ~to_:"a@example.com" () in
  show "send, with a key" (M.send ~idempotency_key:"k1" ~body ());
  show "send, without a key" (M.send ~body ());
  show "charge, whose key is required" (M.charge ~idempotency_key:"k2" ());
  show "draft, with no key" (M.draft ())
