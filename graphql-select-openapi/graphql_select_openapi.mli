(** GraphQL over openapi-runtime: GitHub's API v4 ([POST /graphql], with
    [{"query", "variables", "operationName"}]), or another GraphQL API;
    documents written by hand ({!op}) or typed selections
    ({!Query.op}, {!Mutation.op}: {!Graphql_select}).

    An operation is an {!Openapi_runtime.op}: every runner, retry rule and
    pacing applies. The server answers [{"data", "errors"}], with status
    200 even with errors:

    - with data, the operation returns a reply
      ({!Graphql_select.Response.reply}): [data] and [errors] (a partial
      result, if any errors);
    - without data, its errors fail the operation (with the runners'
      [Openapi_runtime.Unexpected] error, status 200, whose body {!val-errors}
      decodes), so that the API's retry rules classify them: {!classify}
      makes rate limits reported in a 200 rate limits (by their code:
      GitHub's [RATE_LIMITED], Linear's [RATELIMITED], Shopify's
      [THROTTLED]; or any error with [x-ratelimit-remaining: 0]), waiting
      as [Retry-After] or [x-ratelimit-reset] say.

    GitHub's documentation: a query costs points (at least 1, more for
    large connections) from a budget of 5,000 an hour; connections take
    [first] or [last] (1 to 100), with at most 500,000 nodes in all; a
    query taking more than 10 seconds is stopped with a 502 or a 504,
    which counts against the budget. Queries are sent again after a 502 or
    504 (they are idempotent: see {!op}), mutations are not. *)

val op :
  ?base_url:string ->
  ?path:string ->
  ?operation_name:string ->
  ?variables:(string * Jsont.json) list ->
  ?idempotent:bool ->
  query:string ->
  'a Jsont.t ->
  'a Graphql_select.Response.reply Openapi_runtime.op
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

val data : 'a Graphql_select.Response.reply -> ('a, Graphql_select.Response.error list) result
(** The data, if complete (no errors). *)

val errors : Openapi_runtime.error -> Graphql_select.Response.error list
(** The GraphQL errors of a failed operation (a response without data):
    none for other failures. *)

val rate_limit_codes : string list
(** The codes ({!Graphql_select.Response.code}) of rate limits:
    [RATE_LIMITED] (GitHub's [type]), [RATELIMITED] (Linear's
    [extensions.code]), [THROTTLED] (Shopify's). *)

val classify :
  ?codes:string list ->
  (now:float -> status:int -> headers:(string * string) list -> string -> Openapi_runtime.Retry.verdict) ->
  now:float ->
  status:int ->
  headers:(string * string) list ->
  string ->
  Openapi_runtime.Retry.verdict
(** [classify base]: an API's classification ({!Openapi_runtime.Retry.rules}),
    with GraphQL's rate limits in a 2xx response (an error whose code is
    one of [codes], by default {!rate_limit_codes}, which [codes]
    replaces: [rate_limit_codes @ [...]] extends it; or, as GitHub's, errors
    with [x-ratelimit-remaining: 0]): a rate limit, with the delay of
    [Retry-After] or until [x-ratelimit-reset]. Anything else is
    [base]'s. The [github] profile's [Api] uses it. *)

(** {1 Selections}

    {!Graphql_select}'s queries and mutations as operations. *)

type failure = [ Graphql_select.Error.t | `Failed of Openapi_runtime.error ]
(** A selection's failure ({!Graphql_select.Error.t}: a response without
    data is [`Rejected]), or the request's: no response, an error status
    (GitHub's timeouts are a 502 or a 504), a rate limit. *)

val failure : Openapi_runtime.error -> failure
(** A failed request: [`Rejected] if it is a response without data whose
    body has GraphQL errors ([Openapi_runtime.Unexpected]), else
    [`Failed], a rate limit included. *)

val failure_errors : failure -> Graphql_select.Response.error list
(** The GraphQL errors of a failure, if any. *)

val pp_failure : Format.formatter -> failure -> unit

module Query : sig
  val op :
    ?base_url:string ->
    ?path:string ->
    ?compact:bool ->
    ?operation_name:string ->
    'a Graphql_select.Query.t ->
    ('a, Graphql_select.Error.t) result Openapi_runtime.op
  (** The operation (as {!val-op}), idempotent: retried after a 502 or 504,
      as GitHub's rules say. [compact]: the document on one line
      ({!Graphql_select.Query.request}). Runners fail with responses without data:
      {!result} makes that a [`Rejected]. *)
end

module Mutation : sig
  val op :
    ?base_url:string ->
    ?path:string ->
    ?compact:bool ->
    ?operation_name:string ->
    'a Graphql_select.Mutation.t ->
    ('a, Graphql_select.Error.t) result Openapi_runtime.op
  (** As {!Query.op}, not idempotent. *)
end

val result : (('a, Graphql_select.Error.t) result, Openapi_runtime.error) result -> ('a, failure) result
(** A runner's result for {!Query.op} or {!Mutation.op}, its failure
    {!val-failure}. *)

(** {1 Runners} *)

module Make (Runner : Openapi_runtime.RUNNER) : sig
  val run : Runner.client -> ('a, Graphql_select.Error.t) result Openapi_runtime.op -> ('a, failure) result Runner.Io.t
  (** [run client (Query.op q)]: the result. *)

  val fold_connection :
    Runner.client ->
    ?base_url:string ->
    ?path:string ->
    ?operation_name:string ->
    ?variables:(string * Jsont.json) list ->
    ?cursor:string ->
    query:string ->
    'a Jsont.t ->
    connection:('a -> 'item list * Graphql_select.Connection.page_info) ->
    ('acc -> 'item list -> 'acc Runner.Io.t) ->
    'acc ->
    ('acc, [ `Request of Openapi_runtime.error | `Graphql of Graphql_select.Response.error list ]) result Runner.Io.t
  (** [fold_connection client ~query data ~connection f acc]: runs the
      query (a document written by hand, its connections decoded with
      {!Graphql_select.Connection.jsont}), then again with variable
      [cursor] (default [after]) set to the page's [endCursor] while
      [hasNextPage] (and the cursor changes), folding [f] over the nodes
      of each page ([connection] finds them in the data). A page with
      errors stops it ([`Graphql]), as a failed request does
      ([`Request]). *)
end
