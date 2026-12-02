(* openapi-gen [--overrides FILE] [--int64] [--chunk N] PROFILE SPEC OUTDIR LIBRARY
   openapi-gen [--overrides FILE] [--int64] --group PROFILE SPEC GROUP MODULE OUTDIR
   openapi-gen [--overrides FILE] [--int64] --api PROFILE SPEC LIBRARY OUTDIR

   Bindings for an OpenAPI specification (3.0 or 3.1): one module per
   group of operations (from tags or paths, see Profile), the schemas they
   share (in units of at most N schemas, default 100: see [library]), Api
   (see Api_emit) and the main module, in one library; with --group, the
   module of one group, with its own copy of the schemas it uses; with
   --api, the Api module of library LIBRARY. PROFILE is default,
   anthropic, github or stripe; overrides (see Overrides) are corrections
   to the specification. With --int64, integers without a format saying
   otherwise are int64s whatever the profile (Profile.integer): for
   js_of_ocaml (32-bit ints) and wasm_of_ocaml (31-bit ones). *)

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

let group ~profile spec group modname outdir =
  let ir = Normalise.run ~profile ~spec ~group ~prefix:"" () in
  let mli, ml = Emit.generate ~profile ~title:group ~group ir in
  write outdir (modname ^ ".mli") mli;
  write outdir (modname ^ ".ml") ml

let api ~profile spec outdir lib =
  let mli, ml = Api_emit.generate ~profile ~spec ~library:lib in
  write outdir "api.mli" mli;
  write outdir "api.ml" ml

(* The library mode: the groups' modules, Api, the units of shared
   schemas and the main module.

   The component schemas the operations use are defined once, in units of
   at most [chunk] schemas (Schemas_customers, Schemas_1a2b3c4d...), which
   the groups refer to (Profile.external_schema), each group keeping an
   alias for each schema it uses, directly or not, as when it had its own
   copies (Github_api.Issues.Issue).
   The units group the schemas by the set of groups using them (directly or
   not), so that a program links the schemas of the groups it uses and no
   others: a unit is named after its group if one uses it, else after a
   digest of their names (stable when other groups are added), and cut in
   dependency order, keeping mutually recursive schemas together. The main
   module (the library's name) has the groups, Api and an alias for each
   schema (Stripe_api.Customer, or Customers_schema when named like a
   group), where odoc shows it ([@canonical]).

   Not one unit for all schemas: with OCaml 5.4, a reference into a
   submodule of a unit costs typing time quadratic in its number of
   submodules. Not one unit each: a compiler run has a fixed cost (about
   0.15 s), three per unit. *)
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
  let refs = ref [] in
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
        let entries, ops, _ = run ~profile:gprofile ~spec ~group ~prefix:"" () in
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
        (group, m, List.sort_uniq compare !refs, !sent))
      named
  in
  (* The schemas, once, in the specification's order. *)
  let reached = Hashtbl.create 1024 in
  List.iter (fun (_, _, roots, _) -> List.iter (fun c -> Hashtbl.replace reached c ()) roots) runs;
  let names =
    match Option.bind (member "components" spec) (member "schemas") with
    | Some (`Assoc l) -> List.filter (Hashtbl.mem reached) (List.map fst l)
    | _ -> []
  in
  let entries, modules = schemas ~profile ~spec ~prefix:"" names in
  let module_of = Hashtbl.create 1024 in
  List.iter (fun (c, m) -> Hashtbl.replace module_of c m) modules;
  let module_of c =
    match Hashtbl.find_opt module_of c with Some m -> m | None -> failwith ("schema without a module: " ^ c)
  in
  let entries = mark_sent entries (List.concat_map (fun (_, _, _, sent) -> List.map module_of sent) runs) in
  (* Each schema's class: the groups using it, directly or not. *)
  let deps_of = Hashtbl.create 1024 in
  List.iter (fun (e : entry) -> Hashtbl.replace deps_of e.mname (deps e)) entries;
  let users = Hashtbl.create 1024 in
  List.iteri
    (fun i (_, _, roots, _) ->
      let rec visit m =
        let l = Option.value ~default:[] (Hashtbl.find_opt users m) in
        if not (List.mem i l) then (
          Hashtbl.replace users m (i :: l);
          List.iter visit (Option.value ~default:[] (Hashtbl.find_opt deps_of m)))
      in
      List.iter (fun c -> visit (module_of c)) roots)
    runs;
  let class_of (e : entry) = List.sort compare (Option.value ~default:[] (Hashtbl.find_opt users e.mname)) in
  let group_modules = Array.of_list (List.map snd named) and group_names = Array.of_list groups in
  let class_name = function
    | [ i ] -> "Schemas_" ^ String.lowercase_ascii group_modules.(i)
    | l ->
        "Schemas_"
        ^ String.sub (Digest.to_hex (Digest.string (String.concat "\n" (List.map (fun i -> group_names.(i)) l)))) 0 8
  in
  (* The units: each class's schemas, cut every [chunk], not within a group
     of mutually recursive ones. *)
  let cut es =
    let rec go acc cur n = function
      | [] -> List.rev (if cur = [] then acc else List.rev cur :: acc)
      | (e : entry) :: rest ->
          let cut = n >= !chunk && match e.recursive with [] -> true | first :: _ -> first = e.mname in
          if cut then go (List.rev cur :: acc) [ e ] 1 rest else go acc (e :: cur) (n + 1) rest
    in
    go [] [] 0 es
  in
  let classes = List.fold_left (fun acc e -> let c = class_of e in if List.mem c acc then acc else c :: acc) [] entries in
  let units =
    List.concat_map
      (fun c ->
        let base = class_name c in
        List.mapi
          (fun i es -> (fresh (if i = 0 then base else Printf.sprintf "%s_%d" base (i + 1)), es))
          (cut (List.filter (fun e -> class_of e = c) entries)))
      (List.rev classes)
  in
  let home = Hashtbl.create 1024 in
  List.iter (fun (u, es) -> List.iter (fun (e : entry) -> Hashtbl.replace home e.mname u) es) units;
  let path m = Hashtbl.find home m ^ "." ^ m in
  (* The schemas' names in the main module. *)
  let top = Hashtbl.create 1024 in
  let taken = ref (List.map (fun (e : entry) -> e.mname) entries @ !used) in
  List.iter
    (fun (e : entry) ->
      let t =
        if List.mem e.mname !used then (
          let t = uniq !taken (e.mname ^ "_schema") in
          taken := t :: !taken;
          t)
        else e.mname
      in
      Hashtbl.replace top e.mname t)
    entries;
  (* The units. *)
  Emit.rt := profile.runtime;
  (Emit.canonical := fun m -> Option.map (fun t -> libmod ^ "." ^ t) (Hashtbl.find_opt top m));
  let fallback = Emit.fallback_docs entries [] in
  List.iter
    (fun (u, es) ->
      let qualify m = match Hashtbl.find_opt home m with Some u' when u' <> u -> u' ^ "." ^ m | _ -> m in
      let mli = Buffer.create 65536 and ml = Buffer.create 65536 in
      Emit.emit_entries ~fallback mli ml (List.map (map_entry qualify) es);
      let f = String.lowercase_ascii u in
      write outdir (f ^ ".mli")
        (Printf.sprintf "(** Part of the schemas of %s: see {!%s}.\n\n    Generated by [%s] from %s; do not edit. *)\n\n%s"
           profile.api libmod profile.generator profile.spec (Buffer.contents mli));
      write outdir (f ^ ".ml")
        (Printf.sprintf "(* Generated by %s; do not edit. *)\n\n[@@@warning \"-30\"]\n\n%s" profile.generator (Buffer.contents ml)))
    units;
  Emit.canonical := (fun _ -> None);
  (* The groups. *)
  let enums = List.filter (fun (e : entry) -> match e.def with Enum _ -> true | _ -> false) entries in
  let total_ops = ref 0 and total_skipped = ref 0 in
  List.iter
    (fun (group, modname, roots, _) ->
      (* An alias for each schema the group uses, directly or not (as when
         it had its own copies), by which the group refers to them; its own
         definitions are named again, so as not to take those names. *)
      let reached = Hashtbl.create 256 in
      let rec visit m =
        if not (Hashtbl.mem reached m) then (
          Hashtbl.add reached m ();
          List.iter visit (Option.value ~default:[] (Hashtbl.find_opt deps_of m)))
      in
      List.iter (fun c -> visit (module_of c)) roots;
      let aliases = List.sort compare (Hashtbl.fold (fun m () acc -> (m, path m) :: acc) reached []) in
      let gentries, ops, skipped =
        run ~reserved:(List.map fst aliases) ~profile:gprofile ~spec ~group ~prefix:"" ()
      in
      let aliases_tbl = Hashtbl.create 256 in
      List.iter (fun (m, _) -> Hashtbl.replace aliases_tbl m ()) aliases;
      let name m = if Hashtbl.mem aliases_tbl m then m else path m in
      let resolve m = if is_placeholder m then name (module_of (schema_of m)) else m in
      let gentries = List.map (map_entry resolve) gentries and ops = List.map (map_op resolve) ops in
      let externals = List.map (fun (e : entry) -> { e with mname = name e.mname }) enums in
      let mli, ml = Emit.generate ~aliases ~externals ~profile ~title:group ~group (gentries, ops, skipped) in
      let f = String.lowercase_ascii modname in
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
          (List.map (fun (group, m) -> Printf.sprintf "module %s = %s\n(** Group [%s]. *)\n\n" m m group) named))
       (String.concat ""
          (List.map (fun (e : entry) -> Printf.sprintf "module %s = %s\n" (Hashtbl.find top e.mname) (path e.mname)) entries)));
  let modules =
    lib :: "api" :: List.map (fun (_, m) -> String.lowercase_ascii m) named @ List.map (fun (u, _) -> String.lowercase_ascii u) units
  in
  write outdir "dune"
    (Printf.sprintf "(library\n (name %s)\n (modules %s)\n (libraries %s jsont ptime)\n (flags (:standard -w -a)))\n" lib
       (String.concat " " modules) profile.runtime_library);
  Printf.printf "%d groups, %d operations (%d skipped), %d schemas in %d units\n" (List.length groups) !total_ops
    !total_skipped (List.length entries) (List.length units)

let usage () =
  prerr_endline
    "usage: openapi-gen [--overrides FILE] [--int64] [--chunk N] PROFILE SPEC OUTDIR LIBRARY\n\
    \       openapi-gen [--overrides FILE] [--int64] --group PROFILE SPEC GROUP MODULE OUTDIR\n\
    \       openapi-gen [--overrides FILE] [--int64] --api PROFILE SPEC LIBRARY OUTDIR";
  exit 2

let () =
  let overrides = ref None and int64 = ref false in
  let rec options = function
    | "--overrides" :: file :: rest ->
        overrides := Some file;
        options rest
    | "--chunk" :: n :: rest ->
        chunk := int_of_string n;
        options rest
    | "--int64" :: rest ->
        int64 := true;
        options rest
    | args -> args
  in
  let args = options (List.tl (Array.to_list Sys.argv)) in
  let overrides = !overrides in
  let profile_of_name name =
    let p = profile_of_name name in
    if !int64 then { p with integer = `Int64 } else p
  in
  match args with
  | [ "--group"; profile; spec; g; modname; outdir ] ->
      group ~profile:(profile_of_name profile) (load ?overrides spec) g modname outdir
  | [ "--api"; profile; spec; lib; outdir ] -> api ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | [ profile; spec; outdir; lib ] when profile <> "" && profile.[0] <> '-' ->
      library ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | _ -> usage ()
