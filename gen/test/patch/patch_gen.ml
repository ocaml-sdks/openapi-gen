(* The generator as a library, as a front end using shared schemas
   (gcloud's) does it, on a synthetic specification with merge patches:
   a profile whose rule is gcloud's (Profile.merge_patch: a PATCH whose
   body can be application/merge-patch+json and has members, with no
   field mask as a parameter or as a member of the body), whose int64s are
   JSON strings and durations Ptime spans (Durations), as Google's; the
   schemas shared by the groups in units (Shared, the merge-patch bodies
   among their roots), the groups referring to them by their paths. *)
open Openapi_gen

let mask j = Profile.str "format" j = Some "google-fieldmask"

let profile =
  {
    Profile.default with
    reserved_paths = true;
    formats =
      (fun ~typ ~format ->
        match (typ, format) with
        | "integer", "int64" ->
            Some
              {
                ocaml = "int64";
                codec = "Openapi_runtime.int64_string";
                to_text = "Stdlib.Int64.to_string";
                zero = Some "0L";
              }
        | "string", "duration" ->
            Some
              {
                ocaml = "Ptime.Span.t";
                codec = "Durations.jsont";
                to_text = "Durations.to_string";
                zero = None;
              }
        | _ -> Profile.standard_formats ~typ ~format);
    merge_patch =
      (fun o ->
        o.meth = "patch"
        && Profile.content_type_merge_patch o
        && o.body_members <> []
        && (not
              (List.exists
                 (fun p ->
                   Option.fold ~none:false ~some:mask
                     (Profile.member "schema" p))
                 o.parameters))
        && not (List.exists (fun (_, s) -> mask s) o.body_members));
  }

let groups = [ ("widgets", "Widgets"); ("gadgets", "Gadgets") ]
let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let () =
  let spec = Yojson.Safe.from_file Sys.argv.(1) in
  (* The component schemas each group uses, and those merge-patch bodies
     reach (through the group's own definitions too: gadgets' body is
     defined inline), from a first run where they are placeholders. *)
  let is_placeholder m = String.length m > 0 && m.[0] = '\000' in
  let schema_of m = String.sub m 1 (String.length m - 1) in
  let refs = ref [] and patch_roots = ref [] in
  let first =
    {
      profile with
      external_schema =
        (fun c ->
          refs := c :: !refs;
          Some ("\000" ^ c));
    }
  in
  let shared_groups =
    List.map
      (fun (group, module_name) ->
        refs := [];
        let entries, ops, _ =
          Normalise.run ~profile:first ~spec ~group ~prefix:"" ()
        in
        ignore
          (Normalise.patches
             ~external_:(fun m ->
               if is_placeholder m then
                 patch_roots := schema_of m :: !patch_roots;
               false)
             entries
             (Normalise.patch_roots ops));
        {
          Shared.name = group;
          module_name;
          roots = List.sort_uniq compare !refs;
          sent = [];
        })
      groups
  in
  let names =
    match
      Option.bind
        (Normalise.member "components" spec)
        (Normalise.member "schemas")
    with
    | Some (`Assoc l) -> List.map fst l
    | _ -> []
  in
  let names =
    List.filter
      (fun n ->
        List.exists (fun (g : Shared.group) -> List.mem n g.roots) shared_groups)
      names
  in
  let shared =
    Shared.plan
      ~patch_roots:(List.sort_uniq compare !patch_roots)
      ~profile ~spec ~used:(List.map snd groups) ~names shared_groups
  in
  List.iter
    (fun (u, mli, ml) ->
      let f = String.lowercase_ascii u in
      write (f ^ ".mli") mli;
      write (f ^ ".ml") ml)
    (Shared.emit_units ~profile ~libmod:"Gen_test_patch"
       ~header:(fun u -> "Schemas: " ^ u ^ ".")
       shared);
  let gprofile =
    {
      profile with
      external_schema =
        (fun c ->
          match shared.module_of c with
          | m -> Some (shared.path m)
          | exception Failure _ -> None);
    }
  in
  Printf.printf "units: %s\n" (String.concat ", " (List.map fst shared.units));
  Printf.printf "patch types: %s\n"
    (String.concat ", "
       (List.filter_map
          (fun (e : Normalise.entry) ->
            if shared.patched e.mname then Some (shared.path e.mname) else None)
          shared.entries));
  List.iter
    (fun (group, m) ->
      let ((entries, ops, _) as ir) =
        Normalise.run ~profile:gprofile ~spec ~group ~prefix:"" ()
      in
      (* The bodies Emit gives the operations, as a front end emitting
         some of its own would find them. *)
      let env =
        Emit.env
          ~patches:(Emit.group_patches ~patches:shared.patched entries ops)
          ~runtime:profile.runtime ()
      in
      List.iter
        (fun (op : Normalise.op) ->
          if op.merge_patch then
            Printf.printf "%s.%s: merge patch, body %s\n" m op.fn
              (match Emit.patch_body env op with
              | Some b -> b ^ ".patch"
              | None -> "unchanged"))
        ops;
      let canonical m =
        match shared.top m with
        | n -> Some ("Gen_test_patch." ^ n)
        | exception Not_found -> None
      in
      let mli, ml =
        Emit.generate
          ~env:(Emit.env ~canonical ~runtime:profile.runtime ())
          ~patches:shared.patched ~read_only:shared.read_only ~profile
          ~title:group ~group ir
      in
      let f = String.lowercase_ascii m in
      write (f ^ ".mli") mli;
      write (f ^ ".ml") ml)
    groups
