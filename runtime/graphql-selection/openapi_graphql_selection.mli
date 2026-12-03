(** Typed GraphQL selections: queries as values, printed as documents and
    decoded from responses.

    A selection ({!Selection.t}) says which fields to fetch from an object
    of one GraphQL type and how to decode them. It is an applicative,
    indexed by a phantom type naming the GraphQL type: selections combine
    with [let+] and [and+], nest through object fields, and the root
    selections ({!Query.t}, {!Mutation.t}) are complete operations, sent as
    one request through {!Openapi_graphql.op}, so that every runner, retry
    rule and pacing applies.

    Code generated from a schema (one module per GraphQL type, one value
    per field) builds selections with {!Field}; users combine them:
    {[
      let issue =
        let+ number = Issue.number
        and+ title = Issue.title
        and+ labels = Issue.labels ~first:10 (Connection.nodes Label.name) in
        (number, title, labels)

      let q : _ Query.t =
        Query.repository ~owner:"ocaml" ~name:"dune"
          (Repository.issues ~first:50 ~states:[ `OPEN ] (Connection.nodes issue))
    ]}

    {b Documents.} The printer merges the occurrences of a field with
    equal arguments (and their sub-selections, recursively), except at the
    mutation root. Occurrences that cannot be merged (other arguments, or
    another type: GraphQL requires the fields sharing a response key to
    have the same type, even in fragments on different types; or, for a
    field with a sub-selection, other type conditions, so that each
    fragment fetches only its own sub-selection) get aliases:
    when a selection set has [n > 1] groups of occurrences of field [f],
    in order of appearance, their response keys are [f_1] ... [f_n] (a
    field alone keeps its name). Every argument is a variable, typed from
    the schema, so that the document depends only on the shape of the
    query (and on which arguments are equal). [__typename] is selected
    where a type condition is used, and where a selection set would be
    empty.

    {b Decoding.} Each decoder reads the response key the printer gave
    its field. A [null] that some error's path extends is that error's
    (GraphQL reports an error at the failing field, and nulls its nearest
    nullable ancestor): the selection fails with {!Error.Field}, not
    [None]. A response without data fails as a whole ({!Error.Rejected}).

    This layer has no I/O and is not specific to GitHub, except for the
    error kinds ({!Error.val-kind}) that GitHub reports. *)

type path = Openapi_graphql.path_item list
(** A path in the response: response keys (aliases) and list indices. *)

type query
(** The root type of queries. *)

type mutation
(** The root type of mutations. *)

type (+'node, +'self) connection
(** The phantom type of a Relay connection type with nodes of type
    ['node]: [self] tells connection types with the same nodes apart
    (generated code: [type issue_connection = (issue, [ `IssueConnection ])
    connection]). *)

(** {1 Errors} *)

module Error : sig
  type kind =
    [ `Not_found
    | `Forbidden
    | `Rate_limited
    | `Insufficient_scopes
    | `Max_node_limit_exceeded
    | `Unprocessable
    | `Unknown of string ]
  (** GitHub's error types ([NOT_FOUND], [FORBIDDEN], [RATE_LIMITED],
      [INSUFFICIENT_SCOPES], [MAX_NODE_LIMIT_EXCEEDED], [UNPROCESSABLE]);
      any other is [`Unknown]. *)

  val kind : Openapi_graphql.error -> kind option
  (** An error's [type], if it has one. *)

  type t =
    | Failed of Openapi_runtime.error
        (** The request failed: no response, an error status (GitHub's
            timeouts are a 502 or a 504), a rate limit. *)
    | Rejected of Openapi_graphql.error list
        (** A response without data: the whole document failed (a parse or
            validation error, [MAX_NODE_LIMIT_EXCEEDED]...). The paths of
            these errors are not response paths (GitHub's validation
            errors have paths in the document, [["query"; "repository";
            "stars"]]). *)
    | Field of { path : path; errors : Openapi_graphql.error list }
        (** A value the selection reads is [null] at [path] because of
            [errors], at [path] or under it. Also the errors of a response
            with data that no [null] the selection reads explains, with
            [path] [[]]. *)
    | Null of path
        (** [null] without an error, where the selection needs a value
            ({!Selection.required}, or a non-null field). *)
    | Decode of { path : path; message : string }
        (** A value that does not decode, or a missing response key. *)

  val errors : t -> Openapi_graphql.error list
  (** The GraphQL errors of a failure, if any. *)

  val kinds : t -> kind list
  (** The kinds of {!val-errors}, those without a [type] left out. *)

  val of_failure : Openapi_runtime.error -> t
  (** A failed request ([Openapi_runtime.Unexpected], a response without
      data whose body has GraphQL errors) is {!Rejected}; anything else,
      a rate limit included, is {!Failed}. *)

  val pp : Format.formatter -> t -> unit
end

(** {1 Selections} *)

module Selection : sig
  type (+'a, +'k) t
  (** Fetches and decodes an ['a] from an object of GraphQL type ['k]. *)

  val pure : 'a -> ('a, 'k) t
  (** Selects nothing. *)

  val map : ('a -> 'b) -> ('a, 'k) t -> ('b, 'k) t
  val both : ('a, 'k) t -> ('b, 'k) t -> ('a * 'b, 'k) t
  val ( let+ ) : ('a, 'k) t -> ('a -> 'b) -> ('b, 'k) t
  val ( and+ ) : ('a, 'k) t -> ('b, 'k) t -> ('a * 'b, 'k) t

  val list : ('a, 'k) t list -> ('a list, 'k) t
  (** All of them, in order. *)

  val required : ('a option, 'k) t -> ('a, 'k) t
  (** A [null] fails decoding ({!Error.Null}), at the field's path when
      the selection is a field (or a field mapped). *)

  val catch : ('a, 'k) t -> (('a, Error.t) result, 'k) t
  (** The failure of a part of the result, rather than of the whole
      query: e.g. a repository that does not exist ({!Error.Field}, of
      kind [`Not_found]) among others that do. *)

  val typename : (string, 'k) t
  (** [__typename]. *)
end

(** {1 Values} *)

(** Identifiers ([ID]), with the phantom type of the object they identify
    ([issue Id.t]). Arguments accept any [_ Id.t], since the schema types
    them all as [ID]. *)
module Id : sig
  type +'k t = private string

  val of_string : string -> 'k t
  val to_string : 'k t -> string
  val jsont : 'k t Jsont.t
  val equal : 'k t -> 'k t -> bool
  val compare : 'k t -> 'k t -> int
  val pp : Format.formatter -> 'k t -> unit
end

(** Relay connections: [{ nodes pageInfo { hasNextPage endCursor } }].
    Connection types' other fields ([totalCount], [edges]) are theirs. *)
module Connection : sig
  val nodes : ('a, 'n) Selection.t -> ('a list, ('n, 'c) connection) Selection.t
  (** The nodes, with the same selection each. [null] nodes (and a [null]
      list) are left out, unless an error is about them. *)

  val page_info : (Openapi_graphql.page_info, ('n, 'c) connection) Selection.t
  (** [pageInfo { hasNextPage endCursor }]: the next page's [after]
      argument is [end_cursor]. *)
end

(** Input objects, built by generated [make] functions with optional
    arguments: an omitted argument is an absent field. A nullable field
    can be set to [null] explicitly (generated [clear_<field>]), for
    mutations that erase a value that way. *)
module Input : sig
  type +'k t

  type field
  (** A field, or none. *)

  val field : string -> 'a Jsont.t -> 'a -> field
  (** [field name codec v]: a field set to [v]. Raises [Invalid_argument]
      if [v] cannot be encoded. *)

  val opt : string -> 'a Jsont.t -> 'a option -> field
  (** A field set to [v], or absent. *)

  val make : field list -> 'k t

  val clear : string -> 'k t -> 'k t
  (** [clear name t]: [t] with field [name] set to [null]. *)

  val jsont : 'k t Jsont.t
  (** Encodes only. *)
end

(** {1 Operations} *)

(** A GraphQL request: a document and its variables. *)
module Request : sig
  type t = { query : string; variables : (string * Jsont.json) list; operation_name : string option }

  val to_json : t -> Jsont.json
  (** [{"query", "variables", "operationName"}]. *)
end

(** The queries' root: a query is a selection on {!query}. Combining
    queries with [and+] gives one query, one request. *)
module Query : sig
  type 'a t = ('a, query) Selection.t

  val request : ?operation_name:string -> 'a t -> Request.t
  (** The document and its variables. *)

  val decode : 'a t -> Jsont.json Openapi_graphql.reply -> ('a, Error.t) result
  (** The result of a reply to {!request}. *)

  val op :
    ?base_url:string ->
    ?path:string ->
    ?operation_name:string ->
    'a t ->
    ('a, Error.t) result Openapi_runtime.op
  (** The operation ({!Openapi_graphql.op}), idempotent: retried after a
      502 or 504, as GitHub's rules say. Runners fail with responses
      without data ({!Error.of_failure} and {!result} make that an
      {!Error.Rejected}). *)
end

(** The mutations' root, as {!Query}, except that fields are never merged
    (two identical mutations are two aliased fields, run in order) and
    that the operation is not idempotent. *)
module Mutation : sig
  type 'a t = ('a, mutation) Selection.t

  val request : ?operation_name:string -> 'a t -> Request.t
  val decode : 'a t -> Jsont.json Openapi_graphql.reply -> ('a, Error.t) result

  val op :
    ?base_url:string ->
    ?path:string ->
    ?operation_name:string ->
    'a t ->
    ('a, Error.t) result Openapi_runtime.op
end

val result : (('a, Error.t) result, Openapi_runtime.error) result -> ('a, Error.t) result
(** A runner's result for {!Query.op} or {!Mutation.op}, its failure
    {!Error.of_failure}. *)

(** Running operations with a runner. *)
module Make (Runner : Openapi_runtime.RUNNER) : sig
  val run : Runner.client -> ('a, Error.t) result Openapi_runtime.op -> ('a, Error.t) result Runner.Io.t
  (** [run client (Query.op q)]. *)
end

(** {1 For generated code}

    What modules generated from a schema use to define fields:
    {[
      (* Repository.name: String! *)
      let name : (string, Types.repository) Selection.t =
        Field.scalar "name" "String" Field.(non_null named) Jsont.string

      (* Repository.issues(first: Int, states: [IssueState!]): IssueConnection! *)
      let issues ?first ?states sel =
        Field.obj "issues" "IssueConnection" Field.(non_null named)
          ~args:
            [ Field.opt "first" "Int" Jsont.int first;
              Field.opt "states" "[IssueState!]" (Jsont.list Issue_state.jsont) states ]
          sel
    ]} *)
module Field : sig
  type ('a, 'b) typ
  (** A field's type, given its named type: how a value of the named type
      (['a]) is wrapped (['b]). *)

  val named : ('a, 'a option) typ
  (** [T]. *)

  val non_null : ('a, 'b option) typ -> ('a, 'b) typ
  (** [T!], [[T]!]... *)

  val list : ('a, 'b) typ -> ('a, 'b list option) typ
  (** [[T]]... *)

  type arg

  val arg : string -> string -> 'a Jsont.t -> 'a -> arg
  (** [arg name type codec v]: argument [name] of GraphQL type [type]
      (["String!"], ["[IssueState!]"]), set to [v] (a variable of that
      type). Raises [Invalid_argument] if [v] cannot be encoded. *)

  val opt : string -> string -> 'a Jsont.t -> 'a option -> arg
  (** An optional argument: omitted if [None]. *)

  val scalar : ?args:arg list -> string -> string -> ('a, 'b) typ -> 'a Jsont.t -> ('b, 'k) Selection.t
  (** [scalar name type typ codec]: a field of a scalar or enum type
      named [type], decoded with [codec]. *)

  val obj : ?args:arg list -> string -> string -> ('a, 'b) typ -> ('a, 'm) Selection.t -> ('b, 'k) Selection.t
  (** [obj name type typ sel]: a field of an object, interface or union
      type named [type], with selection [sel] on it. *)

  val on : string -> string list -> ('a, 'm) Selection.t -> ('a option, 'k) Selection.t
  (** [on type possible sel]: a type condition, [... on type { sel }]:
      [sel] if the object's [__typename] is in [possible] (the object
      types that are [type], or implement it), else [None]. *)

  type ('a, 'k) case

  val case : string -> string list -> ('a, 'm) Selection.t -> ('a, 'k) case
  (** As {!on}. *)

  val cases : ('a, 'k) case option list -> other:(string -> 'a) -> ('a, 'k) Selection.t
  (** The first case whose type the object has, or [other] of its
      [__typename]. *)
end
