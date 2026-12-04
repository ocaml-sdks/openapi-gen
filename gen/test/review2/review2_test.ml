(* The generated code of the specifications: values decoded and encoded
   back. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let round name codec s =
  match R.decode_json codec s with
  | Ok v -> Printf.printf "%s: %s -> %s\n" name s (Result.get_ok (Jsont_bytesrw.encode_string codec v))
  | Error e -> Printf.printf "%s: %s: %s\n" name s e

let () =
  let module S = Gen_test_review2.Shapes in
  round "shape" S.Shape.jsont {|{"kind":"circle","name":"a","radius":1}|};
  round "shape" S.Shape.jsont {|{"kind":"square","id":"b","side":2}|};
  (match R.decode_json S.Shape.jsont {|{"kind":"circle","diameter":2}|} with
  | Ok { kind = Circle { size = Some (Diameter d) }; _ } -> Printf.printf "circle of diameter %g\n" d
  | _ -> print_endline "circle: unexpected");
  let module B = Gen_test_review2.Boxes in
  round "box" B.Box.jsont {|{"foo_bar":"x","fooBar":1}|};
  round "box" B.Box.jsont {|{"baz":"y","qux":2}|};
  let b = B.Box.make ~first:(Foo_bar "z") ~second:(Foo_bar_2 3) () in
  Printf.printf "box: %s\n" (Result.get_ok (Jsont_bytesrw.encode_string B.Box.jsont b))
