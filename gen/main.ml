(* openapi-gen [OPTIONS] [--chunk N] PROFILE SPEC OUTDIR LIBRARY
   openapi-gen [OPTIONS] --group PROFILE SPEC GROUP MODULE OUTDIR
   openapi-gen [OPTIONS] --api PROFILE SPEC LIBRARY OUTDIR
   OPTIONS: [--overrides FILE] [--int64] [--merge-patch]

   Bindings for an OpenAPI specification (3.0 or 3.1): one module per
   group of operations (from tags or paths, see Profile), the schemas they
   share (in units of at most N schemas, default 100: see [library]), Api
   (see Api_emit) and the main module, in one library; with --group, the
   module of one group, with its own copy of the schemas it uses; with
   --api, the Api module of library LIBRARY. PROFILE is default,
   anthropic, github or stripe; overrides (see Overrides) are corrections
   to the specification. With --int64, integers without a format saying
   otherwise are int64s whatever the profile (Profile.integer): for
   js_of_ocaml (32-bit ints) and wasm_of_ocaml (31-bit ones). With
   --merge-patch, the JSON bodies of all PATCH operations are merge patches
   (RFC 7396), besides those the profile selects (Profile.merge_patch:
   by default, a body that can be application/merge-patch+json). *)

open Openapi_gen

let rec mkdir_p d =
  if not (Sys.file_exists d) then (
    mkdir_p (Filename.dirname d);
    Sys.mkdir d 0o755)

let write outdir f s =
  mkdir_p outdir;
  Out_channel.with_open_bin (Filename.concat outdir f) (fun oc -> output_string oc s)

let profile_of_name name =
  match Profile.of_name name with
  | Some p -> p
  | None ->
      prerr_endline ("unknown profile: " ^ name);
      exit 2

let load ?overrides spec =
  let spec = Yojson.Safe.from_file spec in
  let spec = match overrides with Some file -> Overrides.apply ~file spec | None -> spec in
  Alternatives.lists (Openapi31.apply spec)

(* Component names are kept whole (deleted_customer, BashTool_20250124):
   the area prefix that Normalise strips by default is Cloudflare's
   (dns-records_), which none of these profiles' specifications have. *)
let strip_area = false

let group ~profile spec group modname outdir =
  let ir = Normalise.run ~strip_area ~profile ~spec ~group ~prefix:"" () in
  let mli, ml = Emit.generate ~profile ~title:group ~group ir in
  write outdir (modname ^ ".mli") mli;
  write outdir (modname ^ ".ml") ml

let api ~profile spec outdir lib =
  let mli, ml = Api_emit.generate ~profile ~spec ~library:lib in
  write outdir "api.mli" mli;
  write outdir "api.ml" ml

(* The library mode: the groups' modules, Api, the units of shared
   schemas (see Shared) and the main module. Each group keeps an alias for
   each schema it uses, directly or not, as when it had its own copies
   (Github_api.Issues.Issue). *)
let chunk = ref 100

let library ~(profile : Profile.t) spec outdir lib =
  let open Normalise in
  let groups = Hashtbl.create 64 in
  (match member "paths" spec with
  | Some (`Assoc paths) ->
      List.iter
        (fun (path, item) ->
          List.iter
            (fun m -> match Option.bind (member m item) (profile.group ~path) with Some g -> Hashtbl.replace groups g () | None -> ())
            methods)
        paths
  | _ -> ());
  let groups = List.sort compare (Hashtbl.fold (fun g () acc -> g :: acc) groups []) in
  let libmod = String.capitalize_ascii lib in
  (* A module named like the library is its main module. *)
  let used = ref [ "Api"; libmod ] in
  let fresh base =
    let m = uniq !used base in
    used := m :: !used;
    m
  in
  let named = List.map (fun group -> (group, fresh (module_name group))) groups in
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
        let entries, ops, _ = run ~strip_area ~profile:gprofile ~spec ~group ~prefix:"" () in
        let local = Hashtbl.create 64 in
        List.iter (fun (e : entry) -> Hashtbl.replace local e.mname e) entries;
        let seen = Hashtbl.create 64 and sent = ref [] in
        let rec visit m =
          if not (Hashtbl.mem seen m) then (
            Hashtbl.add seen m ();
            if is_placeholder m then sent := schema_of m :: !sent
            else Option.iter (fun e -> List.iter visit (deps e)) (Hashtbl.find_opt local m))
        in
        List.iter visit (body_modules ops);
        (* The schemas merge-patch bodies reach (see Normalise.patches),
           directly or through definitions of the group. *)
        ignore
          (patches
             ~external_:(fun m ->
               if is_placeholder m then patch_roots := schema_of m :: !patch_roots;
               false)
             entries (Normalise.patch_roots ops));
        { Shared.name = group; module_name = m; roots = List.sort_uniq compare !refs; sent = !sent })
      named
  in
  (* The schemas, once, in the specification's order. *)
  let reached = Hashtbl.create 1024 in
  List.iter (fun (g : Shared.group) -> List.iter (fun c -> Hashtbl.replace reached c ()) g.roots) runs;
  let names =
    match Option.bind (member "components" spec) (member "schemas") with
    | Some (`Assoc l) -> List.filter (Hashtbl.mem reached) (List.map fst l)
    | _ -> []
  in
  let shared =
    Shared.plan ~chunk:!chunk ~strip_area ~patch_roots:(List.sort_uniq compare !patch_roots) ~profile ~spec ~used:!used
      ~names runs
  in
  (* The units. *)
  List.iter
    (fun (u, mli, ml) ->
      let f = String.lowercase_ascii u in
      write outdir (f ^ ".mli") mli;
      write outdir (f ^ ".ml") ml)
    (Shared.emit_units ~profile ~libmod
       ~header:(fun _ ->
         Printf.sprintf "Part of the schemas of %s: see {!%s}.\n\n    Generated by [%s] from %s; do not edit." profile.api
           libmod profile.generator profile.spec)
       shared);
  (* The groups. *)
  let enums = List.filter (fun (e : entry) -> match e.def with Enum _ -> true | _ -> false) shared.entries in
  let total_ops = ref 0 and total_skipped = ref 0 in
  List.iter
    (fun (g : Shared.group) ->
      (* An alias for each schema the group uses, directly or not (as when
         it had its own copies), by which the group refers to them; its own
         definitions are named again, so as not to take those names. *)
      let aliases = List.map (fun m -> (m, shared.path m)) (shared.reached g.roots) in
      let gentries, ops, skipped =
        run ~reserved:(List.map fst aliases) ~strip_area ~profile:gprofile ~spec ~group:g.name ~prefix:"" ()
      in
      let aliases_tbl = Hashtbl.create 256 in
      List.iter (fun (m, _) -> Hashtbl.replace aliases_tbl m ()) aliases;
      let name m = if Hashtbl.mem aliases_tbl m then m else shared.path m in
      let resolve m = if is_placeholder m then name (shared.module_of (schema_of m)) else m in
      let gentries = List.map (map_entry resolve) gentries and ops = List.map (map_op resolve) ops in
      let externals = List.map (fun (e : entry) -> { e with mname = name e.mname }) enums in
      let mli, ml =
        Emit.generate ~aliases ~externals ~patches:shared.patched ~read_only:shared.read_only ~profile ~title:g.name ~group:g.name
          (gentries, ops, skipped)
      in
      let f = String.lowercase_ascii g.module_name in
      write outdir (f ^ ".mli") mli;
      write outdir (f ^ ".ml") ml;
      total_ops := !total_ops + List.length ops;
      total_skipped := !total_skipped + List.length skipped;
      List.iter (fun s -> Printf.printf "  skipped %s.%s (%s %s): %s\n" f s.sk_fn s.sk_meth s.sk_path s.reason) skipped)
    runs;
  api ~profile spec outdir lib;
  (* The main module. *)
  write outdir (lib ^ ".ml")
    (Printf.sprintf
       "(** Bindings for %s, generated by [%s] from %s; do not edit.\n\n\
       \    {1 Groups}\n\n\
       \    The operations, one module per group. *)\n\n\
        module Api = Api\n\
        (** The API, for the runners: its base URL, credentials and settings. *)\n\n\
        %s(** {1 Schemas}\n\n\
       \    The types of the specification's schemas (and those they define\n\
       \    inline), which the groups share. *)\n\n\
        %s"
       profile.api profile.generator profile.spec
       (String.concat ""
          (List.map
             (fun (group, m) ->
               (* The group's name is text: a code span, in a comment if
                  the lexer allows, else an attribute. *)
               let doc = "Group " ^ Markdown_odoc.code_span group ^ "." in
               if Markdown_odoc.comment_safe doc then Printf.sprintf "module %s = %s\n(** %s *)\n\n" m m doc
               else Printf.sprintf "module %s = %s\n[@@ocaml.doc %S]\n\n" m m doc)
             named))
       (String.concat ""
          (List.map (fun (e : entry) -> Printf.sprintf "module %s = %s\n" (shared.top e.mname) (shared.path e.mname)) shared.entries)));
  let modules =
    lib :: "api" :: List.map (fun (_, m) -> String.lowercase_ascii m) named @ List.map (fun (u, _) -> String.lowercase_ascii u) shared.units
  in
  write outdir "dune"
    (Printf.sprintf "(library\n (name %s)\n (modules %s)\n (libraries %s jsont ptime)\n (flags (:standard -w -a)))\n" lib
       (String.concat " " modules) (String.concat " " ((profile.runtime_library :: profile.libraries) @ [ "openapi-runtime.runner" ])));
  Printf.printf "%d groups, %d operations (%d skipped), %d schemas in %d units\n" (List.length groups) !total_ops
    !total_skipped (List.length shared.entries) (List.length shared.units)

let usage () =
  prerr_endline
    "usage: openapi-gen [OPTIONS] [--chunk N] PROFILE SPEC OUTDIR LIBRARY\n\
    \       openapi-gen [OPTIONS] --group PROFILE SPEC GROUP MODULE OUTDIR\n\
    \       openapi-gen [OPTIONS] --api PROFILE SPEC LIBRARY OUTDIR\n\
    \       OPTIONS: [--overrides FILE] [--int64] [--merge-patch]";
  exit 2

let () =
  let overrides = ref None and int64 = ref false and merge_patch = ref false in
  let rec options = function
    | "--overrides" :: file :: rest ->
        overrides := Some file;
        options rest
    | "--chunk" :: n :: rest ->
        (match int_of_string_opt n with
        | Some n when n >= 1 -> chunk := n
        | _ ->
            prerr_endline ("--chunk: not a positive number of schemas: " ^ n);
            exit 2);
        options rest
    | "--int64" :: rest ->
        int64 := true;
        options rest
    | "--merge-patch" :: rest ->
        merge_patch := true;
        options rest
    | args -> args
  in
  let args = options (List.tl (Array.to_list Sys.argv)) in
  let overrides = !overrides in
  let profile_of_name name =
    let p = profile_of_name name in
    let p = if !int64 then { p with integer = `Int64 } else p in
    if !merge_patch then { p with merge_patch = (fun o -> o.meth = "patch" || p.merge_patch o) } else p
  in
  match args with
  | [ "--group"; profile; spec; g; modname; outdir ] ->
      group ~profile:(profile_of_name profile) (load ?overrides spec) g modname outdir
  | [ "--api"; profile; spec; lib; outdir ] -> api ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | [ profile; spec; outdir; lib ] when profile <> "" && profile.[0] <> '-' ->
      library ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | _ -> usage ()
