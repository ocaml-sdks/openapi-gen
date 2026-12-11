(** Schemas shared by the groups of a library (openapi-gen's library mode,
   and other front ends: gcloud's), generated once in units.

   The component schemas are defined in units of at most [chunk] schemas
   (Schemas_customers, Schemas_1a2b3c4d...), which the groups refer to
   ([Profile.external_schema], with [path]). The units group the schemas by
   the set of groups using them (directly or not), so that a program links
   the schemas of the groups it uses and no others: a unit is named after
   its group if one uses it, else after a digest of their sorted names (stable
   when other groups are added), and cut in dependency order, keeping
   mutually recursive schemas together. A library's main module has an
   alias for each schema ([top]: Stripe_api.Customer, or Customers_schema
   when named like a group), where odoc shows it ([@canonical]).

   Not one unit for all schemas: with OCaml 5.4, a reference into a
   submodule of a unit costs typing time quadratic in its number of
   submodules. Not one unit each: a compiler run has a fixed cost (about
   0.15 s), three per unit. *)

open Normalise

type group = {
  name : string;  (** the group's name (unit names by digest) *)
  module_name : string;  (** its module (units named after it) *)
  roots : string list;
      (** the component schemas it uses (those inlined are ignored) *)
  sent : string list;
      (** the component schemas it sends in requests, directly or not *)
}

type t = {
  entries : entry list;
      (** the schemas, those sent in requests marked ([mark_sent]) *)
  units : (string * entry list) list;  (** the units and their schemas *)
  module_of : string -> string;
      (** a component schema's module (raises [Failure] for one inlined
          where it is used: a map, an alias of a scalar) *)
  path : string -> string;  (** a schema's module, qualified by its unit *)
  top : string -> string;  (** a schema's name in the main module *)
  reached : string list -> string list;
      (** the schemas reachable from these components (modules) *)
  used : string list;
      (** the names given: the units', with those of [plan]'s [used] *)
  patched : string -> bool;
      (** whether a schema's module (named alone, or by its [path]) has
          merge-patch items: those reached from [plan]'s [patch_roots]
          ([Normalise.patches]); for [Emit.generate ~patches] *)
  read_only : string -> string list list;
      (** the read-only paths of such a module (named alone, or by its
          [path]), what its [patch_of] leaves out ([Normalise.read_only]);
          for [Emit.generate ~read_only] *)
}

(* [strip_area]: as [Normalise.run]'s. [patch_roots]: the component
   schemas that are the bodies of merge-patch operations
   ([Profile.merge_patch]), directly or through definitions of a group
   (main.ml's library mode). *)
let plan ?(chunk = 100) ?strip_area ?(patch_roots = []) ~(profile : Profile.t)
    ~spec ~used ~names groups =
  if chunk < 1 then invalid_arg "Shared.plan: chunk < 1";
  let used = ref used in
  let fresh base =
    let m = uniq !used base in
    used := m :: !used;
    m
  in
  let entries, modules = schemas ?strip_area ~profile ~spec ~prefix:"" names in
  let module_of = Hashtbl.create 1024 in
  List.iter (fun (c, m) -> Hashtbl.replace module_of c m) modules;
  (* A schema without a module of its own (a map of strings, an alias of a
     scalar) is inlined where it is used: no unit has it. *)
  let modules_of l = List.filter_map (Hashtbl.find_opt module_of) l in
  let module_of c =
    match Hashtbl.find_opt module_of c with
    | Some m -> m
    | None -> failwith ("schema without a module: " ^ c)
  in
  let entries =
    mark_sent entries (List.concat_map (fun g -> modules_of g.sent) groups)
  in
  let patched = Hashtbl.create 64 in
  List.iter
    (fun m -> Hashtbl.replace patched m ())
    (patches entries (modules_of patch_roots));
  (* Each schema's class: the groups using it, directly or not. *)
  let deps_of = Hashtbl.create 1024 in
  List.iter
    (fun (e : entry) -> Hashtbl.replace deps_of e.mname (deps e))
    entries;
  let deps m = Option.value ~default:[] (Hashtbl.find_opt deps_of m) in
  let users = Hashtbl.create 1024 in
  List.iteri
    (fun i g ->
      let rec visit m =
        let l = Option.value ~default:[] (Hashtbl.find_opt users m) in
        if not (List.mem i l) then (
          Hashtbl.replace users m (i :: l);
          List.iter visit (deps m))
      in
      List.iter visit (modules_of g.roots))
    groups;
  let class_of (e : entry) =
    List.sort compare
      (Option.value ~default:[] (Hashtbl.find_opt users e.mname))
  in
  let groups = Array.of_list groups in
  let class_name = function
    | [] -> "Schemas_unused"
    | [ i ] -> "Schemas_" ^ String.lowercase_ascii groups.(i).module_name
    | l ->
        "Schemas_"
        ^ String.sub
            (Digest.to_hex
               (Digest.string
                  (String.concat "\n"
                     (List.sort compare (List.map (fun i -> groups.(i).name) l)))))
            0 8
  in
  (* The units: each class's schemas, cut every [chunk], not within a group
     of mutually recursive ones. *)
  let cut es =
    let rec go acc cur n = function
      | [] -> List.rev (if cur = [] then acc else List.rev cur :: acc)
      | (e : entry) :: rest ->
          let cut =
            n >= chunk
            &&
            match e.recursive with
            | [] -> true
            | first :: _ -> first = e.mname
          in
          if cut then go (List.rev cur :: acc) [ e ] 1 rest
          else go acc (e :: cur) (n + 1) rest
    in
    go [] [] 0 es
  in
  let classes =
    List.fold_left
      (fun acc e ->
        let c = class_of e in
        if List.mem c acc then acc else c :: acc)
      [] entries
  in
  let units =
    List.concat_map
      (fun c ->
        let base = class_name c in
        List.mapi
          (fun i es ->
            ( fresh (if i = 0 then base else Printf.sprintf "%s_%d" base (i + 1)),
              es ))
          (cut (List.filter (fun e -> class_of e = c) entries)))
      (List.rev classes)
  in
  let home = Hashtbl.create 1024 in
  List.iter
    (fun (u, es) ->
      List.iter (fun (e : entry) -> Hashtbl.replace home e.mname u) es)
    units;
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
  let reached roots =
    let seen = Hashtbl.create 256 in
    let rec visit m =
      if not (Hashtbl.mem seen m) then (
        Hashtbl.add seen m ();
        List.iter visit (deps m))
    in
    List.iter visit (modules_of roots);
    List.sort compare (Hashtbl.fold (fun m () acc -> m :: acc) seen [])
  in
  let patched m =
    Hashtbl.mem patched m
    ||
    match String.rindex_opt m '.' with
    | Some i -> (
        let base = String.sub m (i + 1) (String.length m - i - 1) in
        Hashtbl.mem patched base
        &&
        match Hashtbl.find_opt home base with
        | Some u -> m = u ^ "." ^ base
        | None -> false)
    | None -> false
  in
  let read_only =
    let paths = Normalise.read_only entries in
    fun m ->
      if not (patched m) then []
      else
        paths
          (match String.rindex_opt m '.' with
          | Some i -> String.sub m (i + 1) (String.length m - i - 1)
          | None -> m)
  in
  {
    entries;
    units;
    module_of;
    path;
    top = Hashtbl.find top;
    reached;
    used = !used;
    patched;
    read_only;
  }

(* The interface and implementation of each unit, in which odoc shows each
   schema at its alias in the main module [libmod] ([@canonical]); [header]
   gives the unit's doc comment (odoc), from its name. *)
let emit_units ~(profile : Profile.t) ~libmod ~header t =
  let canonical m =
    match t.top m with
    | n -> Some (libmod ^ "." ^ n)
    | exception Not_found -> None
  in
  let env =
    Emit.env ~canonical ~patches:t.patched ~read_only:t.read_only
      ~runtime:profile.runtime ()
  in
  let fallback = Emit.fallback_docs env t.entries [] in
  let home = Hashtbl.create 1024 in
  List.iter
    (fun (u, es) ->
      List.iter (fun (e : entry) -> Hashtbl.replace home e.mname u) es)
    t.units;
  let files =
    List.map
      (fun (u, es) ->
        let qualify m =
          match Hashtbl.find_opt home m with
          | Some u' when u' <> u -> u' ^ "." ^ m
          | _ -> m
        in
        let mli = Buffer.create 65536 and ml = Buffer.create 65536 in
        Emit.emit_entries env ~fallback mli ml (List.map (map_entry qualify) es);
        ( u,
          Printf.sprintf
            "(* Generated by %s; do not edit. *)\n\n(** %s *)\n\n%s"
            profile.generator (header u) (Buffer.contents mli),
          Printf.sprintf
            "(* Generated by %s; do not edit. *)\n\n[@@@warning \"-30\"]\n\n%s"
            profile.generator (Buffer.contents ml) ))
      t.units
  in
  files
