(* Code generated with the hooks of other front ends (hooks_gen.ml). *)
module T = Gen_test_hooks.Things

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let auth = R.Headers []

(* The URL a runner sends an operation to: its override, else the
   operation's own base URL, else the API's. *)
let url ?override ~default op =
  match R.request_base_url ?override ~default op with
  | Some base_url -> (R.to_http ~base_url ~auth op).url
  | None -> "no base URL"

let () =
  print_endline "base URLs:";
  let default = Some "https://api.example/v1" in
  Printf.printf "  own: %s\n" (url ~default (T.get ~id:"a/b" ()));
  Printf.printf "  the API's: %s\n" (url ~default (T.list ()));
  Printf.printf "  overridden: %s, %s\n"
    (url ~override:"http://localhost:8080" ~default (T.get ~id:"a" ()))
    (url ~override:"http://localhost:8080" ~default (T.list ()));
  Printf.printf "  no API default: %s, %s\n"
    (url ~default:None (T.get ~id:"a" ()))
    (url ~default:None (T.list ()))

let () =
  print_endline "reserved expansion:";
  List.iter
    (fun name ->
      Printf.printf "  %s -> %s\n" name
        (url ~default:(Some "https://api.example/v1") (T.publish ~name ())))
    [ "projects/p/topics/t"; "a b/c?d#e%f/"; "" ];
  Printf.printf "  path_segment: %s\n" (R.path_segment "projects/p");
  (* An operation whose path parameter the profile encodes with
     path_strict ([Profile.path_encoder]): '+' and ':' encoded. *)
  List.iter
    (fun document ->
      Printf.printf "  strict: %s -> %s\n" document
        (url ~default:(Some "https://api.example/v1") (T.commit ~document ())))
    [ "projects/p/databases/d/documents/c/a+b:c"; "c/a b@d" ]

let () =
  print_endline "custom response:";
  match R.of_http (T.count ()) ~status:200 {|{"count":3}|} with
  | Ok n -> Printf.printf "  %d\n" n
  | Error e -> Format.printf "  %a@." R.pp_error e

(* Members whose absence stands for their zero value (x-zero-default):
   plain, absent or null is the zero, the zero is not sent; but a date
   (no zero) and untyped JSON stay options. *)
let () =
  print_endline "zero defaults:";
  let encode t = Result.get_ok (Jsont_bytesrw.encode_string T.Thing.jsont t) in
  List.iter
    (fun s ->
      match R.decode_json T.Thing.jsont s with
      | Ok (t : T.Thing.t) ->
          Printf.printf
            "  %s -> state %s, note %S, tags [%s], sizes %d, created %b, extra \
             %b -> %s\n"
            s
            (T.Thing_state.to_string t.state)
            t.note (String.concat ";" t.tags)
            (R.String_map.cardinal t.sizes)
            (t.created <> None) (t.extra <> None) (encode t)
      | Error e -> Printf.printf "  %s -> error %s\n" s e)
    [
      "{}";
      {|{"state":null,"note":null,"tags":null,"sizes":null}|};
      {|{"state":"STATE_UNSPECIFIED","note":"","tags":[],"sizes":{}}|};
      {|{"state":"ACTIVE","note":"n","tags":["a"],"sizes":{"x":1},"created":"2026-12-02T10:00:00Z","extra":0}|};
      {|{"state":"NEW"}|};
    ];
  Printf.printf "  make (): %s\n" (encode (T.Thing.make ()))

(* Parameter-only formats (Profile.param_formats): uint32 parameters are
   ints, alone, in lists and through a component (Limit); members of that
   format stay Uint32.t, inline or through the same component. *)
let () =
  print_endline "parameter formats:";
  Printf.printf "  %s\n"
    (url ~default:(Some "https://api.example/v1")
       (T.list ~max_results:3 ~ids:[ 1; 2 ] ~limit:5 ()));
  match R.decode_json T.Thing.jsont {|{"asn":4294967295,"limit":7}|} with
  | Ok (t : T.Thing.t) ->
      let show = function
        | Some (u : R.Uint32.t) -> R.Uint32.to_string u
        | None -> "-"
      in
      Printf.printf "  members: asn %s, limit %s\n" (show t.asn) (show t.limit)
  | Error e -> Printf.printf "  error %s\n" e

(* Headers that operations always send (Profile.operation_headers), before
   the values of a parameter of the same name; a header's list is one
   comma-separated value. *)
let () =
  print_endline "operation headers:";
  let show op =
    let r = R.to_http ~base_url:"https://api.example/v1" ~auth op in
    String.concat "; "
      (List.map
         (fun (k, v) -> k ^ ": " ^ v)
         (List.filter (fun (k, _) -> k <> "User-Agent") r.headers))
  in
  Printf.printf "  list: %s\n" (show (T.list ()));
  Printf.printf "  list, with features: %s\n"
    (show (T.list ~x_features:[ "extra"; "more" ] ()));
  Printf.printf "  count: %s\n" (show (T.count ()));
  Printf.printf "  get, tags: %s\n"
    (show (T.get ~id:"a" ~x_tags:[ "a"; "b" ] ()))
