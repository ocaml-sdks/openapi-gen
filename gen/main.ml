(* openapi-gen [OPTIONS] [--chunk N] PROFILE SPEC OUTDIR LIBRARY
   openapi-gen [OPTIONS] --group PROFILE SPEC GROUP MODULE OUTDIR
   openapi-gen [OPTIONS] --api PROFILE SPEC LIBRARY OUTDIR
   OPTIONS: [--overrides FILE] [--int64] [--merge-patch]

   Bindings for an OpenAPI specification (3.0 or 3.1, in JSON, or in YAML
   if SPEC ends in .yaml or .yml): one module per
   group of operations (from tags or paths, see Profile), the schemas they
   share (in units of at most N schemas, default 100: see [library]), Api
   (see Api_emit) and the main module, in one library; with --group, the
   module of one group, with its own copy of the schemas it uses; with
   --api, the Api module of library LIBRARY. PROFILE is default,
   or stripe; overrides (see Overrides) are corrections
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
  Out_channel.with_open_bin (Filename.concat outdir f) (fun oc ->
      output_string oc s)

let profile_of_name name =
  match Profile.of_name name with
  | Some p -> p
  | None ->
      prerr_endline ("unknown profile: " ^ name);
      exit 2

let load ?overrides spec = Library.prepare ?overrides (Library.read_spec spec)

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

(* The library mode (see Library). *)
let chunk = ref 100

let library ~profile spec outdir lib =
  let r =
    Library.generate ~chunk:!chunk ~strip_area ~profile ~spec ~library:lib ()
  in
  List.iter (fun (f, s) -> write outdir f s) r.files;
  List.iter
    (fun (f, (s : Normalise.skipped)) ->
      Printf.printf "  skipped %s.%s (%s %s): %s\n" f s.sk_fn s.sk_meth
        s.sk_path s.reason)
    r.skipped;
  Printf.printf
    "%d groups, %d operations (%d skipped), %d schemas in %d units\n" r.groups
    r.operations (List.length r.skipped) r.schemas r.units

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
    if !merge_patch then
      { p with merge_patch = (fun o -> o.meth = "patch" || p.merge_patch o) }
    else p
  in
  match args with
  | [ "--group"; profile; spec; g; modname; outdir ] ->
      group ~profile:(profile_of_name profile) (load ?overrides spec) g modname
        outdir
  | [ "--api"; profile; spec; lib; outdir ] ->
      api ~profile:(profile_of_name profile) (load ?overrides spec) outdir lib
  | [ profile; spec; outdir; lib ] when profile <> "" && profile.[0] <> '-' ->
      library ~profile:(profile_of_name profile) (load ?overrides spec) outdir
        lib
  | _ -> usage ()
