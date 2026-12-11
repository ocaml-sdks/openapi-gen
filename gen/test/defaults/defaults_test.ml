(* Constants and defaults of required members, and optional nullable
   members, in generated code (spec.json). *)
module B = Gen_test_defaults.Blocks
module R = Openapi_runtime

let encode codec v =
  match Jsont_bytesrw.encode_string codec v with
  | Ok s -> s
  | Error e -> "error: " ^ e

let caller : B.Caller.t -> string = function
  | { type_ = Direct } -> "direct"
  | { type_ = Code c } -> "code " ^ c.id
  | _ -> "other"

let show (b : B.Block.t) =
  Printf.printf
    "  type %s, kind %s, size %d, scale %g, label %s, visible %b, mode %s, \
     caller %s, origin %s, note %s\n"
    b.type_ b.kind b.size b.scale b.label b.visible
    (B.Block_mode.to_string b.mode)
    (caller b.caller) (caller b.origin)
    (match b.note with
    | None -> "absent"
    | Some None -> "null"
    | Some (Some n) -> n)

let code = B.Caller.make ~type_:(Code (B.Caller_Code.make ~id:"c1" ())) ()

let () =
  print_endline "make, with the defaults (origin's does not decode):";
  (match B.Block.make () with
  | _ -> print_endline "  made?!"
  | exception Invalid_argument _ -> print_endline "  Invalid_argument");
  print_endline "make, with origin:";
  let b = B.Block.make ~origin:code () in
  show b;
  Printf.printf "  %s\n" (encode B.Block.jsont b);
  print_endline "make, with values, and null through a record update:";
  let b =
    {
      (B.Block.make ~size:8 ~mode:Fast ~caller:code ~origin:code ~note:"n" ()) with
      cache = None;
    }
  in
  show b;
  let b = { b with note = Some None } in
  Printf.printf "  %s\n" (encode B.Block.jsont b);
  print_endline "decoding, the members with a default absent:";
  (match
     R.decode_json B.Block.jsont
       {|{"type":"block","kind":"plain","origin":{"type":"direct"}}|}
   with
  | Ok b -> show b
  | Error e -> Printf.printf "  error %s\n" e);
  print_endline "decoding, origin absent (its default does not decode):";
  (match R.decode_json B.Block.jsont {|{"type":"block","kind":"plain"}|} with
  | Ok b -> show b
  | Error _ -> print_endline "  error");
  print_endline "a recursive type:";
  match
    R.decode_json B.Tree.jsont
      {|{"name":"root","kids":[{"name":"leaf","caller":{"type":"code","id":"x"}}]}|}
  with
  | Ok t ->
      Printf.printf "  %s: caller %s; %s\n" t.name (caller t.caller)
        (String.concat ", "
           (List.map
              (fun (k : B.Tree.t) -> k.name ^ ": caller " ^ caller k.caller)
              (Option.value ~default:[] t.kids)))
  | Error e -> Printf.printf "  error %s\n" e
