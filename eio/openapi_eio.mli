(** Run generated Cloudflare API operations with Eio (natively).

    Requests go through cohttp-eio, with TLS from tls-eio (pure OCaml),
    checking certificates against the system's CA certificates. Failures
    raise {!Cloudflare_runtime.Error}.

    Requests are retried on transport errors (including timeouts) and on
    HTTP statuses 408, 409, 429 and 5xx, with exponential backoff and
    jitter, honouring [Retry-After] (as Cloudflare's official SDKs do); see
    {!Cloudflare_runtime.Retry}. Each request uses its own connection,
    closed when the request is over. *)

type t
(** A client: the network and clock to use, and the TLS configuration. *)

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

type retry = Cloudflare_runtime.Retry.t = {
  max_retries : int;  (** Retries after the first attempt. *)
  initial_delay : float;  (** Seconds before the first retry. *)
  max_delay : float;  (** Cap on the delay between attempts, and on [Retry-After]. *)
}

val default_retry : retry
(** 2 retries, 0.5 s doubling up to 8 s. *)

val no_retry : retry

val run :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  t ->
  'a Cloudflare_runtime.op ->
  'a
(** Send the request and decode the response.
    [timeout]: per attempt, in seconds (default 60).
    [on_retry]: called before each retry with the attempt number (from 1),
    the delay, and the error that caused it (e.g. for logging). *)

val fold_pages :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  t ->
  ('acc -> 'a Cloudflare_runtime.page -> 'acc) ->
  'acc ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'acc
(** Fetch the pages of a paginated list one after the other. *)

val all :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  t ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'a list
(** All the items of a paginated list. *)

(** {1 Streaming}

    For large bodies: neither function holds the whole body in memory. *)

type download = {
  status : int;
  headers : (string * string) list;  (** Names as sent by the server. *)
  body : Eio.Flow.source_ty Eio.Resource.t;
      (** The body, as it arrives. Reading it raises
          {!Cloudflare_runtime.Error} ([Transport]) if the transfer breaks
          off. *)
}

val download :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  t ->
  'a Cloudflare_runtime.op ->
  (download -> 'b) ->
  'b
(** [download ~auth client op f] sends the request of an operation and calls
    [f] with the response, whose body is streamed (meant for operations with
    raw bodies, e.g. R2 object or KV value reads). The connection is closed
    when [f] returns: read the body within [f]. Retries and the timeout
    apply until the response headers arrive, not to [f]. Non-2xx responses
    raise {!Cloudflare_runtime.Error}. *)

val upload :
  ?base_url:string ->
  ?timeout:float ->
  ?content_type:string ->
  ?length:int ->
  auth:Cloudflare_runtime.auth ->
  t ->
  _ Eio.Flow.source ->
  'a Cloudflare_runtime.op ->
  'a
(** [upload ~auth client source op] sends [op] with its body read from
    [source] and decodes the response. [content_type] defaults to the one of
    [op]'s raw body, else [application/octet-stream]. With [length] (which
    must be the number of bytes [source] gives), it is sent as
    [Content-Length] (some endpoints need it); otherwise the body is sent
    chunked. The timeout covers the whole exchange. Not retried: the source
    is consumed. *)

(** {1 Code written once for every runner}

    E.g. the REST implementations of the services, see
    {!Cloudflare_runtime.RUNNER}. *)

module Io : Cloudflare_runtime.IO with type 'a t = 'a
(** Direct style. [catch] does not catch [Eio.Cancel.Cancelled]. *)

module Runner : Cloudflare_runtime.RUNNER with module Io = Io and type client = t
