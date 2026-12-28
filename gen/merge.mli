(** Several specifications made one, for an API described in parts: one
    file per group of operations, as Kubernetes publishes its API, or one
    per host, as Hetzner does.

    {[
      let spec =
        Merge.specs
          [ ("cloud.json", Library.read_spec "cloud.json");
            ("hetzner.json", Library.read_spec "hetzner.json") ]
      in
      let r = Library.generate ~profile ~spec:(Library.prepare spec) ... in
      ...
    ]}

    The merged specification has:
    - the [openapi], [info] and other members of the first, and the
      members that only later ones have;
    - the paths of all, and for a path in several, the operations of all;
    - the components of all, each section ([schemas], [parameters],
      [securitySchemes]...) by name, and the [webhooks] of all;
    - the tags of all, by name: the first that names one describes it.

    An operation keeps the servers and the security of its own
    specification: when they are not the first's, the operation gets
    them, unless it, or its path, says its own. A specification without
    [security] gives its operations an empty one, which asks for none;
    one without [servers] takes the first's.

    References within a specification ([#/components/schemas/Pod]) still
    name the same component, as names are kept. *)

val specs :
  ?resolve:
    (section:string ->
    name:string ->
    Yojson.Safe.t ->
    Yojson.Safe.t ->
    Yojson.Safe.t option) ->
  (string * Yojson.Safe.t) list ->
  Yojson.Safe.t
(** [specs l] is the specifications of [l], each with a name, such as its
    file's, merged. A component, a webhook or a path's member defined in
    several, the same each time, is kept once. When two definitions
    differ, [resolve ~section ~name first second] gives the one to keep,
    such as the two merged; [section] is the component's section, such as
    ["schemas"], or ["webhooks"], or ["paths"] for a member of the path
    [name], such as [GET /api/v1/pods] for an operation. It is called
    with the definitions in the order of [l], the first being the one
    kept so far.

    Raises [Failure], naming both specifications, if [resolve] gives
    [None] (by default), or if the specifications have OpenAPI versions
    of different minor versions, such as 3.0 and 3.1. Raises
    [Invalid_argument] if [l] is empty. *)
