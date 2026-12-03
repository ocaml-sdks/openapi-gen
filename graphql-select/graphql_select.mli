(** Typed GraphQL selections: queries as values, printed as documents and
    decoded from responses.

    A selection ({!Selection.t}) says which fields to fetch from an object
    of one GraphQL type and how to decode them. It is an applicative,
    indexed by a phantom type naming the GraphQL type: selections combine
    with [let+] and [and+], nest through object fields, and the root
    selections ({!Query.t}, {!Mutation.t}) are complete operations: one
    document ({!Query.request}), whose response {!Query.decode} reads.
    Sending it is a transport's: [graphql-select-openapi]
    ([Graphql_select_openapi]) makes it an openapi-runtime operation, so
    that every runner (Lwt, Eio, Async, fetch), retry rule and pacing
    applies.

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
    nullable ancestor): the selection fails with [`Field], not [None]. A
    response without data fails as a whole ([`Rejected]).

    This library has no I/O, depends only on jsont and ptime, and is not
    specific to an API. *)

(** {1 Responses}

    GraphQL over HTTP: a request is [{"query", "variables",
    "operationName"}] ({!Request}), its response [{"data", "errors"}]. *)

module Response : sig
  type location = { line : int; column : int }
  type path_item = Field of string | Index of int

  type error = {
    message : string;
    path : path_item list;  (** The field the error is about. *)
    locations : location list;  (** In the query. *)
    extensions : Jsont.json option;  (** As sent: [code], and whatever else. *)
    type_ : string option;
        (** A top-level [type], outside the specification: GitHub's
            ([NOT_FOUND], [RATE_LIMITED]...). *)
  }

  val code : error -> string option
  (** An error's machine-readable code: [extensions.code] (as the
      specification suggests, and Apollo-compliant servers do: Linear's
      [RATELIMITED], Shopify's [THROTTLED]), else [type] (GitHub's). What
      the codes mean is each API's (a generated SDK classifies them). *)

  val pp_error : Format.formatter -> error -> unit
  (** Its message, {!code} and path. *)

  val error_jsont : error Jsont.t

  val errors_jsont : error list Jsont.t
  (** The [errors] of a response (absent or [null]: none), whatever else it
      has. *)

  type 'a reply = { data : 'a option; errors : error list }
  (** A response: [data] ([None] if absent or [null]) and [errors] (a
      partial result, if both). *)

  val reply_jsont : 'a Jsont.t -> 'a reply Jsont.t

  type t = Jsont.json reply
end

type path = Response.path_item list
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
  type t =
    [ `Rejected of Response.error list
      (** A response without data: the whole document failed (a parse or
          validation error, [MAX_NODE_LIMIT_EXCEEDED]...). The paths of
          these errors are not response paths (GitHub's validation errors
          have paths in the document, [["query"; "repository"; "stars"]]). *)
    | `Field of path * Response.error list
      (** [`Field (path, errors)]: a value the selection reads is [null] at
          [path] because of [errors], at [path] or under it. Also the
          errors of a response with data that no [null] the selection
          reads explains, with path [[]]. *)
    | `Null of path
      (** [null] without an error, where the selection needs a value
          ({!Selection.required}, or a non-null field). *)
    | `Decode of path * string
      (** [`Decode (path, message)]: a value that does not decode, or a
          missing response key. *) ]
  (** How a response fails to give a selection's value. A polymorphic
      variant, so that what sends documents extends it with its own
      failures (no response, an error status...: [Graphql_select_openapi]'s
      [`Failed]), in one flat type. *)

  val errors : t -> Response.error list
  (** The GraphQL errors of a failure, if any (their codes:
      {!Response.code}). *)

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
  (** A [null] fails decoding ([`Null]), at the field's path when
      the selection is a field (or a field mapped). *)

  val catch : ('a, 'k) t -> (('a, Error.t) result, 'k) t
  (** The failure of a part of the result, rather than of the whole
      query: e.g. a repository that does not exist ([`Field], with
      GitHub's code [NOT_FOUND]) among others that do. *)

  val typename : (string, 'k) t
  (** [__typename]. *)
end

(** {1 Values} *)

(** Codecs of the scalars that OCaml's [int] and [string] do not suit,
    for generated code: integers as [int64] ([int] holds 31 bits with
    wasm_of_ocaml), dates and times as Ptime values. *)
module Scalar : sig
  val int : int64 Jsont.t
  (** [Int]: a JSON number, or a decimal string, integral (a fraction fails
      decoding; beyond 2{^53}, a JSON number decodes to the nearest
      float's value, as jsont reads numbers as floats). Encoded as a JSON
      number. *)

  val big_int : int64 Jsont.t
  (** [BigInt] (GitHub's: integers beyond 32 bits, sent as strings): read
      as {!int}, encoded as a decimal string. *)

  val date_time : Ptime.t Jsont.t
  (** [DateTime] (GitHub's: ISO 8601, in UTC: [2026-12-02T10:15:40Z]), and
      GitHub's [PreciseDateTime] (with milliseconds) and [GitTimestamp]
      (with the commit's UTC offset, which the value does not keep): an
      RFC 3339 date-time, any UTC offset, 0 to 9 fractional digits, [t],
      [z] or a space accepted; without an offset, UTC. Encoded in UTC with
      [Z], with the fractional digits needed. *)

  val date : Ptime.date Jsont.t
  (** [Date]: [YYYY-MM-DD], a valid date. *)
end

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
  type page_info = { has_next_page : bool; end_cursor : string option }

  val nodes : ('a, 'n) Selection.t -> ('a list, ('n, 'c) connection) Selection.t
  (** The nodes, with the same selection each. [null] nodes (and a [null]
      list) are left out, unless an error is about them. *)

  val page_info : (page_info, ('n, 'c) connection) Selection.t
  (** [pageInfo { hasNextPage endCursor }]: the next page's [after]
      argument is [end_cursor]. *)

  (** For documents written by hand, decoded with codecs. *)

  val page_info_jsont : page_info Jsont.t

  val jsont : 'a Jsont.t -> ('a list * page_info) Jsont.t
  (** [{ nodes { ... } pageInfo { hasNextPage endCursor } }]; [null] nodes
      are left out. *)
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

  val is_mutation : string -> bool
  (** Whether a document is a mutation (begins with [mutation], after
      blanks and comments). *)
end

(** The queries' root: a query is a selection on {!query}. Combining
    queries with [and+] gives one query, one request. *)
module Query : sig
  type 'a t = ('a, query) Selection.t

  val request : ?compact:bool -> ?operation_name:string -> 'a t -> Request.t
  (** The document and its variables. The document is indented, one
      field a line; with [compact] (default [false]), on one line, without
      blanks but the spaces that separate names. *)

  val decode : 'a t -> Response.t -> ('a, Error.t) result
  (** The result of a response to {!request}. *)

  val prepare : ?compact:bool -> ?operation_name:string -> 'a t -> Request.t * (Response.t -> ('a, Error.t) result)
  (** {!request} and {!decode}, the document printed once (for
      transports). *)
end

(** The mutations' root, as {!Query}, except that fields are never merged
    (two identical mutations are two aliased fields, run in order). A
    mutation is not to be sent again after a failure that it may have
    survived (a timeout). *)
module Mutation : sig
  type 'a t = ('a, mutation) Selection.t

  val request : ?compact:bool -> ?operation_name:string -> 'a t -> Request.t
  val decode : 'a t -> Response.t -> ('a, Error.t) result

  val prepare :
    ?compact:bool -> ?operation_name:string -> 'a t -> Request.t * (Response.t -> ('a, Error.t) result)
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
