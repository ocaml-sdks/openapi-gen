(* The generated code of the specifications: values decoded and encoded
   back. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let round name codec s =
  match R.decode_json codec s with
  | Ok v ->
      Printf.printf "%s: %s -> %s\n" name s
        (Result.get_ok (Jsont_bytesrw.encode_string codec v))
  | Error e -> Printf.printf "%s: %s: %s\n" name s e

let () =
  let module S = Gen_test_review2.Shapes in
  round "shape" S.Shape.jsont {|{"kind":"circle","name":"a","radius":1}|};
  round "shape" S.Shape.jsont {|{"kind":"square","id":"b","side":2}|};
  (match R.decode_json S.Shape.jsont {|{"kind":"circle","diameter":2}|} with
  | Ok { kind = Circle { size = Some (Diameter d) }; _ } ->
      Printf.printf "circle of diameter %g\n" d
  | _ -> print_endline "circle: unexpected");
  let module B = Gen_test_review2.Boxes in
  round "box" B.Box.jsont {|{"foo_bar":"x","fooBar":1}|};
  round "box" B.Box.jsont {|{"baz":"y","qux":2}|};
  let b = B.Box.make ~first:(Foo_bar "z") ~second:(Foo_bar_2 3) () in
  Printf.printf "box: %s\n"
    (Result.get_ok (Jsont_bytesrw.encode_string B.Box.jsont b))

let () =
  let module S = Gen_test_review2.Stats in
  let show name op status body f =
    match R.of_http op ~status body with
    | Ok v -> Printf.printf "%s %d: %s\n" name status (f v)
    | Error e -> Format.printf "%s %d: %a@." name status R.pp_error e
  in
  show "a" (S.stats ()) 202 {|{"a_pending":"x"}|} (function
    | S.Stats_response_2.Success r -> "done " ^ r.a_done
    | Accepted r -> "pending " ^ r.a_pending
    | Other _ -> "other");
  show "b" (S.stats_2 ()) 202 {|{"b_pending":"y"}|} (function
    | S.Stats_response_4.Success r -> "done " ^ r.b_done
    | Accepted r -> "pending " ^ r.b_pending
    | Other _ -> "other");
  show "c" (S.list ()) 200 {|{"other":"z"}|} (function
    | S.List_response_2.Success r -> "success " ^ r.ok
    | Success_2 r -> "success_2 " ^ r.other
    | Other _ -> "other")

let () =
  let module T = Gen_test_review2.Trees in
  round "node" T.Node.jsont {|{"name":"a","children":[{"name":"b"}]}|};
  round "forest" T.Forest.jsont
    {|{"trees":[{"name":"t","forest":{"trees":[]}}]}|};
  round "lazy" T.Lazy.jsont {|{"name":"l"}|};
  round "stamp" T.Stamp.jsont
    {|{"time":{"at":"2026-12-04T10:00:00Z"},"at":"2026-12-04T11:00:00Z","on":"2026-12-04"}|}

let () = Printf.printf "base URL: %s\n" (Option.get Review2_lib.Api.base_url)

let () =
  let module S = Gen_test_review2.Stars in
  round "stars" S.Stars.jsont
    {|{"escaped":[{"login":"a"},{"starred_at":"t","user":{"login":"b"}}]}|};
  round "extended" S.Extended.jsont {|{"id":"1","extra":"x"}|}

(* Path parameters with a default: optional, and the default when left
   out. *)
let () =
  let module I = Gen_test_review2.Items in
  let url op =
    (R.to_http ~base_url:"https://example.com" ~auth:(R.Headers []) op).url
  in
  Printf.printf "defaults: %s; given: %s\n"
    (url (I.list_messages ()))
    (url (I.list_messages ~user_id:"u1" ~page:2 ()))
