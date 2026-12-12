(* Merge patches: the generated patch constructors and patch_of, and the
   JSON bodies the PATCH methods send (those of gcloud's test, whose
   cases these are). *)

module P = Gen_test_patch.Schemas_widgets
module W = Gen_test_patch.Widgets
module G = Gen_test_patch.Gadgets
module M = Openapi_runtime.String_map

let json j =
  match Jsont_bytesrw.encode_string Jsont.json j with
  | Ok s -> s
  | Error _ -> "error"

let show what (p : P.Widget.patch) =
  Printf.printf "%s: %s\n" what (json (p :> Jsont.json))

(* The body a method sends, as a runner sends it. *)
let body what op =
  match Openapi_runner.to_http ~base_url:"https://x/" ~auth:(Headers []) op with
  | r ->
      Printf.printf "%s: %s %s %s\n" what r.meth r.url
        (Option.value ~default:"(no body)" r.body);
      List.iter
        (fun (k, v) ->
          if String.lowercase_ascii k = "content-type" then
            Printf.printf "  Content-Type: %s\n" v)
        r.headers
  | exception Invalid_argument _ -> Printf.printf "%s: Invalid_argument\n" what

(* The lines of a file from the one starting with [first] to the next one
   starting with [last]. *)
let section f first last =
  let lines =
    String.split_on_char '\n' (In_channel.with_open_text f In_channel.input_all)
  in
  let rec drop = function
    | [] -> []
    | l :: r as all ->
        if String.starts_with ~prefix:first l then all else drop r
  in
  let rec take = function
    | [] -> []
    | l :: r -> if String.starts_with ~prefix:last l then [ l ] else l :: take r
  in
  List.iter print_endline
    (match drop lines with [] -> [] | l :: r -> l :: take r)

let map l = List.fold_left (fun m (k, v) -> M.add k v m) M.empty l

let time s =
  match Ptime.of_rfc3339 s with Ok (t, _, _) -> t | Error _ -> assert false

let () =
  print_endline "== report";
  print_string (In_channel.with_open_text "gen.log" In_channel.input_all);
  print_endline "== interfaces";
  section "schemas_widgets.mli" "module Widget : sig" "end";
  section "widgets.mli" "val patch :" "  Schemas_widgets";
  section "widgets.mli" "val patch_masked :" "  Schemas_widgets";
  section "widgets.mli" "val patch_wrapped :" "  Schemas_widgets";
  section "widgets.mli" "val patch_settings :" "  (string";
  section "widgets.mli" "val patch_plain :" "  Schemas_widgets";
  section "widgets.mli" "val update :" "  Schemas_widgets";
  section "gadgets.mli" "  val patch :" "    patch";
  section "gadgets.mli" "val edit :" "  Schemas_gadgets"

let () =
  print_endline "== constructors";
  show "nothing" (P.Widget.patch ());
  show "scalars set"
    (P.Widget.patch ~name:(Some "w") ~size:(Some 3)
       ~count:(Some 9007199254740993L) ~ratio:(Some 0.5) ~enabled:(Some false)
       ~expire_time:(Some (time "2026-12-03T10:00:00.5Z"))
       ~ttl:(Some (Ptime.Span.of_int_s 90))
       ~state:(Some P.Widget_state.ACTIVE)
       ~extra:(Some (Jsont.Json.list [ Jsont.Json.number 1. ]))
       ());
  show "scalars removed"
    (P.Widget.patch ~name:None ~size:None ~count:None ~expire_time:None
       ~ttl:None ~state:None ~extra:None ());
  show "an entry removed, one set"
    (P.Widget.patch
       ~labels:(Some (map [ ("env", None); ("team", Some "a") ]))
       ());
  show "a key with a dot removed"
    (P.Widget.patch ~labels:(Some (map [ ("a.b", None) ])) ());
  show "the whole map removed" (P.Widget.patch ~labels:None ());
  show "no entry: nothing changes" (P.Widget.patch ~labels:(Some M.empty) ());
  show "int64 values"
    (P.Widget.patch ~limits:(Some (map [ ("cpu", Some 4L); ("ram", None) ])) ());
  show "objects in a map, sent whole"
    (P.Widget.patch
       ~attrs:
         (Some (map [ ("x", Some (P.Part.make ~weight:2 ())); ("y", None) ]))
       ());
  show "an array replaced"
    (P.Widget.patch
       ~parts:(Some [ P.Part.make ~name:"a" (); P.Part.make ~weight:1 () ])
       ());
  show "an array removed" (P.Widget.patch ~parts:None ());
  show "nested objects patched"
    (P.Widget.patch
       ~config:
         (Some
            (P.Widget_config.patch ~depth:None ~tags:(Some [ "t" ])
               ~inner:(Some (P.Widget_config_inner.patch ~flag:(Some true) ()))
               ()))
       ());
  show "a nested object removed" (P.Widget.patch ~owner:None ());
  show "a nested object set from a record (merged)"
    (P.Widget.patch
       ~owner:(Some (P.Owner.patch_of (P.Owner.make ~email:"e@x" ())))
       ());
  show "a nested object replaced (diffed)"
    (P.Widget.patch
       ~owner:
         (Some
            (P.Owner.patch_of
               ~before:(P.Owner.make ~email:"e@x" ~team:"t" ())
               (P.Owner.make ~email:"f@x" ())))
       ());
  show "recursion"
    (P.Widget.patch
       ~tree:
         (Some
            (P.Node.patch
               ~child:(Some (P.Node.patch ~value:(Some "c") ~child:None ()))
               ~children:(Some [ P.Node.make ~value:"d" () ])
               ()))
       ());
  show "mutual recursion"
    (P.Widget.patch
       ~ping:
         (Some
            (P.Ping.patch
               ~pong:
                 (Some (P.Pong.patch ~ping:(Some (P.Ping.patch ~n:None ())) ()))
               ()))
       ())

let () =
  print_endline "== patch_of";
  let before =
    P.Widget.make ~name:"w" ~id:"1" ~size:3
      ~labels:(map [ ("env", "dev"); ("team", "a"); ("keep", "k") ])
      ~config:
        (P.Widget_config.make ~mode:"m" ~depth:2 ~update_time:"t1"
           ~inner:(P.Widget_config_inner.make ~flag:true ())
           ())
      ~parts:[ P.Part.make ~name:"a" () ]
      ~owner:(P.Owner.make ~email:"e@x" ())
      ()
  in
  show "unchanged" (P.Widget.patch_of ~before before);
  show "changed"
    (P.Widget.patch_of ~before
       {
         before with
         size = Some 4;
         labels = Some (map [ ("env", "prod"); ("keep", "k") ]);
         config =
           Some
             (P.Widget_config.make ~mode:"m"
                ~inner:(P.Widget_config_inner.make ())
                ());
         parts = Some [ P.Part.make ~name:"a" (); P.Part.make ~name:"b" () ];
         owner = None;
         count = Some 5L;
       });
  (* Read-only members, nested ones included, are never sent, whether
     they changed or not. *)
  show "read-only members changed"
    (P.Widget.patch_of ~before
       {
         before with
         id = Some "2";
         config =
           Some
             (P.Widget_config.make ~mode:"n" ~depth:2 ~update_time:"t2"
                ~inner:(P.Widget_config_inner.make ~flag:true ())
                ());
       });
  (* Through records defined in terms of each other: a read-only member
     of one is left out too. *)
  let ping etag = P.Ping.make ~pong:(P.Pong.make ~etag ()) () in
  show "read-only member of a recursive group changed"
    (P.Widget.patch_of
       ~before:{ before with ping = Some (ping "a") }
       { before with ping = Some (ping "b") });
  show "without before" (P.Widget.patch_of before)

let () =
  print_endline "== requests";
  let name = "widgets/w" in
  body "patch"
    (W.patch ~name
       ~body:
         (P.Widget.patch
            ~labels:(Some (map [ ("env", None) ]))
            ~owner:None ~size:(Some 1) ())
       ());
  body "patch_masked (unchanged)"
    (W.patch_masked ~name ~update_mask:"size,labels"
       ~body:(P.Widget.make ~size:1 ()) ());
  body "patch_wrapped (unchanged)"
    (W.patch_wrapped ~name
       ~body:
         (P.Update_widget_request.make ~widget:(P.Widget.make ~size:1 ())
            ~update_mask:"size" ())
       ());
  body "update (PUT, unchanged)"
    (W.update ~name ~body:(P.Widget.make ~size:1 ()) ());
  body "patch_plain (application/json only, unchanged)"
    (W.patch_plain ~name ~body:(P.Owner.make ~team:"t" ()) ());
  body "report (not a patch, only another +json type)"
    (W.report ~name ~body:(P.Owner.make ~team:"t" ()) ());
  body "patch_settings (a map, unchanged)"
    (W.patch_settings ~name ~body:(map [ ("a", "1") ]) ());
  body "edit (a body defined inline)"
    (G.edit ~id:"g"
       ~body:
         (G.Edit_body.patch ~label:None
            ~spec:
              (Some
                 (Gen_test_patch.Schemas_gadgets.Gadget_spec.patch
                    ~size:(Some 2) ~color:None ()))
            ~tags:(Some (map [ ("a", Some "x"); ("b", None) ]))
            ())
       ());
  body "edit (names: a schema Patch, members patch, self and jsont)"
    (G.edit ~id:"g"
       ~body:
         (G.Edit_body.patch
            ~notes:
              (Some
                 (Gen_test_patch.Schemas_gadgets.Patch.patch ~patch:(Some "p")
                    ~self:None ~jsont:(Some "j")
                    ~items:
                      (Some
                         [
                           Gen_test_patch.Schemas_gadgets.Patch.make ~self:"s"
                             ();
                         ])
                    ~next:
                      (Some
                         (Gen_test_patch.Schemas_gadgets.Patch.patch ~patch:None
                            ()))
                    ()))
            ())
       ());
  print_endline "== codec";
  Printf.printf "patch_jsont: %s\n"
    (match
       Jsont_bytesrw.encode_string P.Widget.patch_jsont
         (P.Widget.patch ~size:(Some 2) ())
     with
    | Ok s -> s
    | Error _ -> "error")
