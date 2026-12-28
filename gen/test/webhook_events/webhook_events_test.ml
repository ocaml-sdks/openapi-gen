open Openapi_gen

let () =
  List.iter
    (fun (e : Webhook_events.event) ->
      Printf.printf "%s: %s, %s%s\n" e.type_ e.schema
        (Webhook_events.constructor e.type_)
        (match e.doc with Some d -> Printf.sprintf ", %S" d | None -> ""))
    (Webhook_events.of_spec (Library.prepare (Library.read_spec "spec.json")))
