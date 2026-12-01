(* The module generated from spec31.json (OpenAPI 3.1): types, and a value
   decoded and encoded back. *)
module M = Gen_test_m31.M31

let () =
  let s = {|{"names":["a",null],"labels":{"x":"1","y":null},"maybe":null,"const":"fixed","settings":{"mode":"m"}}|} in
  match Openapi_runtime.decode_json M.Thing.jsont s with
  | Error e -> print_endline ("decode error: " ^ e)
  | Ok (t : M.Thing.t) ->
      Printf.printf "names: %s\n" (String.concat ", " (List.map (function Some n -> n | None -> "null") t.names));
      Printf.printf "labels: %s\n"
        (String.concat ", "
           (List.map (fun (k, v) -> k ^ "=" ^ Option.value ~default:"null" v) (Openapi_runtime.String_map.bindings t.labels)));
      Printf.printf "maybe: %s\n" (match t.maybe with Some n -> string_of_int n | None -> "null");
      Printf.printf "back: %s\n" (Result.get_ok (Jsont_bytesrw.encode_string M.Thing.jsont t))
