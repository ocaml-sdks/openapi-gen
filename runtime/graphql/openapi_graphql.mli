(** GraphQL over HTTP: GitHub's API v4 ([POST /graphql], with
    [{"query", "variables", "operationName"}]), or another GraphQL API.

    An operation is an {!Openapi_runtime.op}: every runner, retry rule and
    pacing applies. The server answers [{"data", "errors"}], with status
    200 even with errors:

    - with data, the operation returns a {!reply}: [data] and [errors]
      (a partial result, if any errors);
    - without data, its errors fail the operation (with the runners'
      [Openapi_runtime.Unexpected] error, status 200, whose body {!val-errors}
      decodes), so that the API's retry rules classify them: {!classify}
      makes GitHub's rate limits ([type: "RATE_LIMITED"], or any error with
      [x-ratelimit-remaining: 0]) rate limits, waiting until
      [x-ratelimit-reset].

    GitHub's documentation: a query costs points (at least 1, more for
    large connections) from a budget of 5,000 an hour; connections take
    [first] or [last] (1 to 100), with at most 500,000 nodes in all; a
    query taking more than 10 seconds is stopped with a 502 or a 504,
    which counts against the budget. Queries are sent again after a 502 or
    504 (they are idempotent: see {!op}), mutations are not. *)

type location = { line : int; column : int }

type path_item = Field of string | Index of int

type error = {
  message : string;
  kind : string option;  (** [type] ([NOT_FOUND], [RATE_LIMITED]...: GitHub's) *)
  path : path_item list;  (** The field the error is about. *)
  locations : location list;  (** In the query. *)
  extensions : Jsont.json option;
}

val pp_error : Format.formatter -> error -> unit

type 'a reply = { data : 'a option; errors : error list }
(** A response with data: [errors] is empty, or says what is missing from
    [data] (a partial result). *)

val op :
  ?base_url:string ->
  ?path:string ->
  ?operation_name:string ->
  ?variables:(string * Jsont.json) list ->
  ?idempotent:bool ->
  query:string ->
  'a Jsont.t ->
  'a reply Openapi_runtime.op
(** [op ~query data]: the request for a GraphQL document, its [data]
    decoded with the codec. [path] defaults to [/graphql], relative to the
    base URL (GitHub's: [https://api.github.com/graphql]). A client's base
    URL overrides [base_url]: with GitHub Enterprise Server, whose REST API
    is under [https://HOST/api/v3] and GraphQL API at
    [https://HOST/api/graphql], use a client with base URL
    [https://HOST/api]. [idempotent]: by default, whether the document is
    not a [mutation]. *)

val var : 'a Jsont.t -> 'a -> Jsont.json
(** A variable's value, with a codec. Raises [Invalid_argument] if it
    cannot be encoded. *)

val data : 'a reply -> ('a, error list) result
(** The data, if complete (no errors). *)

val errors : Openapi_runtime.error -> error list
(** The GraphQL errors of a failed operation (a response without data):
    none for other failures. *)

val classify :
  (now:float -> status:int -> headers:(string * string) list -> string -> Openapi_runtime.Retry.verdict) ->
  now:float ->
  status:int ->
  headers:(string * string) list ->
  string ->
  Openapi_runtime.Retry.verdict
(** [classify base]: an API's classification ({!Openapi_runtime.Retry.rules}),
    with GraphQL's rate limits in a 2xx response (GitHub's: an error of
    type [RATE_LIMITED], or errors with [x-ratelimit-remaining: 0]): a
    rate limit, with the delay of [Retry-After] or until
    [x-ratelimit-reset]. Anything else is [base]'s. The [github] profile's
    [Api] uses it. *)

(** {1 Connections}

    Cursor pagination: a connection's [nodes] and its
    [pageInfo { hasNextPage endCursor }], the next page's query taking
    [endCursor] in a variable ([after]). *)

type page_info = { has_next_page : bool; end_cursor : string option }

val page_info_jsont : page_info Jsont.t

val connection_jsont : 'a Jsont.t -> ('a list * page_info) Jsont.t
(** [{ nodes { ... } pageInfo { hasNextPage endCursor } }]; [null] nodes
    are left out. *)

module Make (Runner : Openapi_runtime.RUNNER) : sig
  val fold_connection :
    Runner.client ->
    ?base_url:string ->
    ?path:string ->
    ?operation_name:string ->
    ?variables:(string * Jsont.json) list ->
    ?cursor:string ->
    query:string ->
    'a Jsont.t ->
    connection:('a -> 'item list * page_info) ->
    ('acc -> 'item list -> 'acc Runner.Io.t) ->
    'acc ->
    ('acc, [ `Request of Openapi_runtime.error | `Graphql of error list ]) result Runner.Io.t
  (** [fold_connection client ~query data ~connection f acc]: runs the
      query, then again with variable [cursor] (default [after]) set to the
      page's [endCursor] while [hasNextPage] (and the cursor changes),
      folding [f] over the nodes of each page ([connection] finds them in
      the data). A page with errors stops it ([`Graphql]), as a failed
      request does ([`Request]). *)
end
