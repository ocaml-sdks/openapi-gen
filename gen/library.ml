(** The bindings of a whole specification as one dune library: what the
    [openapi-gen] command writes by default. *)

type result = {
  files : (string * string) list;
  groups : int;
  operations : int;
  skipped : (string * Normalise.skipped) list;
  schemas : int;
  units : int;
  schema_module : string -> string option;
}

let read_spec = Spec_file.read

let prepare ?overrides spec =
  let spec =
    match overrides with
    | Some file -> Overrides.apply ~file spec
    | None -> spec
  in
  Alternatives.lists (Openapi31.apply spec)

(* The library mode: the groups' modules, Api, the units of shared
   schemas (see Shared) and the main module. Each group keeps an alias for
   each schema it uses, directly or not, as when it had its own copies
   (Github_api.Issues.Issue). *)
let generate ?(chunk = 100) ?(strip_area = false) ?public_name ?(extra = [])
    ~(profile : Profile.t) ~spec ~library:lib () =
  let open Normalise in
  let files = ref [] in
  let write f s = files := (f, s) :: !files in
  let groups = Hashtbl.create 64 in
  (match member "paths" spec with
  | Some (`Assoc paths) ->
      List.iter
        (fun (path, item) ->
          List.iter
            (fun m ->
              match Option.bind (member m item) (profile.group ~path) with
              | Some g -> Hashtbl.replace groups g ()
              | None -> ())
            methods)
        paths
  | _ -> ());
  let groups =
    List.sort compare (Hashtbl.fold (fun g () acc -> g :: acc) groups [])
  in
  let libmod = String.capitalize_ascii lib in
  (* A module named like the library is its main module. *)
  let used = ref [ "Api"; libmod ] in
  let fresh base =
    let m = uniq !used base in
    used := m :: !used;
    m
  in
  let named =
    List.map (fun group -> (group, fresh (module_name group))) groups
  in
  (* The groups, referring to each component schema they use by a
     placeholder: the schemas each refers to, and those it sends. They are
     normalised again below, once the names of the schemas are known. *)
  let placeholder = "\000" in
  let is_placeholder m = String.length m > 0 && m.[0] = '\000' in
  let schema_of m = String.sub m 1 (String.length m - 1) in
  let refs = ref [] and patch_roots = ref [] in
  let gprofile =
    {
      profile with
      external_schema =
        (fun c ->
          refs := c :: !refs;
          Some (placeholder ^ c));
    }
  in
  let runs =
    List.map
      (fun (group, m) ->
        refs := [];
        let entries, ops, _ =
          run ~strip_area ~profile:gprofile ~spec ~group ~prefix:"" ()
        in
        let local = Hashtbl.create 64 in
        List.iter (fun (e : entry) -> Hashtbl.replace local e.mname e) entries;
        let seen = Hashtbl.create 64 and sent = ref [] in
        let rec visit m =
          if not (Hashtbl.mem seen m) then (
            Hashtbl.add seen m ();
            if is_placeholder m then sent := schema_of m :: !sent
            else
              Option.iter
                (fun e -> List.iter visit (deps e))
                (Hashtbl.find_opt local m))
        in
        List.iter visit (body_modules ops);
        (* The schemas merge-patch bodies reach (see Normalise.patches),
           directly or through definitions of the group. *)
        ignore
          (patches
             ~external_:(fun m ->
               if is_placeholder m then
                 patch_roots := schema_of m :: !patch_roots;
               false)
             entries
             (Normalise.patch_roots ops));
        {
          Shared.name = group;
          module_name = m;
          roots = List.sort_uniq compare !refs;
          sent = !sent;
        })
      named
  in
  (* The extra schemas, as groups without operations, for the units'
     names. *)
  let components =
    match Option.bind (member "components" spec) (member "schemas") with
    | Some (`Assoc l) -> l
    | _ -> []
  in
  let extra =
    List.map
      (fun (name, roots) ->
        List.iter
          (fun c ->
            if not (List.mem_assoc c components) then
              failwith ("Library.generate: no schema " ^ c))
          roots;
        { Shared.name; module_name = module_name name; roots; sent = [] })
      extra
  in
  (* The schemas, once, in the specification's order. *)
  let reached = Hashtbl.create 1024 in
  List.iter
    (fun (g : Shared.group) ->
      List.iter (fun c -> Hashtbl.replace reached c ()) g.roots)
    (runs @ extra);
  let names =
    match Option.bind (member "components" spec) (member "schemas") with
    | Some (`Assoc l) -> List.filter (Hashtbl.mem reached) (List.map fst l)
    | _ -> []
  in
  let shared =
    Shared.plan ~chunk ~strip_area
      ~patch_roots:(List.sort_uniq compare !patch_roots)
      ~profile ~spec ~used:!used ~names (runs @ extra)
  in
  (* The units. *)
  List.iter
    (fun (u, mli, ml) ->
      let f = String.lowercase_ascii u in
      write (f ^ ".mli") mli;
      write (f ^ ".ml") ml)
    (Shared.emit_units ~profile ~libmod
       ~header:(fun _ ->
         Printf.sprintf "Part of the schemas of %s: see {!%s}." profile.api
           libmod)
       shared);
  (* The groups. *)
  let enums =
    List.filter
      (fun (e : entry) ->
        match e.def with Enum _ | Int_enum _ -> true | _ -> false)
      shared.entries
  in
  let total_ops = ref 0 and all_skipped = ref [] in
  List.iter
    (fun (g : Shared.group) ->
      (* An alias for each schema the group uses, directly or not (as when
         it had its own copies), by which the group refers to them; its own
         definitions are named again, so as not to take those names. *)
      let aliases =
        List.map (fun m -> (m, shared.path m)) (shared.reached g.roots)
      in
      let gentries, ops, skipped =
        run ~reserved:(List.map fst aliases) ~strip_area ~profile:gprofile ~spec
          ~group:g.name ~prefix:"" ()
      in
      let aliases_tbl = Hashtbl.create 256 in
      List.iter (fun (m, _) -> Hashtbl.replace aliases_tbl m ()) aliases;
      let name m = if Hashtbl.mem aliases_tbl m then m else shared.path m in
      let resolve m =
        if is_placeholder m then name (shared.module_of (schema_of m)) else m
      in
      let gentries = List.map (map_entry resolve) gentries
      and ops = List.map (map_op resolve) ops in
      let externals =
        List.map (fun (e : entry) -> { e with mname = name e.mname }) enums
      in
      let mli, ml =
        Emit.generate ~aliases ~externals ~patches:shared.patched
          ~read_only:shared.read_only ~profile ~title:g.name ~group:g.name
          (gentries, ops, skipped)
      in
      let f = String.lowercase_ascii g.module_name in
      write (f ^ ".mli") mli;
      write (f ^ ".ml") ml;
      total_ops := !total_ops + List.length ops;
      all_skipped := List.map (fun s -> (f, s)) skipped @ !all_skipped)
    runs;
  let mli, ml = Api_emit.generate ~profile ~spec ~library:lib in
  write "api.mli" mli;
  write "api.ml" ml;
  (* The main module. *)
  write (lib ^ ".ml")
    (Printf.sprintf
       "(* Generated by %s; do not edit. *)\n\n\
        (** Bindings for %s, generated from %s.\n\n\
       \    {1 Groups}\n\n\
       \    The operations, one module per group. *)\n\n\
        module Api = Api\n\
        (** The API, for the runners: its base URL, credentials and settings. \
        *)\n\n\
        %s(** {1 Schemas}\n\n\
       \    The types of the specification's schemas (and those they define\n\
       \    inline), which the groups share. *)\n\n\
        %s"
       profile.generator profile.api profile.spec
       (String.concat ""
          (List.map
             (* Without a doc comment: odoc lists the group with the first
                paragraph of its module's preamble. *)
             (fun (_, m) -> Printf.sprintf "module %s = %s\n\n" m m)
             named))
       (String.concat ""
          (List.map
             (fun (e : entry) ->
               Printf.sprintf "module %s = %s\n" (shared.top e.mname)
                 (shared.path e.mname))
             shared.entries)));
  let modules =
    (lib :: "api" :: List.map (fun (_, m) -> String.lowercase_ascii m) named)
    @ List.map (fun (u, _) -> String.lowercase_ascii u) shared.units
  in
  write "dune"
    (Printf.sprintf
       "(library\n\
       \ (name %s)%s\n\
       \ (modules %s)\n\
       \ (libraries %s jsont ptime)\n\
       \ (flags (:standard -w -a)))\n"
       lib
       (match public_name with
       | Some p -> "\n (public_name " ^ p ^ ")"
       | None -> "")
       (String.concat " " modules)
       (String.concat " "
          ((profile.runtime_library :: profile.libraries)
          @ [ "openapi-runtime.runner" ])));
  {
    files = List.rev !files;
    groups = List.length groups;
    operations = !total_ops;
    skipped = List.rev !all_skipped;
    schemas = List.length shared.entries;
    units = List.length shared.units;
    schema_module =
      (fun c ->
        match shared.module_of c with
        | m -> Some (shared.top m)
        | exception (Failure _ | Not_found) -> None);
  }
