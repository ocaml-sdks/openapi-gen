(* openapi-gen [--overrides FILE] PROFILE SPEC OUTDIR LIBRARY
   openapi-gen [--overrides FILE] --group PROFILE SPEC GROUP MODULE OUTDIR
   openapi-gen [--overrides FILE] --api PROFILE SPEC LIBRARY OUTDIR

   Bindings for an OpenAPI specification (3.0 or 3.1): one module per
   group of operations (from tags or paths, see Profile), and Api (see
   Api_emit), in one library; with --group, the module of one group; with
   --api, the Api module of library LIBRARY. PROFILE is default,
   anthropic, github or stripe; overrides (see Overrides) are corrections to the
   specification. *)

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
  let used = ref [ "Api" ] and total_ops = ref 0 and total_skipped = ref 0 in
  let modules =
    List.map
      (fun group ->
        (* A module named like the library would be its interface, hiding
           the others. *)
        let modname = String.lowercase_ascii (uniq (String.capitalize_ascii lib :: !used) (module_name group)) in
        used := String.capitalize_ascii modname :: !used;
        let ((_, ops, skipped) as ir) = run ~profile ~spec ~group ~prefix:"" () in
        let mli, ml = Emit.generate ~profile ~title:group ~group ir in
        write outdir (modname ^ ".mli") mli;
        write outdir (modname ^ ".ml") ml;
        total_ops := !total_ops + List.length ops;
        total_skipped := !total_skipped + List.length skipped;
        List.iter (fun s -> Printf.printf "  skipped %s.%s (%s %s): %s\n" modname s.sk_fn s.sk_meth s.sk_path s.reason) skipped;
        modname)
      groups
  in
  api ~profile spec outdir lib;
  let modules = "api" :: modules in
  write outdir "dune"
    (Printf.sprintf "(library\n (name %s)\n (modules %s)\n (libraries %s jsont)\n (flags (:standard -w -a)))\n" lib
       (String.concat " " modules) profile.runtime_library);
  Printf.printf "%d groups, %d operations (%d skipped)\n" (List.length groups) !total_ops !total_skipped

let usage () =
  prerr_endline
    "usage: openapi-gen [--overrides FILE] PROFILE SPEC OUTDIR LIBRARY\n\
    \       openapi-gen [--overrides FILE] --group PROFILE SPEC GROUP MODULE OUTDIR\n\
    \       openapi-gen [--overrides FILE] --api PROFILE SPEC LIBRARY OUTDIR";
  exit 2

let () =
  let overrides, args =
    match List.tl (Array.to_list Sys.argv) with "--overrides" :: file :: rest -> (Some file, rest) | args -> (None, args)
  in
  match args with
  | [ "--group"; profile; spec; g; modname; outdir ] ->
      group ~profile:(profile_of_name profile) (load ?overrides spec) g modname outdir
  | [ "--api"; profile; spec; lib; outdir ] -> api ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | [ profile; spec; outdir; lib ] when profile <> "" && profile.[0] <> '-' ->
      library ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | _ -> usage ()
