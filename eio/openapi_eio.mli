(** Run operations with Eio.

    A {b runner} sends the operations of a generated library and decodes
    their responses. This one runs natively, in direct style: its
    functions return their results, and raise exceptions. It writes
    requests and reads responses with cohttp's HTTP/1.1 codec, over Eio's
    network. TLS is done by tls-eio, in OCaml, which checks certificates
    against the system's CA certificates, or with [make]'s
    [authenticator]. Each request uses a connection of its own, closed
    when the request is over. It does not go through proxies, nor ask for
    compressed responses.

    {{:https://github.com/ocaml-sdks/openapi-gen/blob/0.1.0/doc/runners.md}Running
    operations} shows how to use it.

    [Make (Api)] is the runner for an API, made from the [Api] module of
    its generated library ({!Openapi_runner.API}), which gives its default
    base URL, its environment variables, its retry rules and its pacing.
    The runner of the README's notes API is [Make (Notes_api.Api)]. This
    module itself is the runner for {!Openapi_runner.Default_api}, which
    has no default base URL.

    When a request fails, the runner raises {!Openapi_runner.Error}, and
    [Runner.run] returns a result instead. The runner retries a rate limit
    whatever the method, and a network error, a timeout, a 408 or a 5xx
    when the request is idempotent: {!Openapi_runner.Retry} describes the
    retries. It follows redirects as {!Openapi_runner.Redirect} describes.
    It paces requests as the API asks ({!Openapi_runner.Pacing}), which by
    default it does not. Each {!S.Client.t} paces its own requests, and
    the functions without a client share one pacing. A [download] counts
    as in flight until its response's status and headers arrive.

    {b Logs.} At debug level, the [tls] library's [Logs] source
    ["tls.tracing"] logs every decrypted TLS record and the handshake
    secrets, credentials and response bodies included. In production, do
    not set every [Logs] source to debug, or keep that one above debug. Do
    so after any [Logs.set_level], which sets the level of every source:
    {[
      List.iter
        (fun src -> if Logs.Src.name src = "tls.tracing" then Logs.Src.set_level src (Some Logs.Info))
        (Logs.Src.list ())
    ]}
    The runner's own log events never contain request headers. *)

type t
(** A connection context: the network and the clock to use, and the TLS
    configuration. The functions below take it after the credentials, and
    a {!Client.t} holds it with the other settings. *)

type download = {
  status : int;
  headers : (string * string) list;
      (** The response headers, with their names as the server sent them:
          compare them in any case. *)
  body : Eio.Flow.source_ty Eio.Resource.t;
      (** The body, as it arrives. Reading it raises
          {!Openapi_runner.Error}, a [Transport] error, if the transfer
          breaks off. *)
}
(** A response whose body is streamed, as {!S.val-download} gives it to its
    function. *)

(** {1 Running operations} *)

(** What a runner gives: the functions below, in this module and in the
    runner [Make (Api)] of each API. *)
module type S = sig
  exception Error of Openapi_runner.error
  (** How the runner reports failures: {!Openapi_runner.exception-Error},
      whatever the instance. The error says what went wrong: an API error,
      a response that could not be decoded, a network error or a timeout,
      or a rate limit. *)

  type nonrec t = t

  val make :
    ?authenticator:X509.Authenticator.t ->
    net:_ Eio.Net.t ->
    clock:_ Eio.Time.clock ->
    unit ->
    t
  (** [make ~net ~clock ()] is a connection context, such as [make
      ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) ()].
      [authenticator] checks server certificates, by default against the
      system's CA certificates, with [Ca_certs.authenticator ()]. [make]
      seeds the random number generator of mirage-crypto, which TLS needs,
      with [Mirage_crypto_rng_unix.use_default], unless it is seeded
      already. Raises [Invalid_argument] when the system's CA certificates
      cannot be read. *)

  type retry = Openapi_runner.Retry.t = {
    max_retries : int;  (** How many times a request is retried after the first attempt. *)
    initial_delay : float;  (** The delay before the first retry with backoff, in seconds. *)
    max_delay : float;  (** The longest delay between two attempts with backoff, in seconds. *)
    max_retry_after : float;
        (** The longest wait the runner accepts, in seconds, for a delay
            the server asks for or for the minimum delay after a rate
            limit. When the wait would be longer, the request fails at
            once. *)
    rate_limit_delay : float option;
        (** The minimum delay after a rate limit for which the server gives
            no delay, in seconds, which doubles at each attempt. [None]
            keeps the one the response calls for, such as 60 s after
            GitHub's secondary limits, or else the API's
            ({!Openapi_runner.API.retry_rules}). *)
  }
  (** A retry policy: {!Openapi_runner.Retry.t}. *)

  val default_retry : retry
  (** The default retry policy, {!Openapi_runner.Retry.default}: 2
      retries, after about 0.5 s then 1 s; a server's delay honoured up to
      60 s. *)

  val no_retry : retry
  (** No retries. *)

  val now : t -> float
  (** [now t] is the current time of the context's clock, in seconds since
      the epoch. *)

  val sleep : t -> float -> unit
  (** [sleep t s] waits for [s] seconds on the context's clock. *)

  val run :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    'a Openapi_runtime.op ->
    'a
  (** [run ~auth t op] sends the request of the operation [op] with the
      credentials [auth], over the context [t], and decodes the response.
      It retries and follows redirects as needed. It raises {!Error} when
      the request fails.

      The optional arguments, which the other functions share:
      - [base_url] overrides the base URLs of the operation and of the
        API.
      - [timeout] is the timeout of each attempt, in seconds, by default
        60.
      - [retry] is the retry policy, by default {!default_retry}.
      - [idempotent] says whether the request may be sent again after a
        failure that may have been performed. By default, the operation
        says, or else the method, the idempotency key and the API do
        ({!Openapi_runner.Retry.prepare}).
      - [follow_redirects] says whether to follow redirects. By default,
        [run] does, unless the operation's response is [Raw].
      - [headers] are added to the operation's, and replace those of the
        same names, such as GitHub's [Accept:
        application/vnd.github.raw] ({!Openapi_runtime.add_headers}).
      - [on_response] is called with the status and headers of every
        response, for instance to read GitHub's [X-Poll-Interval] with
        {!Openapi_runner.poll_interval}.
      - [on_retry] is called before each retry, with the number of the
        attempt that failed, counted from 1, the delay before the next
        one, and the error.
      - [log] receives {!Openapi_runner.Log.event}s. By default, the API's
        logger is used, which an environment variable turns on.
      - [user_agent], an application's name and version, goes before the
        library's part of the [User-Agent].

      Raises [Invalid_argument] when there is no base URL, or when the
      request is invalid ({!Openapi_runner.to_http}). *)

  val exchange :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    'a Openapi_runtime.op ->
    Openapi_runtime.raw
  (** [exchange ~auth t op] sends the request of [op] and returns the whole
      response, whatever its status, with header names in lowercase. It is
      for protocols where a status other than 2xx is an answer rather than
      an error, such as 308 in Google's resumable uploads. The operation's
      [response] is ignored. Only network errors and timeouts are retried,
      and redirects are not followed by default. The optional arguments are
      those of {!run}. *)

  val fold_pages :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    ('acc -> 'a Openapi_runtime.page -> 'acc) ->
    'acc ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'acc
  (** [fold_pages ~auth t f acc op] requests the pages of a paginated list
      one after the other, starting with the page that [op] asks for, and
      folds [f] over them. {!Openapi_runtime.next_page} gives the request
      for the next page. The optional arguments are those of {!run}, for
      each page. *)

  val all :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'a list
  (** [all ~auth t op] is the items of all the pages of a paginated list,
      as {!fold_pages} gets them. *)

  (** {1 Streaming}

      For large bodies: [download] and [upload] do not hold the whole body
      in memory. *)

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }
  (** See {!Openapi_eio.type-download}. *)

  val download :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    'a Openapi_runtime.op ->
    (download -> 'b) ->
    'b
  (** [download ~auth t op f] sends the request of [op] and calls [f] with
      the response, whose body is streamed. It is meant for operations with
      large raw bodies, such as reading an R2 object or a KV value. The
      connection is closed when [f] returns, so read the body within [f].
      Retries apply until the response's status and headers arrive, within
      [timeout] for each attempt. A response that is still not a 2xx once
      redirects are followed raises {!Error}. The error comes from the
      first 64 KiB of its body, and the rest is not read, nor is the body
      of a redirect that is followed.

      For the body, [timeout] applies to inactivity. [f] may take as long
      as it needs while the body keeps moving, but if nothing is read for
      [timeout] seconds, because the body stalls or [f] stops reading, [f]
      is cancelled and {!Error} is raised, with a timeout. What [f] raises
      is not retried.

      The optional arguments are those of {!run}, and redirects are
      followed by default. *)

  val upload :
    ?base_url:string ->
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    t ->
    _ Eio.Flow.source ->
    'a Openapi_runtime.op ->
    'a
  (** [upload ~auth t source op] sends [op] with its body read from
      [source], and decodes the response. [content_type] defaults to the
      content type of [op]'s raw body, else [application/octet-stream], and
      replaces a [Content-Type] in [headers]. With [length], the body is
      sent with that [Content-Length], which some endpoints need, and
      [source] must give that many bytes, or the upload fails. Without
      [length], the body is sent with chunked transfer encoding.

      [timeout] applies to inactivity: the upload may take as long as it
      needs while it reads from [source], and it fails if [source] stalls,
      or if the response does not come, for [timeout] seconds.

      An upload is not retried, since its source is consumed. It does not
      follow redirects, and gets no idempotency key. Raises
      [Invalid_argument] when there is no base URL, if [content_type]
      contains CR, LF or NUL, or if [length] is negative. *)

  (** {1 Code written once for every runner}

      Such code, as the service layers of an SDK, is a
      functor over {!Openapi_runner.IO} and {!Openapi_runner.RUNNER}. *)

  module Io : Openapi_runner.IO with type 'a t = 'a
  (** Direct style: [type 'a t = 'a]. [catch] does not catch
      [Eio.Cancel.Cancelled]. *)

  (** {1 Clients}

      A {b client} holds what every request needs: the credentials and a
      connection context ({!t}), and optionally a base URL, a timeout, a
      retry policy, a logger, an application name for the [User-Agent] and
      a response cache. Its functions are those above, without these
      settings:
      {[
        let fetch_all env op =
          let conn = Openapi_eio.make ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) () in
          let client = Client.from_env ~user_agent:"my-app/1.0" conn in
          Client.all client op
      ]} *)

  type conn = t

  (** Clients: credentials and settings kept for every request. *)
  module Client : sig
    type t
    (** A client: credentials, a connection context and settings, its own
        pacing, and maybe a response cache. *)

    type credentials = ?rejected:(string * string) list -> unit -> (string * string) list
    (** A {b credentials provider}: a function that gives the headers that
        carry a client's credentials, such as
        [[("Authorization", "Bearer " ^ token)]], for credentials that
        expire, such as Google's access tokens.

        The client calls it before each attempt of a request, retries
        included, once the pacing allows the attempt. A retry after a long
        wait thus gets a token that is still valid. Its headers replace
        those of the same names that the client's [auth], the operation and
        the client's [headers] would send, but not a call's [?headers]. A
        [Content-Type] or [User-Agent] is ignored.

        When the server answers 401, the client calls it again with
        [~rejected], the headers it gave for that attempt, and sends the
        request again, whatever its method: the server did not perform it.
        It does so without a retry delay, but a client that paces requests
        waits for its turn, as for any attempt. That happens once per call,
        and the retry policy does not count it. With [rejected], a provider
        that keeps its token renews it only if it is still the rejected
        one: when several requests fail with the same expired token, the
        first one renews it, and the others get the new token. Concurrent
        calls should share one renewal: that is the provider's job.

        A provider that does not renew the credentials, such as one that
        holds a fixed token, gives the rejected headers as they were: the
        request is then not sent again, and the call fails with the 401
        ([exchange] returns it). The provider is called in the attempt's
        turn, so with pacing, a provider that declines still uses one. The
        renewal shows in the log as a [Retry] event with a delay of 0, and
        [on_retry] is called; attempts are numbered on, and retries spent
        before the 401 stay spent. With [exchange], whose 401 is an
        answer, the event's error is [Unexpected] with the reason
        ["credentials rejected"].

        [upload] calls it once, and does not send its body again after a
        401, since the body is a stream: it fails with the 401.

        After a redirect to another origin, the provider is not called, and
        its headers are not sent, as static credentials are not
        ({!Openapi_runner.Redirect}). An exception raised by the provider ends the
        call as it is: it is not an attempt, and it is not retried.

        The provider runs while the request holds its place in the client's
        pacing. A provider that gets its token through the same client
        would wait for a place that it holds: it must use another client.

        The provider's headers count in the response cache's keys. Like all
        request headers, they are never logged. *)

    val make :
      ?base_url:string ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.auth ->
      conn ->
      t
    (** [make auth conn] is a client with the credentials [auth] and the
        connection context [conn], such as [make (Openapi_runner.Token
        token) conn]. The settings are those of
        {!Openapi_runner.Config.make}. Without [log], the client uses the
        API's logger ({!Openapi_runner.API.log}). With [cache], such as
        [Openapi_runner.Cache.lru ()], [run], [fold_pages] and [all] send
        conditional requests ({!Openapi_runner.Cache}).

        [headers] are sent with every request of the client, such as
        Stripe's [Stripe-Account]. They replace the headers of the same
        names that the operation, the credentials or the API
        ({!Openapi_runner.API.headers}) would send, and a call's
        [?headers] replace them. A [Content-Type] or [User-Agent] in
        [headers] is ignored. [from_env] and [of_config] take them too.

        With [credentials], a credentials provider ({!credentials}), the
        client asks it for headers before each attempt. They come on top of
        [auth], which can be [Openapi_runner.Headers []]. [of_config] takes
        it too. *)

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      conn ->
      t
    (** [from_env conn] is a client whose settings come from environment
        variables, as the API says ({!Openapi_runner.API.config_from_env}):
        [NOTES_TOKEN] for the README's [Notes_api.Api], for example,
        or [OPENAPI_TOKEN] for {!Openapi_runner.Default_api}. Raises
        [Failure] when no credentials are set. For an API that serves some requests
        without credentials, as GitHub does public data, [make
        (Openapi_runner.Headers []) conn] is a client without them, with
        the API's base URL and logger. *)

    val of_config : ?cache:Openapi_runner.Cache.t -> ?headers:(string * string) list -> ?credentials:credentials -> Openapi_runner.Config.t -> conn -> t
    (** [of_config config conn] is a client with these settings. *)

    val config : t -> Openapi_runner.Config.t
    (** The client's settings. *)

    val with_auth : t -> Openapi_runner.auth -> t
    (** [with_auth c auth] is the client [c] with the credentials [auth]
        instead of its own, for credentials that expire, such as a GitHub
        App's installation tokens or Google's access tokens. It shares the
        pacing and the cache of [c], and has its settings and headers. The
        cache keeps responses per credentials, so the new client does not
        get those of the old one. The new client has no credentials
        provider. *)

    val with_credentials : t -> credentials -> t
    (** [with_credentials c f] is the client [c] with the credentials
        provider [f] ({!credentials}) instead of its own. It shares the
        pacing and the cache of [c], and has its settings, credentials and
        headers. *)

    val with_base_url : t -> string option -> t
    (** [with_base_url c base_url] is the client [c] with the base URL
        [base_url] instead of its own. It shares the pacing and the cache of
        [c], and has its other settings, its credentials, its provider and
        its headers. With [None], each request goes to its operation's base
        URL, or else to the API's ({!Openapi_runner.Config.t.base_url}): an
        operation made for a URL given by a server, such as the session URI
        of a resumable upload, then goes there. *)

    val headers : t -> (string * string) list
    (** The client's headers: its [?headers], without the [Content-Type] or
        [User-Agent] that they cannot set. *)


    (** The functions above, with the client's settings. A call can
        override the client's [timeout] and [retry]. With
        [~credentials:false], a call sends no credentials at all: neither
        the client's [auth] nor its provider's headers. That is for a URL
        that carries its own authorization, such as a signed URL or the
        session URI of a resumable upload. The API's default headers
        ({!Openapi_runner.API.headers}) are still sent. So are the client's
        [headers], which are not credentials: a header that must not reach
        such a URL belongs in [auth] or in the provider's headers. *)

    val run :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?credentials:bool ->
      t ->
      'a Openapi_runtime.op ->
      'a

    val exchange :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?credentials:bool ->
      t ->
      'a Openapi_runtime.op ->
      Openapi_runtime.raw

    val fold_pages :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?credentials:bool ->
      t ->
      ('acc -> 'a Openapi_runtime.page -> 'acc) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc

    val all :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?credentials:bool ->
      t ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a list

    val download :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?credentials:bool ->
      t ->
      'a Openapi_runtime.op ->
      (download -> 'b) ->
      'b

    val upload :
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      t ->
      _ Eio.Flow.source ->
      'a Openapi_runtime.op -> 'a
  end

  module Runner : Openapi_runner.RUNNER with module Io = Io and type client = Client.t
  (** The runner as {!Openapi_runner.RUNNER}: its [run] gives an [Error]
      result instead of raising {!Error}. *)
end

module Make (Api : Openapi_runner.API) : S [@@warning "-67"]
(** [Make (Api)] is the runner for an API, from its [Api] module. *)

include S with type t := t and type download := download
