(** What the runners share.

    A {b runner} sends the operations of a generated library and decodes
    their responses. There is one for each I/O library: [Openapi_lwt],
    [Openapi_eio] and [Openapi_async]. This module holds what they have in
    common: the errors they raise, the credentials they send, how they
    retry, redirect and pace requests, their response cache, their logs
    and settings, and the {!API} module type that a runner is made for.
    {{:https://github.com/ocaml-sdks/openapi-gen/blob/0.1.0/doc/runners.md}Running
    operations} shows how to use the runners.

    Generated code uses this module only in its [Api] module, which
    {!Env_api} makes. Its operations are {!Openapi_runtime.op}s: {!to_http}
    turns one into an HTTP request, and {!of_http} decodes the response.

    An SDK's runtime that defines errors of its own includes
    {!Openapi_runtime} only, and refers to this module or aliases its
    modules, as in [module Retry = Openapi_runner.Retry]. A runtime that
    keeps these errors includes both modules, which define no name in
    common. *)

open Openapi_runtime

(** {1 Errors} *)

type message = {
  code : int;
  message : string;
  documentation_url : string option;
}
(** An item of an error list, as Cloudflare's API sends: a code, a message,
    and maybe a link to documentation. *)

(** What went wrong with a request. {!pp_error} prints it. *)
type error =
  | Api of { status : int; errors : message list; messages : message list }
      (** The API answered with an error status and an error list, such as
          Cloudflare's [{"errors": [{"code": ..., "message": ...}],
          "messages": [...]}]. *)
  | Status of {
      status : int;
      kind : string option;
      message : string;
      code : string option;
          (** The error object's [code]: a string, such as Stripe's
              [card_declined], or a number written in decimal, such as
              Google's [404]. *)
      param : string option;
          (** The error object's [param]: for Stripe, the parameter at fault. *)
      details : (string * string) list;
          (** The error object's other members whose values are strings, in
              order, such as Stripe's [decline_code], [doc_url] and
              [request_log_url], or Google's [status]. *)
      body : string;
    }
      (** The API answered with an error status and an error body of
          another common form. That is [{"error": {"type": kind,
          "message": message, "code": code, "param": param, ...}}], as
          Anthropic's and Stripe's APIs send, where a top-level [message]
          stands in for a missing one. It can also be [{"error": message}],
          [{"message": message}] or [{"detail": message}]. [body] holds the
          first 64 KiB of the body. *)
  | Unexpected of { status : int; reason : string; body : string }
      (** The response body could not be decoded, or was not what the
          operation expects, and [reason] says why. [body] holds its first
          64 KiB. Too many redirects in a row also give this error
          ({!Redirect.too_many}). *)
  | Redirected of { status : int; location : string; body : string }
      (** The API answered with a redirect that was not followed: the call
          asked not to follow it ([~follow_redirects:false]), never
          follows redirects, as [upload], or the [Location] is not an
          [http] or [https] URL ({!Redirect.next}). Here a redirect is a
          301, 302, 303, 307 or 308 with a [Location] header, and
          [location] is that header as sent, which may be relative to the
          request's URL ({!Redirect.resolve}). [body] holds the first
          64 KiB of the body. A 3xx answer to an operation whose response
          is [Raw] is not an error. *)
  | Transport of string
      (** No HTTP response came: a network or TLS error, or a timeout.
          The request may have reached the server, which may have acted
          on it. *)
  | Not_sent of string
      (** No HTTP response came, and the request never left this machine:
          no byte of it was written, so the server cannot have acted on
          it, and sending it again is safe whatever its method. The
          connection could not be opened, or closed before it carried the
          request, or the attempt's timeout ran out before the request
          could go out, for example. A runner gives it only when its HTTP
          client can tell: httpc, the native runners' default, can for
          such failures; the libcurl and [fetch] backends cannot,
          and give [Transport]. The runners retry it as {!Retry.not_sent}
          says; a program that makes a single attempt can send the
          request again itself. *)
  | Unsendable of string
      (** The request was not sent, and cannot be: sending it again would
          fail the same way. Its client is closed, or its URL or the
          request is invalid, for example. Unlike [Transport], it is final:
          the runners do not retry it, and neither should a program's own
          loops. httpc, the native runners' default, tells it apart; the
          libcurl and [fetch] backends give [Transport]. *)
  | Runtime of string
      (** A failure outside HTTP, reported by the platform. For example, a
          call to a Cloudflare Worker binding such as KV or R2 failed, with
          the message of the JavaScript exception, or a service reported
          that part of an operation failed. *)
  | Rate_limited of {
      error : error;
          (** The error itself: an [Api], [Status] or [Unexpected] error, with the status. *)
      retry_after : float option;
          (** How long the server asked to wait, in seconds from when the
              response came: from [Retry-After] or [retry-after-ms], or the
              time until [reset]. *)
      reset : float option;
          (** When the limit resets, in seconds since the epoch, from
              [x-ratelimit-reset]. *)
      headers : (string * string) list;
          (** The response's rate-limit headers and request ids: see
              {!rate_limit_headers}. *)
    }
      (** The API refused the request because of a rate limit, without
          performing it: a 429, or with GitHub's rules, one of its 403s
          (see {!Retry.val-classify}). A runner reports it once retries are
          spent, or at once when the wait is longer than the retry policy
          accepts, its [max_retry_after]. *)
  | Page_cycle of {
      path : string;
      query : (string * string) list;
      cursor : (string * string) option;
    }
      (** Following pages came back to a request already sent: the server
          gave back a cursor, page number or offset it was sent, or that of
          an earlier page. [path] and [query] are that request's, and
          [cursor] the parameter of its query that selects the page, with
          its value, when the operation says which ([paging]; not for a
          list paged by its [Link] header). The runners' [fold_pages],
          [all] and [items] report it rather than loop forever
          ({!follow_page}). *)
  | Poll_timeout of { path : string; waited : float }
      (** A runner's [poll] sent the request to [path] until its deadline,
          and the answer never said that the job was done: [waited] is how
          long it waited, in seconds. *)
  | Deadline of { path : string; waited : float }
      (** A runner's [download] or [stream_with] was given a [deadline],
          and the request to [path] had not ended [waited] seconds after
          the call: its connection was closed. Unlike a timeout, which is
          a [Transport] error, the server may still have been sending. *)

val rate_limit_headers : (string * string) list -> (string * string) list
(** [rate_limit_headers headers] keeps the headers that say how the client
    is rate limited or that identify the request, with their names in
    lowercase:
    - those whose name contains [ratelimit] or [rate-limit], such as
      [x-ratelimit-remaining] or [anthropic-ratelimit-requests-remaining];
    - [retry-after] and [retry-after-ms];
    - request ids, such as [x-github-request-id], [request-id] or
      [x-request-id], and [cf-ray]. *)

val utc : float -> string
(** [utc t] writes the time [t], in seconds since the epoch, in UTC:
    [2026-12-02T10:15:40Z]. A time outside the years 1970 to 9999 is
    written as a number. *)

val failure_jsont : (message list * message list) Jsont.t
(** The codec of an error list and a message list, as in the body of a
    failed Cloudflare request: [{"success": false, "errors": [...],
    "messages": [...]}]. Decoding fails unless [success] is [false] or
    [errors] is present. *)

val pp_error : Format.formatter -> error -> unit
(** Prints an error for people, such as [HTTP 404, not_found_error: Not
    found]. *)

(** {1 Credentials and requests} *)

(** The credentials sent with every request. *)
type auth =
  | Token of string
      (** A bearer token, sent as [Authorization: Bearer token]. *)
  | Headers of (string * string) list
      (** Credentials sent as request headers, such as Anthropic's
          [[("x-api-key", key); ("anthropic-version", "2023-06-01")]].
          [Headers []] sends no credentials. *)

val with_headers : (string * string) list -> auth -> auth
(** [with_headers defaults auth] adds to the credentials [auth] the headers
    of [defaults] that they do not set, such as an API version. Header
    names are compared in any case. A [Content-Type] or [User-Agent] in
    [defaults] is dropped, so that it cannot replace the body's or the one
    {!to_http} computes. *)

type http_request = {
  meth : string;
  url : string;
  headers : (string * string) list;
  body : string option;
  secret : bool;
      (** Whether its body and its response's hold secrets, as its
          operation says ({!Openapi_runtime.op.secret}): the runners leave
          them out of their log events. A layer that sends the request
          through an operation of its own should mark that operation the
          same. *)
}
(** An HTTP request: its method in uppercase, its absolute URL with the
    query, its headers and its body. *)

val to_http :
  base_url:string ->
  ?agent:string ->
  ?user_agent:string ->
  auth:auth ->
  'a op ->
  http_request
(** [to_http ~base_url ~auth op] is the HTTP request of the operation [op]:
    [base_url], without its trailing slashes, followed by the operation's
    path and query.

    A header replaces the headers of the same name, in any case, that come
    after it in this list:
    + the operation's headers: its header parameters, and those given to
      a runner's [Client.with_], which replace those of the same names
      ({!Openapi_runtime.add_headers});
    + the credentials [auth], with the API's default headers that they do
      not set ({!with_headers});
    + the body's [Content-Type], and the [User-Agent].

    The [User-Agent] is [user_agent], an application's name and version,
    followed by [agent], the library's part, which defaults to
    {!default_user_agent}.

    Raises [Invalid_argument] if a header name or value is invalid, such as
    a value with a line break, or if the body cannot be encoded. *)

val version : string
(** The version of this library, or ["dev"] outside releases. *)

val default_user_agent : string
(** The library's part of the [User-Agent]: ["ocaml-openapi/VERSION (OCaml
    VERSION)"]. *)

val of_http :
  ?headers:(string * string) list ->
  'a op ->
  status:int ->
  string ->
  ('a, error) result
(** [of_http ~headers op ~status body] decodes the response to the
    operation [op] from its status, headers and body. A 2xx response is
    decoded as [op.response] says, and so is a 3xx when that response is
    [Raw]. An empty 2xx body decodes as JSON [null]. Any other status is an
    error: {!constructor-Redirected} for a redirect, {!constructor-Api} or
    {!constructor-Status} when the body has one of their forms, and
    {!constructor-Unexpected} otherwise. *)

(** {1 The runners' exception} *)

exception Error of error
(** How the runners report failures. The error says what went wrong: an API
    error, a response that could not be decoded, a network error or a
    timeout, a rate limit, or a failure that the platform reports. *)

(** {1 Following pages} *)

type pages_sent
(** The requests that a loop over pages has sent. *)

val first_page : _ Openapi_runtime.op -> pages_sent
(** [first_page op]: [op] is the only request sent. *)

val page_sent : pages_sent -> _ Openapi_runtime.op -> pages_sent
(** [page_sent sent op]: the requests sent, [op] included, for a loop over
    pages that makes its requests itself. Raises {!exception-Error}
    ({!constructor-Page_cycle}) if a request with [op]'s query, in any
    order, was sent already. *)

val follow_page :
  pages_sent ->
  'a Openapi_runtime.page Openapi_runtime.op ->
  'a Openapi_runtime.page ->
  ('a Openapi_runtime.page Openapi_runtime.op * pages_sent) option
(** [follow_page sent op p]: the request for the page after [p]
    ({!Openapi_runtime.next_page}), where [op] returned [p], and the
    requests sent with it; or [None] after the last page. Raises
    {!exception-Error} ({!constructor-Page_cycle}) if that request was sent
    already, by its query, rather than loop forever: the server gave back
    the cursor it was sent ([A], [A]) or that of an earlier page ([A],
    [B], [A]). *)

(** {1 Retries} *)

(** How the runners retry failed requests.

    When an attempt fails, the API's {b retry rules} ({!Retry.type-rules})
    classify the failure, and the client's [verdict], if any (a runner's
    [Client.with_]), may change that verdict. The client's {b retry policy} ({!Retry.type-t}) and the
    request's idempotency then decide whether to try again, and when. A request is {b idempotent} when sending it twice has the same
    effect as sending it once. With the default rules:

    - A rate limit is retried whatever the method, since the request was
      not performed. That is a 429, and with GitHub's rules, a 403 with
      [x-ratelimit-remaining: 0], a [Retry-After] header, or a message
      about a secondary rate limit. The runner waits as long as the server
      asks, with [Retry-After] or until [x-ratelimit-reset]. Without such a
      delay, it waits a minimum delay that doubles at each attempt: the
      retry policy's if it sets one, else 60 s after a message about a
      secondary rate limit, else the API's. Without a minimum either, it
      uses exponential backoff. When the wait would be longer than [max_retry_after], the
      request fails at once with a {!Rate_limited} error, which says when
      the limit resets.
    - A 408, a 5xx, a network error or a timeout is retried only for an
      idempotent request, since the request may have been performed. By
      default, [GET], [PUT] and [DELETE] requests are idempotent, and so
      are requests with an idempotency key. Some APIs' rules count every
      request as idempotent, as Cloudflare's and Anthropic's SDKs do.
    - A 409 is retried only when the API's rules say so, as Cloudflare's
      do.
    - Nothing else is retried. *)
module Retry : sig
  type t = {
    max_retries : int;
        (** How many times a request is retried after the first attempt. *)
    initial_delay : float;
        (** The delay before the first retry with backoff, in seconds. *)
    max_delay : float;
        (** The longest delay between two attempts with backoff, in seconds. *)
    max_retry_after : float;
        (** The longest wait the runner accepts, in seconds: for a delay
            the server asks for, with [Retry-After] or a rate limit's
            reset, or for the minimum delay after a rate limit. The runner
            waits the whole delay, without shortening it at random. When
            the wait would be longer, the request fails instead. The
            default is 60 s. *)
    rate_limit_delay : float option;
        (** The minimum delay after a rate limit for which the server gives
            no delay, in seconds. It doubles at each attempt, and 0 means
            backoff. [Some d] overrides the delay that the response calls
            for ({!verdict}) and the API's ({!type-rules}); [None] keeps
            them. *)
    max_elapsed : float option;
        (** The longest a call may take, retries included, in seconds,
            from its first attempt: a retry whose delay would end once it
            has passed is not made, and each attempt's timeout is cut to
            the time left. [poll] sets it to the time left before its
            deadline. [None], the default, sets no limit. *)
  }
  (** A retry policy: how many times to retry, and how long to wait. The
      client chooses it, while the API gives its retry rules
      ({!type-rules}).

      With backoff, the delay starts at [initial_delay] and doubles at
      each retry, up to [max_delay]. Some {b jitter} spreads the retries
      of several clients: each delay is shortened at random, by up to a
      quarter. *)

  val default : t
  (** The default policy: 2 retries, with backoff from 0.5 s up to 8 s; a
      server's delay honoured up to 60 s; the API's minimum delay after a
      rate limit. *)

  val none : t
  (** No retries: {!default} with [max_retries = 0]. *)

  val make :
    ?max_retries:int ->
    ?initial_delay:float ->
    ?max_delay:float ->
    ?max_retry_after:float ->
    ?rate_limit_delay:float ->
    ?max_elapsed:float ->
    unit ->
    t
  (** [make ()] is {!default} with the values given replaced, as in
      [make ~max_retries:5 ~max_delay:30. ()]. Raises [Invalid_argument]
      if a value is negative. *)

  (** {2 The API's retry rules} *)

  (** How a failed response is retried. *)
  type verdict =
    | Fail  (** Not retried. *)
    | Retry of { delay : float option; safe : bool }
        (** Retried after [delay], the server's, or else after backoff.
            When [safe] is true, the request was not performed and is
            retried whatever its method. Otherwise, it is retried only if
            it is idempotent. *)
    | Rate_limit of {
        delay : float option;
        reset : float option;
        minimum : float option;
      }
        (** A rate limit, so the request was not performed. It is retried
            after [delay], the server's. Without one, the runner waits a
            minimum delay that doubles at each attempt: the policy's
            [rate_limit_delay] if set, else [minimum], which the response
            calls for, else the API's [rate_limit_delay]. GitHub's
            secondary limits call for 60 s. [reset] is when the limit
            resets, in seconds since the epoch. The runner reports the
            failure as a {!Rate_limited} error. *)

  type rules = {
    classify :
      now:float ->
      status:int ->
      headers:(string * string) list ->
      string ->
      verdict;
        (** The verdict on a response that {!of_http} rejects, from its
            status, headers and body: an error status, or a 2xx response
            that fails to decode. [now] is the current time, in seconds
            since the epoch, or [nan] when the caller has no clock
            ({!decode}): times computed from it are then [nan], which
            {!decode} leaves out, and the verdict should not depend on
            it otherwise. *)
    rate_limit_delay : float;
        (** The minimum delay after a rate limit for which neither the
            server nor the verdict gives a delay, in seconds. It doubles at
            each attempt, and 0 means backoff. GitHub's is 60 s. *)
    retry_all_methods : bool;
        (** Whether every request is idempotent, not only [GET], [PUT] and
            [DELETE] ones. A failure that may have been performed is then
            retried whatever the method, as Cloudflare's and Anthropic's
            SDKs do. *)
    idempotency_key : string option;
        (** A header that takes an idempotency key, such as Stripe's
            [Idempotency-Key]. The runners then send a new key with each
            [POST] and [PATCH], the same for all its attempts, unless the
            request already has one, and count these requests as
            idempotent. [upload] sends no key. *)
  }
  (** An API's retry rules ({!API.retry_rules}): how its failures are
      classified, and which requests may be sent again.

      For example, these rules retry a 409 and count every request as
      idempotent, as Cloudflare's SDKs do:
      {[
        let rules =
          {
            Openapi_runner.Retry.default_rules with
            classify = Openapi_runner.Retry.classify ~conflict:true;
            retry_all_methods = true;
          }
      ]} *)

  val classify :
    ?conflict:bool ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** The default classification:
      - A 429 is a {!Rate_limit}. A 403 is not, since most APIs answer
        permission errors with it: see {!forbidden_rate_limits}. The delay
        is the server's: [Retry-After] or [retry-after-ms], or else a
        second after [x-ratelimit-reset] when [x-ratelimit-remaining] is 0,
        or is missing from a 429. [x-ratelimit-reset] is in seconds since
        the epoch, or in seconds from now for values before 2001. Without
        them, [RateLimit-Reset] and [RateLimit-Remaining], as the IETF
        draft names them, count the same. This reads the reset as the time
        when requests can be sent again; Hetzner's is the time when all of
        them are back, after up to an hour, while one comes back each
        second, so its SDK does not read these headers. Without a delay,
        a message about a secondary rate limit sets [minimum] to 60 s, as
        GitHub asks, whatever the API's [rate_limit_delay].
      - A 408 or a 5xx is [Retry { safe = false }], with the delay of
        [Retry-After].
      - A 409 is [Retry { safe = true }] with [~conflict:true]. The default
        is [false], since a 409 is a conflict in most APIs, such as
        GitHub's or Google's, but Cloudflare's SDKs retry it.
      - Anything else is {!Fail}. *)

  val forbidden_rate_limits :
    (now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict) ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** [forbidden_rate_limits base] classifies as [base] does, except that a
      403 with signs of a rate limit is a {!Rate_limit}, with the delays of
      {!val-classify}. The signs are GitHub's: [x-ratelimit-remaining: 0],
      a [Retry-After] or [retry-after-ms] header, or a message about a
      secondary rate limit or abuse detection. For example, [{ rules with
      classify = forbidden_rate_limits rules.classify }]. *)

  val retry_error_codes :
    string list ->
    (now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict) ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** [retry_error_codes codes base] classifies as [base] does, but
      retries a 4xx that [base] fails when the error's code (the [code] of
      [{"error": {"code": C, ...}}]) is one of [codes], as a request that
      was not performed, whatever its method, after the server's
      [Retry-After] if any. Hetzner answers a change made meanwhile with
      [409 {"error": {"code": "conflict", ...}}], and asks to retry it,
      but a 409 [uniqueness_error] would fail again:
      [retry_error_codes ["conflict"] (classify ~conflict:false)]. *)

  val should_retry_header :
    string ->
    (now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict) ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** [should_retry_header name base] classifies as [base] does, unless the
      response has a header [name] that says whether to retry, as Stripe's
      [Stripe-Should-Retry]: [false] is {!Fail} whatever the status, and
      [true] is [Retry { safe = true }], or a {!Rate_limit} for a rate
      limit. For example, Stripe's SDKs retry as
      [should_retry_header "Stripe-Should-Retry" (classify ~conflict:true)]
      does. *)

  val graphql_rate_limit_codes : string list
  (** The error codes by which GraphQL APIs report a rate limit:
      [RATE_LIMITED], GitHub's [type]; [RATELIMITED], Linear's
      [extensions.code]; and [THROTTLED], Shopify's. *)

  val graphql_rate_limits :
    ?codes:string list ->
    (now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict) ->
    now:float ->
    status:int ->
    headers:(string * string) list ->
    string ->
    verdict
  (** [graphql_rate_limits base] classifies as [base] does, except that a
      2xx GraphQL response that reports a rate limit is a {!Rate_limit}.
      Such a response has an error whose code is one of [codes], by default
      {!graphql_rate_limit_codes}, or has errors and
      [x-ratelimit-remaining: 0], as GitHub sends, or has an error whose
      message is about a secondary rate limit or abuse detection, as
      GitHub's secondary limits do. An error's code is its
      [extensions.code], or else its [type]. The delay is [Retry-After]'s,
      or else the time until [x-ratelimit-reset], or until the reset of
      Linear's budget that is spent, [x-ratelimit-requests-reset] or
      [x-ratelimit-complexity-reset], in milliseconds, except after a
      secondary limit with requests remaining, where it is at least 60 s.
      A rate limit that [base] finds, such as a 429, is also given the
      reset of Linear's spent budget when [base] gives none.
      After
      Shopify's [THROTTLED], it is the time that the bucket takes to hold
      the query's cost again, from the response's [extensions.cost]: its
      [requestedQueryCost], and its [throttleStatus]'s
      [currentlyAvailable] points, restored at [restoreRate] a second.

      The runners classify a 2xx response only when it fails to decode.
      GitHub's SDK uses these rules, and so does graphql-gen's
      [Graphql_select_openapi.classify]. *)

  val github_rules : rules
  (** GitHub's rules: [{ default_rules with classify =
      forbidden_rate_limits default_rules.classify; rate_limit_delay =
      60. }]. A 403 can be a rate limit, and the runner waits at least 60 s
      after a rate limit without a delay. *)

  val default_rules : rules
  (** The default rules: {!val-classify}, where a 403 is not a rate limit;
      backoff after a rate limit without a delay; a failure that may have
      been performed retried only for idempotent requests; no idempotency
      key. *)

  val transport : verdict
  (** The verdict on a network error or a timeout: [Retry { delay = None;
      safe = false }], since the request may have been performed. *)

  val not_sent : verdict
  (** The verdict on a network error that a runner knows left the request
      unperformed: no byte of it was sent (the connection failed first),
      or the server refused it without processing it (HTTP/2's
      REFUSED_STREAM, or a GOAWAY before its stream). [Retry { delay =
      None; safe = true }]: retried after backoff, whatever its method. *)

  val idempotent_method : meth -> bool
  (** Whether a method is idempotent: true for [GET], [PUT] and [DELETE],
      false for [POST] and [PATCH]. *)

  val prepare :
    ?rules:rules ->
    ?idempotent:bool ->
    'a op ->
    http_request ->
    http_request * bool
  (** [prepare op r] gets the request [r] of the operation [op], made by
      {!to_http}, ready for its first attempt. It returns the request to
      send at every attempt, with a new idempotency key if the rules take
      one, and whether the request is idempotent. That is [idempotent] if
      given, the caller's choice; else the operation's [idempotent]; else
      true when the request has an idempotency key, when the rules count
      every request as idempotent, or when its method is idempotent.
      [rules] defaults to {!default_rules}. *)

  val decode :
    ?rules:rules ->
    ?now:float ->
    headers:(string * string) list ->
    'a op ->
    status:int ->
    string ->
    [ `Ok of 'a | `Error of error * verdict ]
  (** [decode ~headers op ~status body] decodes a response as {!of_http}
      does. On a failure, it also gives the rules' verdict, and the error
      is a {!Rate_limited} when the verdict is a rate limit. [rules]
      defaults to {!default_rules}.

      [now] is the current time, in seconds since the epoch, which the
      times of a rate limit may need. Code that does not wait, and has no
      clock, leaves it out: the verdict and the error then leave out what
      depends on it, a delay that the server gives as a date, a reset
      given in seconds from now, and the delay until a reset. *)

  val failure :
    ?rules:rules ->
    ?now:float ->
    headers:(string * string) list ->
    status:int ->
    string ->
    error * verdict
  (** [failure ~headers ~status body] is the error for a response that
      failed, whatever the operation, and the rules' verdict. For a
      redirect, it is a {!constructor-Redirected} error, and for another
      2xx or 3xx status an {!constructor-Unexpected} error, both with the
      verdict {!Fail}. [now] is as {!decode}'s. *)

  val retryable : rules -> status:int -> bool
  (** [retryable rules ~status] is whether [rules] retry a response with
      the status [status], without headers or body: whether their verdict
      is a [Retry] or a [Rate_limit]. Code that drives its own retries,
      such as Google's resumable uploads, asks it. A [Retry] that is not
      [safe] is retried only for an idempotent request ({!decide}). *)

  val decide :
    t -> rules -> idempotent:bool -> attempt:int -> verdict -> float option
  (** [decide policy rules ~idempotent ~attempt verdict] is the delay
      before the next attempt, after attempt number [attempt], counted from
      1, failed with [verdict]. It is [None] to give up: after the last
      retry; after a failure that may have been performed, when the request
      is not idempotent; and when the server's delay or the rate limit's
      minimum delay is longer than [max_retry_after]. *)

  val decide_within :
    t ->
    rules ->
    idempotent:bool ->
    attempt:int ->
    time_left:float option ->
    verdict ->
    float option
  (** [decide_within policy rules ~idempotent ~attempt ~time_left verdict]
      is {!decide}'s delay, if the next attempt then starts within
      [time_left], what is left of the call's [max_elapsed] ([None]
      without it), and [None] otherwise: how the runners decide. *)

  val retry_after : ?now:float -> (string * string) list -> float option
  (** [retry_after headers] is the delay the server asks for, in seconds:
      [retry-after-ms], in milliseconds, or else [Retry-After], in seconds,
      decimals allowed, or as an HTTP date. An HTTP date needs [now], the
      current time in seconds since the epoch. *)

  val http_date : string -> float option
  (** [http_date s] reads an HTTP date such as [Sun, 06 Nov 1994 08:49:37
      GMT], or one of RFC 9110's two obsolete forms, in seconds since the
      epoch. *)

  val delay : t -> attempt:int -> retry_after:float option -> float option
  (** [delay policy ~attempt ~retry_after] is the delay before retrying
      after attempt number [attempt], counted from 1, failed with an error
      that may be retried. It is [None] to give up after the last retry.
      When the server asked for a delay, [retry_after], it is that delay if
      it is at most [max_retry_after], and [None] otherwise. Without one,
      it is backoff with jitter. *)

  val timed_out : float -> error
  (** [timed_out timeout] is the {!Transport} error of an attempt that
      timed out after [timeout] seconds. *)

  val cut : float -> float option -> float
  (** [cut timeout time_left] is an attempt's timeout: [timeout], but no
      more than the time left of its call's budget ({!field-max_elapsed}),
      if any. *)
end

(** {1 Waiting for a job}

    The arithmetic of the runners' [poll], which sends a request again and
    again until its answer says that a job is done, such as a batch of
    messages or a long-running operation. *)

module Poll : sig
  type backoff = {
    initial : float;  (** Seconds before the second request. *)
    multiplier : float;  (** The delay is multiplied by this at each request. *)
    max_delay : float;  (** The longest delay between two requests. *)
  }
  (** The delays between the requests. *)

  val default_backoff : backoff
  (** 1 s, times 1.5 at each request, up to 20 s. *)

  val no_delay : backoff
  (** No delay: for a request that itself waits until the job is done or
      some time has passed, such as Google Compute Engine's [wait]. *)

  val delay : backoff -> attempt:int -> float
  (** The delay after request number [attempt] (from 1): exponential, with
      jitter (75% to 100% of it). *)

  val timeout :
    ?deadline:float ->
    ?min_timeout:float ->
    started:float ->
    now:float ->
    float ->
    float
  (** [timeout ?deadline ~started ~now t] is the timeout of the next
      request: [t], but no more than the time left before [deadline]
      seconds after [started], nor less than [min_timeout] (1 s by
      default). *)

  val retry :
    ?deadline:float ->
    ?min_timeout:float ->
    started:float ->
    now:float ->
    Retry.t ->
    Retry.t
  (** [retry ?deadline ~started ~now r] is the retry policy of the next
      request: [r], whose time budget ({!Retry.field-max_elapsed}) is cut
      to the time left before the deadline, but not below [min_timeout],
      as {!timeout}. So no retry starts once the deadline has passed. *)

  val failed :
    ?deadline:float ->
    started:float ->
    now:float ->
    path:string ->
    error ->
    error
  (** [failed ?deadline ~started ~now ~path e] is the error of a poll
      whose request failed with [e]: {!constructor-Poll_timeout} if no
      response came ({!constructor-Transport} or {!constructor-Not_sent},
      such as the timeout that {!timeout} cut to the time left) and the
      deadline has passed, [e] otherwise. A response that came, such as a
      404, stays an error of its own. *)

  (** The runners' [poll], once for any monad: the runners' [poll] is
      this loop, and so can be an SDK's that sends its requests itself.
      [Io] is the monad, whose [catch] must catch failures of [fail] (with
      Async, through a monitor). *)
  module Make (Io : sig
    type 'a t

    val return : 'a -> 'a t
    val bind : 'a t -> ('a -> 'b t) -> 'b t
    val fail : exn -> 'a t
    val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
  end) : sig
    val poll :
      sleep:(float -> unit Io.t) ->
      now:(unit -> float) ->
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:backoff ->
      ?first:'a ->
      ?no_response:(exn -> bool) ->
      path:string ->
      send:(timeout:(float -> float) -> retry:(Retry.t -> Retry.t) -> 'a Io.t) ->
      ('a -> 'b option) ->
      'b Io.t
    (** [poll ~sleep ~now ~path ~send ready] waits for a job as the
        runners' [poll] do: [send ~timeout ~retry] sends one request,
        with its timeout and retry policy passed through [timeout] and
        [retry], which cut them to the time left before [deadline]
        ({!val-timeout}, {!val-retry}); [ready] of its answer says whether
        the job is done. [sleep] and [now] are the runner's, in seconds;
        [path] names the job in {!constructor-Poll_timeout}. A failure of
        [send] becomes [Poll_timeout] when the deadline has passed and
        [no_response] says that no response came, as for the timeout that
        [timeout] cut to the time left; others go through. By default,
        [no_response] recognises {!exception-Error} with
        {!constructor-Transport} or {!constructor-Not_sent}
        ({!val-failed}); an SDK whose [send] raises exceptions of its own
        gives its own. *)
  end

  val next :
    ?deadline:float ->
    backoff ->
    started:float ->
    now:float ->
    attempt:int ->
    [ `Sleep of float | `Timeout of float ]
  (** After request number [attempt], whose answer said that the job is not
      done: [`Sleep d] to send it again after [d] seconds (no later than
      the deadline, so that the last request is made at the deadline), or
      [`Timeout waited] once the deadline has passed. *)
end

(** {1 Streamed responses}

    How the runners' [stream_with] reads a body that comes piece by piece, such
    as server-sent events or JSON Lines. *)

(** {2 Deadlines}

    How the runners' [download] and [stream_with] keep to a [deadline]: a
    time limit for the whole call, its retries and its body. *)

module Deadline : sig
  type t
  (** A call's deadline. *)

  val make : now:float -> path:string -> float option -> t option
  (** [make ~now ~path d] is the deadline [d] seconds after [now], of a
      request to [path]; [None] without [d]. *)

  val at : t -> float
  (** When it passes. *)

  val error : t -> now:float -> error
  (** The {!constructor-Deadline} error at [now]. *)

  val passed : t option -> now:float -> bool
  (** Whether the deadline has passed at [now]. *)

  val retry : t option -> Retry.t -> Retry.t
  (** The retry policy cut to the deadline: its time budget
      ({!Retry.field-max_elapsed}) is no more than the deadline's, so no
      retry starts after it. *)

  val failed : t option -> now:float -> error -> error
  (** [failed d ~now e] is the error of a call that failed with [e]:
      {!constructor-Deadline} if no response came ([Transport] or
      [Not_sent]) and the deadline has passed, else [e]. *)
end

module Stream : sig
  type ('item, 'result) t = {
    feed : string -> 'item list;
        (** [feed chunk] is the items that [chunk], the next piece of the
            body, completes. A chunk may end anywhere, even within an
            item. The runners also call [feed ""] before they read the
            next piece, so that a decoder that keeps an error until the
            items before it are given can raise it then. *)
    finish : unit -> 'item list;
        (** [finish ()] is the last items, once the body has ended, such as
            a last line without its newline. *)
    result : unit -> 'result;
        (** [result ()] is what the items build, once [finish] has been
            called: a message rebuilt from its pieces, say. It may raise,
            such as when the body ended before an item that says it is
            complete. *)
  }
  (** A decoder of a streamed body, with no I/O: it cuts the body into
      items, and builds a result from them. Each decoder reads one body:
      the runners' [stream_with] takes a function that makes a new one. A
      decoder raises {!Error} when the body is not what it expects, as an
      [Unexpected] error with status 200, or with the API's own error when
      the stream reports one. *)

  val default_max_size : int
  (** 16 MiB: the longest event or line that the decoders below accept by
      default. *)

  val sse :
    ?stop:string ->
    ?max_size:int ->
    ?too_long:(int -> exn) ->
    ?partial:[ `Give | `Fail ] ->
    ?unterminated:(Openapi_runtime.Sse.event -> 'item option) ->
    (Openapi_runtime.Sse.event -> 'item option) ->
    ('item, bool) t
  (** [sse item] cuts the body into server-sent events
      ({!Openapi_runtime.Sse}), and gives those that [item] keeps. Lines
      may end with LF, CRLF or CR, comments and a byte order mark are
      skipped, and an event's [data:] lines are joined with newlines.

      With [stop], an event whose data is [stop], such as OpenAI's
      [[DONE]], ends the stream: it is not given to [item], nor is
      anything after it. The result is whether [stop] came, false without
      [stop].

      A last event that the body ends without a blank line is given, or,
      with [~partial:`Fail], raises {!Error}: for an API that always ends
      its events, a body that stops in the middle of one has been cut.
      [unterminated], if given, takes that event in place of [item], such
      as to word an error that says the body was cut. An event longer
      than [max_size] bytes ({!default_max_size}), such as from a server
      that never ends it, raises [too_long max_size], by default an
      {!Error}; an exception of the program's own goes through the
      runners as it is.

      When [item] raises, or an event is too long, the items before it
      in the chunk are given first: the error is kept for the next call
      to [feed], [finish] or [result]. The runners call [feed ""] before
      they read the next piece of the body, which raises it then. *)

  val sse_json :
    ?stop:string ->
    ?max_size:int ->
    ?too_long:(int -> exn) ->
    ?partial:[ `Give | `Fail ] ->
    'a Jsont.t ->
    ('a, bool) t
  (** [sse_json codec] is {!sse} with each event's data decoded with
      [codec]. An event whose data is empty or blank, which a lone
      [data:] line makes, is skipped. Data that does not decode raises
      {!Error}, which says when the event is the last one, cut.

      An API that reports an error in the middle of a stream, as an event
      of its own, can decode its events to a variant, and raise from
      [on_item] or from its result when the error comes. *)

  val json_lines :
    ?max_size:int -> ?too_long:(int -> exn) -> 'a Jsont.t -> ('a, unit) t
  (** [json_lines codec] cuts the body into lines, each decoded with
      [codec], as JSON Lines: a line may end with LF or CRLF, blank lines
      are skipped, and the last line need not end with a newline. A line
      that does not decode raises {!Error}, and one longer than
      [max_size] bytes ({!default_max_size}) raises [too_long max_size],
      as with {!sse}, once the items before it have been given. *)

  val map : ('r -> 's) -> ('i, 'r) t -> ('i, 's) t
  (** [map f d] is [d] with its result changed by [f]. *)

  val fold : ('acc -> 'i -> 'acc) -> 'acc -> ('i, 'r) t -> ('i, 'acc * 'r) t
  (** [fold f init d] is [d] whose result is also what [f] builds from
      its items, as they come, from [init]. *)
end

(** {1 Redirects} *)

(** How the runners follow redirects.

    The runners follow redirects themselves, never their backends, so that
    they all behave the same, as GitHub asks. A 301, 302, 307 or 308 keeps
    the method and the body, and a 303 becomes a [GET] without a body. A
    runner follows at most {!Redirect.max} redirects in a row, and sends
    the credentials along only when the redirect stays on the same
    {b origin}: the same scheme, host and port. It never follows a redirect
    from [https] to [http], which would send the request in clear. Each
    redirect is logged as a {!Log.Redirect} event, and does not count as a
    retry. The rules are navette-kit's ([Navette_kit.Redirect]), which
    httpc's sessions follow too.

    [run], [fold_pages], [all] and [download] follow redirects by default.
    [run], [fold_pages] and [all] do not when the operation's response is
    [Raw]: such an operation only answers with a redirect, whose
    [Location] is the answer, as GitHub's downloads do. [exchange] does
    not follow them, and [upload] never does, since its body is a stream
    that cannot be sent again. A runner's [Client.with_ ~follow_redirects]
    changes the default, but for [upload]. A redirect that is not followed fails with a
    {!constructor-Redirected} error, with the [Location] it gave.

    With [openapi-lwt-js] in a browser, fetch hides redirects, which then
    fail. In Node.js, fetch gives the redirect itself, which the runner
    follows. Cloudflare's workerd is documented to do the same. *)
module Redirect : sig
  val max : int
  (** The most redirects a runner follows in a row: 5. *)

  val resolve : base:string -> string -> string option
  (** [resolve ~base reference] is the absolute URL of the [Location]
      [reference], which may be relative to [base], the request's URL. The
      fragment is dropped. It is [None] unless [base] and the result are
      valid [http] or [https] URLs: without userinfo, spaces or control
      characters, and with a host and a valid port. *)

  val same_origin : string -> string -> bool
  (** [same_origin a b] is whether the URLs [a] and [b] have the same
      scheme, host and port. Hosts are compared in any case, and a missing
      port is the scheme's default. It is [false] if either is not a valid
      [http] or [https] URL, as {!resolve} says. *)

  val credentials : auth -> string list
  (** [credentials auth] is the list of headers dropped on a redirect to
      another origin, in lowercase: [authorization],
      [proxy-authorization], [cookie], and the headers of [Headers]
      credentials. *)

  val next :
    ?credentials:string list ->
    http_request ->
    status:int ->
    headers:(string * string) list ->
    http_request option
  (** [next r ~status ~headers] is the request that a response to [r]
      redirects to, or [None] if the response is not a redirect.

      A redirect is a 301, 302, 303, 307 or 308 with a [Location] to an
      [http] or [https] URL, as {!resolve} reads it. A 308 without
      [Location], as Google's resumable uploads answer, is not one, nor a
      redirect to another scheme such as [file:], from [https] to [http], or
      to a [Location] that {!resolve} refuses: these fail with a
      {!constructor-Redirected} error instead. So does a redirect to another
      origin of a request with a body: the body may hold a secret, such as
      an OAuth client secret, that a wrong host name would send to a
      stranger.

      The next request is [r] at the new URL. After a 303, it is a [GET]
      without a body, nor the headers that describe the body, unless [r]
      is a [GET] or [HEAD] already. On a redirect to another origin, it
      drops the headers whose name contains one of [credentials], by default
      those of [credentials (Headers [])]. *)

  val too_many : status:int -> error
  (** [too_many ~status] is the {!Unexpected} error after more than {!max}
      redirects in a row, where [status] is the last redirect's. *)

  val follows : 'a op -> bool
  (** [follows op] is whether [run] follows redirects by default: unless
      the operation's response is [Raw]. *)
end

(** {1 Pacing} *)

(** How fast a client sends requests.

    An API's [Api] module can {b pace} requests ({!API.pacing}): cap how
    many are in flight at once, how many of them are mutations, and how
    often a mutation starts. A {b mutation} is a request with any method
    but [GET], [HEAD] and [OPTIONS], unless its operation says otherwise
    with its [mutation] field ({!Openapi_runtime.type-op}): a GraphQL
    query, sent with [POST], is not one. It can also space all requests,
    for an API that limits how many it takes each second. Nothing is paced
    by default. GitHub asks for requests to be sent in series, and for
    mutations to be at least a second apart. A client can be given a
    pacing of its own ([Client.make ~pacing]).

    Each attempt is paced, retries and redirects included. The time spent
    waiting does not count in the timeout. *)
module Pacing : sig
  type t = {
    max_concurrent : int option;
        (** The most requests in flight at once, or [None] for no limit. *)
    max_concurrent_mutations : int option;
        (** The most mutations in flight at once, or [None] for no limit. *)
    interval : float;
        (** The least time between the starts of two requests, in seconds,
            or 0: [1. /. n] for at most [n] requests a second. *)
    mutation_interval : float;
        (** The least time between the starts of two mutations, in seconds, or 0. *)
  }

  val none : t
  (** No limit. *)

  val make :
    ?max_concurrent:int ->
    ?max_concurrent_mutations:int ->
    ?interval:float ->
    ?mutation_interval:float ->
    unit ->
    t
  (** [make ()] paces requests with the limits given, and no other.
      Raises [Invalid_argument] if a count is less than 1 or the interval
      is negative. *)

  val per_second : ?max_concurrent:int -> float -> t
  (** [per_second n] starts at most [n] requests a second, evenly spaced,
      as an API that limits the requests of each second wants: Resend
      allows a few a second, Discord fifty. Raises [Invalid_argument] if
      [n] is not positive. *)

  val mutating : string -> bool
  (** [mutating meth] is whether a request with the method [meth] is a
      mutation: any method but [GET], [HEAD] and [OPTIONS], in any
      case. *)

  type schedule
  (** When the next request, and the next mutation, may start. A schedule
      may be shared between domains. *)

  val schedule : unit -> schedule
  (** A schedule where a request may start at once. *)

  val reserve : t -> schedule -> mutation:bool -> now:float -> float
  (** [reserve pacing s ~mutation ~now] is how long to wait, from [now],
      before starting a request, a mutation or not. It reserves that
      start: the next request may start [interval] seconds later, and the
      next mutation [mutation_interval] seconds later. *)
end

(** {1 Polling and conditional requests} *)

val poll_interval : (string * string) list -> float option
(** [poll_interval headers] is GitHub's [X-Poll-Interval], in seconds,
    from a response's headers: how long to wait before polling for
    notifications or events again. A runner's [Client.with_ ~on_response]
    gives a response's headers. *)

(** A response cache, for conditional requests.

    A client made with a cache, as in [Client.make ~cache], sends
    {b conditional requests}. When it has stored the answer to a [GET],
    with an [ETag] or a [Last-Modified] header, it sends that request again
    with [If-None-Match] or [If-Modified-Since]. If the server replies
    [304 Not Modified], the runner decodes the stored answer, its headers
    updated by the 304's, as if the server had sent it again. It logs the
    response as a {!Log.Response} event with [cached] set. GitHub does
    not count such replies against its primary rate limit, for requests
    with credentials.

    Entries are keyed by method, URL, and a digest of every request header,
    credentials and [Accept] included, so different users and different
    representations never share one. Only 2xx responses with an [ETag] or a
    [Last-Modified] header are stored, and not those with [Cache-Control:
    no-store]. A request that already has [If-None-Match] or
    [If-Modified-Since] does not use the cache. A stored response is only
    used after a 304. [run], [fold_pages] and [all] use the cache, but not
    [download], [exchange] or [upload]. *)
module Cache : sig
  type entry = { status : int; headers : (string * string) list; body : string }
  (** A stored response: its status, headers and body. *)

  type t = { find : string -> entry option; add : string -> entry -> unit }
  (** A store of entries, by key. Keys are opaque strings. A store must be
      safe to share between the users of a client, which can be several
      domains with Eio. *)

  val lru : ?size:int -> ?max_body:int -> unit -> t
  (** [lru ()] is a store in memory of at most [size] entries, by default
      256, which drops the least recently used first. It stores no body of
      more than [max_body] bytes, by default 1 MiB. On OCaml 5, a mutex
      protects it. On OCaml 4.14, nothing does: use it from one thread
      only, as the runners do. *)

  val key : http_request -> string
  (** [key r] is the key of the request [r]. It holds the method and the
      URL with its query, and an MD5 digest of all the headers. MD5 does
      not resist deliberate collisions: do not share a store between users who
      do not trust each other. Credentials carried in the URL, such as an
      API key in a query parameter, appear in the key in clear: mind it if
      the store is persisted or shared. *)

  val prepare :
    t option ->
    http_request ->
    http_request
    * (status:int ->
      headers:(string * string) list ->
      string ->
      (int * (string * string) list * string) * bool)
  (** [prepare cache r] is the request to send, with the conditional
      headers when the cache has an answer, and a function that takes the
      response. That function stores what it may, and gives the response
      to decode, the stored one after a 304, and whether it came from the
      cache. *)
end

(** {1 Logs and settings} *)

(** What the runners report to a logger.

    A {b logger} is a function that receives {!Log.event}s: requests,
    responses, retries, failures and redirects. The events never contain
    request headers, which hold the credentials. Of the response headers,
    they keep the rate-limit headers and request ids only. *)
module Log : sig
  type event =
    | Request of {
        meth : string;
        url : string;
        attempt : int;
        body : string option;
            (** The body, unless there is none, it is streamed, or it holds
                secrets ({!Openapi_runtime.op.secret}). *)
      }  (** A request about to be sent, where [attempt] counts from 1. *)
    | Response of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        duration : float;  (** In seconds. *)
        headers : (string * string) list;
            (** The response's rate-limit headers and request ids
                ({!rate_limit_headers}), for example to slow down when
                [x-ratelimit-remaining] runs low. *)
        cached : bool;
            (** Whether the response is a 304 answered from the client's cache ({!Cache}). *)
        body : string option;
            (** The body as received: decompressed where the backend
                decompresses it, and, for a 304 answered from the cache,
                the 304's. A streamed response has none, unless it is an
                error, whose body is read up to what the error keeps. The
                response to an operation whose bodies hold secrets has none
                ({!Openapi_runtime.op.secret}). *)
      }  (** A response received. *)
    | Retry of {
        meth : string;
        url : string;
        attempt : int;
        delay : float;
        error : error;
      }  (** A failed attempt, retried after [delay] seconds. *)
    | Failure of { meth : string; url : string; attempt : int; error : error }
        (** A failure, after the last attempt. *)
    | Redirect of {
        meth : string;
        url : string;
        attempt : int;
        status : int;
        location : string;
      }  (** A redirect followed, to [location], an absolute URL. *)

  val pp : Format.formatter -> event -> unit
  (** Prints an event on one line, for people, without its body. *)

  (** {2 Bodies}

      Request and response events carry their bodies, which may hold
      secrets, such as Stripe's [client_secret]. Only the [trace] level of
      {!from_env} prints them: it is for debugging, not for production
      logs. A logger of one's own that keeps bodies should be just as
      careful.

      An operation can say that its bodies hold secrets
      ({!Openapi_runtime.op.secret}): its events then carry none, whatever
      the logger. [openapi-oauth2]'s requests do, since they carry the
      client secret, refresh tokens and assertions, and their responses
      the tokens: a program debugged with [trace] does not print its
      credentials. *)

  val body : event -> string option
  (** The body of a request or response event. *)

  val pp_body : ?limit:int -> Format.formatter -> string -> unit
  (** Prints a body on one line, for people. Text is cut at [limit] bytes
      (4096 by default) between two characters, with its length then,
      and its tabs and line breaks escaped, as [\t], [\n] and [\r]:
      a compact JSON body stays valid JSON. Anything else,
      bytes that are not UTF-8 or other control characters, is printed
      as its length only. *)

  val to_stderr : ?name:string -> ?bodies:bool -> event -> unit
  (** [to_stderr e] prints [e] on stderr, after [name] in brackets, by
      default ["openapi"]. With [bodies] ([false] by default), a body
      that is not empty follows on a line of its own ({!pp_body}). *)

  val from_env :
    ?var:string ->
    ?name:string ->
    ?getenv:(string -> string option) ->
    unit ->
    (event -> unit) option
  (** [from_env ()] is the logger that an environment variable asks for,
      [OPENAPI_LOG] or [var]. With [debug], it prints every event on stderr
      ({!to_stderr}); with [trace], every event and its body, cut at
      4 KB, which may hold secrets; with [info], only retries and
      failures. Otherwise, there is no logger. [getenv] reads the variable, by default with
      [Sys.getenv_opt]. *)

  val resolver :
    (unit -> (event -> unit) option) ->
    (event -> unit) option ->
    (event -> unit) option
  (** [resolver from_env] is a function that returns the logger it is
      given, and without one, the logger [from_env ()] gives. That logger
      is computed once, by the first call without a logger. *)

  val resolve : (event -> unit) option -> (event -> unit) option
  (** The {!resolver} of {!from_env}'s default, [OPENAPI_LOG]. *)

  (** {2 Secrets in URLs}

      URLs may carry credentials in their query: an API key, a signed URL's
      signature, or the [upload_id] of Google's resumable uploads. The
      runners replace the values of the API's list of query parameters
      ({!API.log_redact}) in the URLs of every event, and the userinfo of
      URLs such as [https://user:password@host/]. *)

  val default_redact : string list
  (** The query parameters redacted by default: [key], [api_key], [apikey],
      [access_token], [token], [upload_id], [signature], [sig],
      [x-amz-signature], [x-amz-credential], [x-amz-security-token],
      [x-goog-signature], [x-goog-credential], [client_secret] and
      [password]. *)

  val redact_url : string list -> string -> string
  (** [redact_url names url] is [url] with the value of each query
      parameter named in [names] replaced by [REDACTED]. Names are compared
      in any case, after percent-decoding. A userinfo, such as the
      [user:password] of [https://user:password@host/], is replaced by
      [REDACTED] too, whatever [names]. *)

  val map_url : (string -> string) -> event -> event
  (** [map_url f e] is the event [e] with [f] applied to its URLs, a
      redirect's [location] included. *)

  val redacting :
    string list -> (event -> unit) option -> (event -> unit) option
  (** [redacting names log] is the logger [log], receiving events whose
      URLs are redacted ({!redact_url}), also when [names] is empty. *)

  val without_bodies : (event -> unit) option -> (event -> unit) option
  (** [without_bodies log] is the logger [log], receiving events without
      their bodies: those of requests and responses, and those that the
      errors of [Retry] and [Failure] events keep of an answer ([body] is
      then empty). The runners log the events of an operation whose bodies
      hold secrets ({!Openapi_runtime.op.secret}) through it. The error
      that the call returns keeps its body. *)
end

(** The settings of a runner's client: [Openapi_lwt.Client],
    [Openapi_eio.Client] or [Openapi_async.Client]. *)
module Config : sig
  type t = {
    auth : auth;
    base_url : string option;
        (** A base URL for every request, which overrides the operations'
            own, [op.base_url]. Without it, a request goes to its
            operation's base URL, or else to the API's ({!API.base_url}). *)
    timeout : float;
        (** The timeout of each attempt, in seconds. The default is 60 s. *)
    retry : Retry.t;  (** The retry policy, by default {!Retry.default}. *)
    log : (Log.event -> unit) option;
    user_agent : string option;
        (** An application's name and version, put before the library's in the [User-Agent], such as ["my-app/1.2"]. *)
    allow_http : bool;
        (** Whether requests may go in plain http to any host. Without it,
            the default, an http URL may only name this machine or its
            local link: [localhost], a name that ends in [.localhost], or a
            loopback or link-local address, such as [127.0.0.1], [[::1]] or
            [169.254.169.254]. Its names are not resolved: a name that
            stands for such an address, such as
            [metadata.google.internal], needs [allow_http] too. Other http
            URLs, the first or a redirect's, fail with a [Transport] error,
            without being sent, so that a base URL written [http://] by
            mistake does not send the credentials unencrypted. An emulator
            or a fake API on another host, such as a container's
            [http://pubsub-emulator:8085], needs [allow_http]. *)
  }

  val make :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:Retry.t ->
    ?log:(Log.event -> unit) ->
    ?user_agent:string ->
    ?allow_http:bool ->
    auth ->
    t
  (** [make auth] is the settings with the credentials [auth] and the
      values given. *)
end

(** {1 Code written once for every runner}

    Code that works with every runner, such as the service layers of an
    SDK, is a functor over these signatures. Each runner
    gives its own [Io] and [Runner] modules, as [Openapi_lwt.Io] and
    [Openapi_lwt.Runner]. With [Openapi_eio], [type 'a t = 'a]: the code
    runs in direct style. *)

(** What code written once for every runner needs from an I/O library. *)
module type IO = sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val map : ('a -> 'b) -> 'a t -> 'b t

  val fail : exn -> 'a t
  (** A failure with this exception. *)

  val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
  (** [catch f h] is [f ()], or [h e] if it fails with [e]. *)

  val protect : (unit -> 'a t) -> finally:(unit -> unit) -> 'a t
  (** [protect f ~finally] is [f ()], and then [finally ()], whether [f ()]
      succeeded, failed or was cancelled: an Lwt promise that was
      cancelled, an Eio fibre that was, or a wait of httpc's Async driver
      that was interrupted. [finally] does not wait, so that it can run at
      any of those moments, even in a cancelled fibre: it releases what
      [f] holds, such as a lock, or aborts a download or a stream. It has
      [f ()]'s result, or [finally]'s exception if [finally] raises, which
      replaces even a cancellation: a [finally] should not raise. It is
      httpc's [protect] ([Httpc.Client.S]), which openapi-navette uses as
      it is. *)
end

(** A retry loop, written once for every runner over its {!IO}, for a
    runner's own requests: it applies a {!Retry.t} policy to attempts that
    may fail with any exception, which a function of the caller's
    classifies. An SDK whose requests do not go through the runners'
    [run], such as one that sends a request for each chunk of an upload,
    can retry them with it. *)
module Retry_loop (M : IO) : sig
  val run :
    ?rules:Retry.rules ->
    ?idempotent:bool ->
    ?on_retry:(attempt:int -> delay:float -> exn -> unit) ->
    ?progress:(exn -> bool) ->
    classify:(exn -> Retry.verdict) ->
    retry:Retry.t ->
    sleep:(float -> unit M.t) ->
    now:(unit -> float) ->
    (attempt:int -> time_left:float option -> 'a M.t) ->
    'a M.t
  (** [run ~classify ~retry ~sleep ~now f] is [f ~attempt:1 ~time_left],
      tried again as long as it fails with an exception that [classify]
      says to retry, and that [retry] allows: as {!Retry.decide} says,
      after waiting with [sleep], and as long as the retry starts within
      the policy's [max_elapsed]. [time_left] is what is left of
      [max_elapsed] then, to cut the attempt's own timeout ({!Retry.cut}),
      or [None] without it. The last failure is the call's, the same
      exception.

      [idempotent], false by default, is whether a failure that may have
      been performed ([Retry { safe = false }]) is retried. [rules] gives
      the minimum delay after a rate limit, from its [rate_limit_delay]
      ({!Retry.default_rules} by default). [on_retry] is called before
      each wait, with the attempt that failed, counted from 1. [now] is
      the current time, in seconds.

      [progress e], false by default, is whether the attempt that failed
      with [e] made progress, such as a download that read part of its
      body, to go on from where it stopped: the failed attempt then
      counts as the first, and the retry waits as after it, with the
      whole of [max_elapsed] again.

      A [Retry] verdict waits as the server asked, or else with backoff,
      while a [Rate_limit] without a delay waits a minimum delay that
      doubles at each attempt ({!Retry.verdict}): to keep a backoff, an
      SDK's [classify] gives [Retry { delay = None; safe = true }] for a
      failure that was not performed. *)
end

(** The reading of a streamed body, written once for every runner over its
    {!IO}: the runners' [with_stream] and [stream_with] use it, and so can
    an SDK's own runner, or a test's runner that plays scripted answers.

    A reader takes a function that reads the next piece of the body, and a
    {!Stream.t} decoder. {!Stream_reader.first} reads up to the first
    item, within the attempt, so that a failure before it can be retried;
    then {!Stream_reader.next} gives the items, one at a time. Once a call
    to [next] has failed, the
    reader keeps the failure, and every later call fails with it again. *)
module Stream_reader (M : IO) : sig
  type ('i, 'r) t
  (** A stream being read, with items of type ['i] and a result of type
      ['r]. *)

  val make :
    ?on_fail:(exn -> exn) ->
    ?on_item:(unit -> unit) ->
    ?before:(unit -> exn option) ->
    read:(unit -> string option M.t) ->
    ('i, 'r) Stream.t ->
    ('i, 'r) t
  (** [make ~read d] reads the body with [read], which gives its next
      piece, or [None] at its end, and decodes it with [d]. Nothing is
      read until {!first} or {!next}.

      - [on_fail e] is the failure kept when a call to {!next} fails with
        [e], such as [e] with more context. It may also close the body.
      - [on_item ()] is called each time {!next} gives an item.
      - [before ()], called by each {!next} that would read, is a failure
        to give instead, such as the call's deadline that has passed. *)

  val of_result :
    ?on_fail:(exn -> exn) -> ?before:(unit -> exn option) -> 'r -> ('i, 'r) t
  (** [of_result r] is a reader with no items and the result [r], for a
      response decoded whole. *)

  val first : ('i, 'r) t -> unit M.t
  (** [first r] reads until the decoder gives its first item, or the body
      ends. It fails as the read or the decoder does, and does not keep
      that failure: before any item, the attempt can be retried. *)

  val next : ('i, 'r) t -> 'i option M.t
  (** [next r] is the next item, or [None] once the body has ended, or
      once {!close} has been called, even while a read waits. *)

  val result : ('i, 'r) t -> 'r option
  (** [result r] is the decoder's result, once {!next} has given [None] at
      the end of the body. *)

  val abort : ('i, 'r) t -> exn -> unit
  (** [abort r e] makes [r] fail with [e], unless it has failed already:
      the next {!next} fails with it, as does one that waits for a read
      that [e]'s cause interrupts, such as a timeout that closes the
      body. *)

  val failed : ('i, 'r) t -> exn option
  (** [failed r] is the failure that [r] keeps, if any. *)

  val active : ('i, 'r) t -> bool
  (** [active r] is whether [r] may still give an item: it is not closed,
      has not failed, and has items left or a body to read. *)

  val close : ('i, 'r) t -> unit
  (** [close r] stops [r]: {!next} gives [None] from then on. The body is
      the caller's to close. *)

  val with_retries :
    ?rules:Retry.rules ->
    ?idempotent:bool ->
    ?on_retry:(attempt:int -> delay:float -> exn -> unit) ->
    ?close:bool ->
    classify:(exn -> Retry.verdict) ->
    retry:Retry.t ->
    sleep:(float -> unit M.t) ->
    now:(unit -> float) ->
    attempt:
      (attempt:int ->
      time_left:float option ->
      ((unit -> string option M.t) -> 'b M.t) ->
      'b M.t) ->
    (unit -> ('i, 'r) Stream.t) ->
    (('i, 'r) t -> 'b M.t) ->
    'b M.t
  (** [with_retries ~classify ~retry ~sleep ~now ~attempt make f] reads a
      stream, retried until its first item, as the runners'
      [with_stream] does, for a runner that is not one of them.

      [attempt ~attempt ~time_left k] makes one request, and calls [k
      read] with the reader of its body, keeping the connection open
      until [k] is done. It fails as the request does, such as with an
      error status. [with_retries] reads the body with a new decoder,
      [make ()], up to the first item ({!first}), then gives the reader
      to [f], and closes it once [f] is done ({!close}). With
      [~close:false], it leaves the reader open: a [next] after [f] reads
      on, with whatever the connection gives then, such as an error once
      [attempt] has let it go.

      A failure before [f] has the reader, of the attempt or of the
      decoder, is retried as {!Retry_loop.run} does, with the same
      arguments. Once [f] has it, nothing is retried: [f]'s failure is
      the call's, the same exception. *)
end

(** A runner, as code written once for every runner sees it. *)
module type RUNNER = sig
  module Io : IO

  type client
  (** The runner's client, with its credentials and settings. *)

  val run : client -> 'a op -> ('a, error) result Io.t
  (** [run client op] runs the operation [op] with the client's settings.
      A failure that the runner reports with {!Openapi_runner.exception-Error}
      gives [Error]. *)

  val with_ :
    ?timeout:float ->
    ?retry:Retry.t ->
    ?headers:(string * string) list ->
    ?follow_redirects:bool ->
    ?base_url:string ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    client ->
    client
  (** [with_ client] is [client] with other settings for its calls, as
      the runner's [Client.with_] gives, for code that does not know the
      runner: the timeout of each attempt, in seconds, the retry policy
      ({!Openapi_runner.Retry.none} for a single attempt), headers that
      replace those of the same names, whether to follow redirects, the
      base URL of the requests, and a function called with the status and
      headers of each response, after those that [client] calls. The copy shares the pacing, the cache
      and the credentials of [client], whose credentials go to the new
      base URL too: give a URL that the program chose, never one that a
      response gave. *)

  val now : unit -> float
  (** The time, in seconds since the epoch, by the runner's clock. *)

  val sleep : client -> float -> unit Io.t
  (** [sleep client d] waits [d] seconds, as the runner waits between
      attempts: code written over any runner can pace its own requests. *)
end

(** {1 APIs}

    What a runner needs to know of an API beyond its operations. The
    runners are functors over it, as [Openapi_lwt.Make], and each
    generated library has an [Api] module of this type, made with
    {!Env_api}. Each runner module is itself the instance for
    {!Default_api}. *)

(** An API, as the runners see it. *)
module type API = sig
  val base_url : string option
  (** The API's base URL, if it has one: the URL that the paths of its
      operations are relative to. An operation with a base URL of its own,
      [op.base_url], uses its own. A [~base_url] given to a runner, or a
      client's, overrides both ({!Openapi_runtime.request_base_url}).
      Without any of them, the runners raise [Invalid_argument]. *)

  val user_agent : string
  (** The library's part of the [User-Agent]. *)

  val headers : (string * string) list
  (** Headers sent with every request, such as an API version, unless the
      credentials, the operation or a runner's [Client.with_] set them
      ({!Openapi_runner.with_headers}). A [Content-Type] or [User-Agent]
      here is ignored: the body's and the computed one are sent instead.
      The API's part of the latter is {!user_agent}. *)

  val log : (Log.event -> unit) option -> (Log.event -> unit) option
  (** [log l] is [l] when it is a logger, and otherwise the API's default
      logger, usually from an environment variable
      ({!Openapi_runner.Log.resolver}). *)

  val pacing : Pacing.t
  (** How fast requests are sent: {!Openapi_runner.Pacing.none}, or limits
      such as GitHub's, which allow a few requests at once, and mutations
      one at a time and a second apart. Each client paces its own
      requests, and the functions without a client share one pacing for
      each runner made by [Make]. *)

  val log_redact : string list
  (** The query parameters whose values are replaced in the URLs of log
      events ({!Openapi_runner.Log.redact_url}): usually
      {!Openapi_runner.Log.default_redact}, or more, or none. The userinfo
      of a URL is replaced in any case. *)

  val timeout : float
  (** The timeout of each attempt, in seconds, of the clients that do not
      set one: usually 60, or more for an API whose answers can take
      minutes. *)

  val retry_rules : Retry.rules
  (** How the API's failures are retried: {!Openapi_runner.Retry.default_rules},
      or rules such as Cloudflare's, which retry 409 and every method;
      GitHub's, which wait 60 s after a secondary rate limit; or Stripe's,
      which send an [Idempotency-Key]. *)

  val config_from_env :
    ?getenv:(string -> string option) ->
    ?timeout:float ->
    ?retry:Retry.t ->
    ?log:(Log.event -> unit) ->
    ?user_agent:string ->
    unit ->
    Config.t
  (** [config_from_env ()] is a client's settings, from environment
      variables, for [Client.from_env]. [getenv] reads them, by default
      with [Sys.getenv_opt]. Raises [Failure] when no credentials are set
      for an API that takes some. *)
end

(** An API configured by environment variables.

    [NAME] is the [name] parameter, such as [GITHUB]:
    - its credentials are those of the first variable of [credentials]
      that is set, such as [[("GITHUB_TOKEN", fun t -> Token t)]];
    - [NAME_BASE_URL] sets its base URL;
    - [NAME_LOG] turns on logs ({!Log.from_env}).

    The rest is the default: {!Retry.default_rules}, {!Pacing.none},
    {!Log.default_redact} and {!default_user_agent}. Each generated library
    has such a module, [Api].

    [NAME_BASE_URL], when it is set and not blank, applies wherever the
    API's base URL does, as [NAME_LOG] applies wherever no logger is
    given:
    - It is the API's [base_url], instead of the parameter's. That is the
      base URL of the operations without their own, with every runner
      function and client, unless a [~base_url] or a client's base URL is
      given.
    - With [config_from_env], which [Client.from_env] uses, it is also the
      client's base URL. That one overrides the operations' own base URLs
      too, as a [~base_url] would. Google's APIs have one per operation.

    A base URL given explicitly, with [~base_url] or [Client.make
    ~base_url], always wins. [NAME_BASE_URL] is read once, when the functor
    is applied. [NAME_LOG] is read once, the
    first time a logger is needed and none is given. [config_from_env]
    reads both again, with its [getenv].

    So [base_url] is [NAME_BASE_URL] whenever it is set, whatever the
    parameter. An API that must have no default base URL, because all its
    operations have their own as Google's do, sets [let base_url = None]
    after the include. [config_from_env] still reads [NAME_BASE_URL] for a
    client's base URL.

    The other values can be replaced too: the runners take them from the
    module they are given, and nothing in [Env_api] depends on them. This
    [Api] module sets its own [User-Agent], retry rules and pacing, as
    generated [Api] modules do with a profile's:
    {[
      module Api : Openapi_runner.API = struct
        include Openapi_runner.Env_api (struct
          let name = "EXAMPLE"
          let base_url = Some "https://api.example.com"
          let credentials = [ ("EXAMPLE_TOKEN", fun t -> Openapi_runner.Token t) ]
          let headers = []
        end)

        let user_agent = "example-sdk/1.0 " ^ Openapi_runner.default_user_agent
        let retry_rules = Openapi_runner.Retry.github_rules
        let pacing = Openapi_runner.Pacing.make ~max_concurrent:4 ()
      end
    ]} *)
module Env_api (Config : sig
  val name : string
  (** The prefix of the variables, such as ["GITHUB"]. *)

  val base_url : string option
  (** The API's default base URL. *)

  val credentials : (string * (string -> auth)) list
  (** The variables that hold credentials, by preference, each with a
      function that makes the credentials from its value; [[]] for an API
      without credentials. *)

  val headers : (string * string) list
  (** The API's default headers ({!API.headers}). *)
end) : API
[@@warning "-67"]

module Default_api : API
(** The default API, which the runner modules use: credentials from
    [OPENAPI_TOKEN], a bearer token; a base URL from [OPENAPI_BASE_URL],
    and none without it; logs from [OPENAPI_LOG]. *)

(**/**)

(* The request with the headers of a credentials provider, which replace
   its headers of the same names but those named in [keep] (those of
   the runner's [Client.with_]).
   Raises [Invalid_argument] if a header is invalid. *)
val add_credentials :
  keep:string list -> (string * string) list -> http_request -> http_request

(* The retry and redirect loop of the runners: attempts made by [once]
   (after [pace]), retried as {!Retry.decide} says, redirects followed
   (with [follow]) as {!Redirect.next} says, events logged. With
   [provider], each attempt gets its headers ({!add_credentials}), until a
   redirect to another origin; after a 401, it is asked again with the
   rejected headers, and the request sent again at once, one time.
   [mutation] is the operation's [mutation]: [pace] gets whether an attempt
   is a mutation, that or {!Pacing.mutating} of its method (after a 303,
   the GET's). The events of a request whose bodies hold secrets
   ([secret]) carry none ({!Log.without_bodies}). A request in plain http
   that [allow_http] (false by default) does not allow fails, as
   {!cleartext_refusal} says. [verdict], the client's, changes the
   verdict on each failure before it is decided. [once] reports a response with [response], with
   its body when it has it whole (for the log's [trace] level), or with
   [received], which also answers from the cache. *)
module Loop (M : sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val fail : exn -> 'a t
end) : sig
  type 'a outcome =
    | Done of 'a
    | Failed of error * Retry.verdict
    | Redirect of int * http_request
    | Continue of (unit -> 'a outcome M.t)
        (** The attempt goes on, out of the pacing, such as to read a
            stream up to its first item once its headers have come. *)

  val run :
    ?cache:Cache.t ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?provider:
      (?rejected:(string * string) list -> unit -> (string * string) list M.t) ->
    ?keep:string list ->
    ?mutation:bool ->
    ?verdict:(error -> Retry.verdict -> Retry.verdict) ->
    ?allow_http:bool ->
    log:(Log.event -> unit) option ->
    retry:Retry.t ->
    rules:Retry.rules ->
    idempotent:bool ->
    on_retry:(attempt:int -> delay:float -> error -> unit) ->
    follow:bool ->
    credentials:string list ->
    now:(unit -> float) ->
    sleep:(float -> unit M.t) ->
    pace:(mutation:bool -> (unit -> 'a outcome M.t) -> 'a outcome M.t) ->
    http_request ->
    (attempt:int ->
    time_left:float option ->
    response:
      (status:int ->
      headers:(string * string) list ->
      body:string option ->
      unit) ->
    received:
      (status:int ->
      headers:(string * string) list ->
      string ->
      int * (string * string) list * string) ->
    redirect:
      (status:int -> headers:(string * string) list -> http_request option) ->
    http_request ->
    'a outcome M.t) ->
    'a M.t
end

(* The error of a request to [url] that {!Config.t}'s [allow_http] refuses:
   plain http to a host that is not local. *)
val cleartext_refusal : allow_http:bool -> string -> error option

(* The Content-Type of a runner's upload: [content_type], else the
   operation's raw body's, else [application/octet-stream]. Raises
   [Invalid_argument] if it contains CR, LF or NUL. *)
val upload_content_type : ?content_type:string -> 'a op -> string

(* Raises [Invalid_argument] if the length of a runner's upload is
   negative. *)
val check_upload_length : int option -> unit

(* What errors keep of a body, 64 KiB: what a download reads of an error
   response. *)
val max_error_body : int

(* A client's settings for each of its calls, which the runners'
   [Client.with_] changes: headers that replace those of the same names
   (also a credentials provider's), whether to follow redirects (by
   default, as the call does) and to send credentials, and callbacks.
   [derive] replaces the headers of the same names, keeps the others, and
   adds callbacks to those already there: the old one is called first, and
   a new [verdict] changes the old one's verdict. *)
module Call : sig
  type t = {
    headers : (string * string) list;
    follow_redirects : bool option;
    credentials : bool;
    on_response : (status:int -> headers:(string * string) list -> unit) option;
    on_retry : (attempt:int -> delay:float -> error -> unit) option;
    verdict : (error -> Retry.verdict -> Retry.verdict) option;
  }

  val default : t

  val derive :
    ?headers:(string * string) list ->
    ?follow_redirects:bool ->
    ?credentials:bool ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> error -> unit) ->
    ?verdict:(error -> Retry.verdict -> Retry.verdict) ->
    t ->
    t

  (* The headers, or [None] when there are none. *)
  val headers : t -> (string * string) list option
end
