(** The bindings of a whole specification as one dune library: what the
    [openapi-gen] command writes by default, for a front end with a
    profile of its own.

    {[
      let spec = Library.prepare (Yojson.Safe.from_file "api.json") in
      let r = Library.generate ~profile ~spec ~library:"notes_api" () in
      List.iter (fun (file, contents) -> (* write it *) ()) r.files
    ]} *)

val prepare : ?overrides:string -> Yojson.Safe.t -> Yojson.Safe.t
(** [prepare spec] is the specification [spec] as {!generate} takes it:
    corrected by the overrides file [overrides], if given (see
    {!Overrides}), with its OpenAPI 3.1 forms rewritten ({!Openapi31})
    and its lists of alternatives made lists of unions
    ({!Alternatives}). *)

type result = {
  files : (string * string) list;
      (** The files of the library, by name, with their contents: a
          module per group, the units of shared schemas ({!Shared}),
          [api.ml] ({!Api_emit}), the main module, named like the
          library, and a [dune] file. *)
  groups : int;  (** The number of groups. *)
  operations : int;  (** The number of operations generated. *)
  skipped : (string * Normalise.skipped) list;
      (** The operations left out, with the file of their group. *)
  schemas : int;  (** The number of shared schemas. *)
  units : int;  (** The number of units that hold them. *)
  schema_module : string -> string option;
      (** The module of a component schema, by its name in the
          specification, as the main module names it: [Some "Issue"] for
          ["issue"]. [None] for a schema that is not generated, or that is
          inlined where it is used, such as an alias of [string]. *)
}

val generate :
  ?chunk:int ->
  ?strip_area:bool ->
  ?public_name:string ->
  ?extra:(string * string list) list ->
  profile:Profile.t ->
  spec:Yojson.Safe.t ->
  library:string ->
  unit ->
  result
(** [generate ~profile ~spec ~library ()] is the library [library] for
    the specification [spec], prepared by {!prepare}: one module per
    group of operations ({!Profile.t.group}), and the schemas they use,
    once, in units of at most [chunk] schemas (default 100). With
    [strip_area], component names lose Cloudflare's area prefix
    ([dns-records_]), as {!Normalise.run} does; default: [false]. The
    [dune] file gives the library the public name [public_name], if
    given, so that a package installs it.

    [extra] adds component schemas that no operation uses, such as the
    payloads of an OpenAPI 3.1 description's [webhooks]: each item is a
    name, for the units that hold them, and the schemas' names. The main
    module lists them with the others. *)
