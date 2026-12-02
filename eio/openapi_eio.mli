(** Run operations generated from OpenAPI specifications with Eio
    (natively).

    Requests go through cohttp-eio, with TLS from tls-eio (pure OCaml),
    checking certificates against the system's CA certificates. Failures
    raise {!Openapi_runtime.Error}.

    Requests are retried on rate limits (whatever their method), and on
    transport errors (including timeouts), 408 and 5xx when they are
    idempotent, with exponential backoff and jitter, honouring
    [Retry-After] and [x-ratelimit-reset]: see {!Openapi_runtime.Retry}
    and the API's rules ({!Openapi_runtime.API.retry_rules}). [?idempotent]
    says whether a request may be sent again after a failure that may have
    been performed (default: the operation's, else by method, idempotency
    key and API).

    Redirects are followed, as {!Openapi_runtime.Redirect} says:
    [?follow_redirects] (default: [run], [fold_pages] and [all] unless the
    operation's response is [Raw]; [download] yes; [exchange] no; [upload]
    never). Requests are paced as the API says
    ({!Openapi_runtime.API.pacing}; nothing by default): each {!S.Client.t}
    has its own pacing, the functions without client share one. A
    [download] holds its slot while its function reads the body.

    Each call takes [?headers] (added to the operation's, replacing those
    of the same names: e.g. GitHub's [Accept:
    application/vnd.github.raw]; see {!Openapi_runtime.add_headers}) and
    [?on_response] (called with the status and headers of every response,
    e.g. for GitHub's [X-Poll-Interval], {!Openapi_runtime.poll_interval}).
    A client made with [?cache] sends conditional requests
    ({!Openapi_runtime.Cache}). Each
    request uses its own connection, closed when the request is over.

    The functions are those of an API ({!Openapi_runtime.API}): its default
    base URL, environment variables and [User-Agent]. [Make (A)] gives
    them for API [A] (e.g. [Cloudflare_eio] is
    [Make (Cloudflare_runtime.Api)]); this module includes the instance for
    {!Openapi_runtime.Default_api}, without a default base URL. *)

type t
(** A connection context: the network and clock to use, and the TLS
    configuration ([conn] below). The functions below take it with the
    credentials; a {!Client.t} holds it with the other settings. *)

type download = {
  status : int;
  headers : (string * string) list;
      (** Response headers (header names are lowercased by cohttp-eio). *)
  body : Eio.Flow.source_ty Eio.Resource.t;
      (** The body, as it arrives. Reading it raises
          {!Openapi_runtime.Error} ([Transport]) if the transfer breaks
          off. *)
}

(** {1 Running operations} *)

module type S = sig
  exception Error of Openapi_runtime.error
  (** How failures are raised: an API error, an undecodable response, a
      transport failure (including a timeout), a rate limit. The same
      exception as {!Openapi_runtime.Error}, whatever the instance. *)

  type nonrec t = t

  val make :
    ?authenticator:X509.Authenticator.t ->
    net:_ Eio.Net.t ->
    clock:_ Eio.Time.clock ->
    unit ->
    t
  (** [make ~net ~clock ()], e.g. [make ~net:(Eio.Stdenv.net env)
      ~clock:(Eio.Stdenv.clock env) ()]. [authenticator] checks server
      certificates (default: [Ca_certs.authenticator ()], the system's CA
      certificates). Seeds mirage-crypto's random number generator (needed by
      TLS) with [Mirage_crypto_rng_unix.use_default] if it is not seeded. *)

  type retry = Openapi_runtime.Retry.t = {
    max_retries : int;  (** Retries after the first attempt. *)
    initial_delay : float;  (** Seconds before the first retry. *)
    max_delay : float;  (** Cap on the delay between attempts (backoff). *)
    max_retry_after : float;
        (** The longest wait for a server's delay ([Retry-After], a rate
            limit's reset) or a rate limit's minimum delay; beyond it, the
            request fails at once. *)
    rate_limit_delay : float option;
        (** The minimum delay after a rate limit without a server's delay
            (default: the response's, 60 s for GitHub's secondary limits,
            else the API's, {!Openapi_runtime.API.retry_rules}). *)
  }

  val default_retry : retry
  (** 2 retries, 0.5 s doubling up to 8 s; a server's delay honoured up to
      60 s. *)

  val no_retry : retry

  val now : t -> float
  (** The current time of the context's clock, in seconds since the epoch. *)

  val sleep : t -> float -> unit
  (** [sleep t d] waits for [d] seconds on the context's clock. *)

  val run :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    'a Openapi_runtime.op ->
    'a
  (** Send the request and decode the response.
      [timeout]: per attempt, in seconds (default 60).
      [on_retry]: called before each retry with the attempt number (from 1),
      the delay, and the error that caused it (e.g. for logging). *)

  val exchange :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    'a Openapi_runtime.op ->
    Openapi_runtime.raw
  (** Send the request of an operation and return the whole response,
      whatever its status (header names in lowercase): for protocols where
      a status other than 2xx is an answer, not an error (e.g. 308 in
      Google's resumable uploads). The operation's [response] is ignored.
      Only transport errors and timeouts are retried. *)

  val fold_pages :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    ('acc -> 'a Openapi_runtime.page -> 'acc) ->
    'acc ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'acc
  (** Fetch the pages of a paginated list one after the other. *)

  val all :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'a list
  (** All the items of a paginated list. *)

  (** {1 Streaming}

      For large bodies: neither function holds the whole body in memory. *)

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }

  val download :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    'a Openapi_runtime.op ->
    (download -> 'b) ->
    'b
  (** [download ~auth client op f] sends the request of an operation and calls
      [f] with the response, whose body is streamed (meant for operations with
      raw bodies, e.g. R2 object or KV value reads). The connection is closed
      when [f] returns: read the body within [f]. Retries apply until the
      response headers arrive, within [timeout] (default 60 s) for each
      attempt. For the body, [timeout] is an idle timeout: [f] may take any
      time as long as the body keeps moving, but if nothing is read for
      [timeout] seconds (the body stalls, or [f] stops reading), [f] is
      cancelled and {!Openapi_runtime.Error} (a timeout) is raised.
      Non-2xx responses raise {!Openapi_runtime.Error}. *)

  val upload :
    ?base_url:string ->
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    t ->
    _ Eio.Flow.source ->
    'a Openapi_runtime.op ->
    'a
  (** [upload ~auth client source op] sends [op] with its body read from
      [source] and decodes the response. [content_type] defaults to the one of
      [op]'s raw body, else [application/octet-stream]. With [length] (which
      must be the number of bytes [source] gives), it is sent as
      [Content-Length] (some endpoints need it); otherwise the body is sent
      chunked. [timeout] (default 60 s) is an idle timeout: the upload may
      take any time as long as it progresses (the body is read from
      [source]), and fails if [source] stalls, or the response does not
      come, for [timeout] seconds. Not retried: the source is consumed. *)

  (** {1 Code written once for every runner}

      E.g. the REST implementations of Cloudflare's services, see
      {!Openapi_runtime.RUNNER}. *)

  module Io : Openapi_runtime.IO with type 'a t = 'a
  (** Direct style. [catch] does not catch [Eio.Cancel.Cancelled]. *)

  (** {1 Clients}

      The credentials and settings of several calls, with a connection
      context ({!t}): e.g. [Cloudflare_eio.Client.from_env (Cloudflare_eio.make
      ~net ~clock ())]. [?log] receives {!Openapi_runtime.Log.event}s
      (default: the API's); [?user_agent] is prepended to the
      [User-Agent]. *)

  type conn = t

  module Client : sig
    type t

    val make :
      ?base_url:string ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runtime.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runtime.Cache.t ->
      Openapi_runtime.auth ->
      conn ->
      t

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runtime.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runtime.Cache.t ->
      conn ->
      t
    (** Settings from environment variables, the API's
        ({!Openapi_runtime.API.config_from_env}): e.g. [CLOUDFLARE_API_TOKEN]
        for [Cloudflare_runtime.Api], [OPENAPI_TOKEN] for
        {!Openapi_runtime.Default_api}. Raises [Failure] without
        credentials. *)

    val of_config : ?cache:Openapi_runtime.Cache.t -> Openapi_runtime.Config.t -> conn -> t
    val config : t -> Openapi_runtime.Config.t

    val run :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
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
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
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
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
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
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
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
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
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
      t ->
      _ Eio.Flow.source ->
      'a Openapi_runtime.op -> 'a
  end

  module Runner : Openapi_runtime.RUNNER with module Io = Io and type client = Client.t
end

module Make (_ : Openapi_runtime.API) : S

include S with type t := t and type download := download
