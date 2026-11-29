(** Run generated Cloudflare API operations with Lwt.

    The same API works natively (link with [cloudflare-api-lwt-curl] or
    [cloudflare-api-lwt-cohttp]) and in a Worker or browser compiled with
    js_of_ocaml or wasm_of_ocaml (link with [cloudflare-api-lwt-js]).
    Failures are Lwt failures with exception {!Error}.

    Requests are retried on transport errors (including timeouts) and on
    HTTP statuses 408, 409, 429 and 5xx, with exponential backoff and
    jitter, honouring [Retry-After] (as Cloudflare's official SDKs do).

    Every function takes [?log], which receives
    {!Cloudflare_runtime.Log.event}s (default: from [CLOUDFLARE_LOG]), and
    [?user_agent] (an application's name, prepended to the
    [User-Agent]). A {!Client} bundles these settings with the
    credentials. *)

exception Error of Cloudflare_runtime.error
(** An API error, an undecodable response, a transport failure (including a
    timeout), or a failed Worker binding call. The same exception as
    {!Cloudflare_runtime.Error}. *)

type retry = Cloudflare_runtime.Retry.t = {
  max_retries : int;  (** Retries after the first attempt. *)
  initial_delay : float;  (** Seconds before the first retry. *)
  max_delay : float;  (** Cap on the delay between attempts (backoff). *)
  max_retry_after : float;  (** The longest [Retry-After] waited for; beyond it, the request fails. *)
  retryable : int -> bool;  (** Which HTTP statuses are retried. *)
}

val default_retry : retry
(** 2 retries, 0.5 s doubling up to 8 s. *)

val no_retry : retry

val run :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  'a Cloudflare_runtime.op ->
  'a Lwt.t
(** Send the request and decode the response.
    [timeout]: per attempt, in seconds (default 60).
    [on_retry]: called before each retry with the attempt number (from 1),
    the delay, and the error that caused it (e.g. for logging). *)

val fold_pages :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  ('acc -> 'a Cloudflare_runtime.page -> 'acc Lwt.t) ->
  'acc ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'acc Lwt.t
(** Fetch the pages of a paginated list one after the other. *)

val all :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'a list Lwt.t
(** All the items of a paginated list. *)

(** {1 Streaming}

    For large bodies: neither function holds the whole body in memory. *)

type download = {
  status : int;
  headers : (string * string) list;
      (** Response headers (header name casing depends on the backend;
          compare case-insensitively). *)
  body : string Lwt_stream.t;
      (** The body, as it arrives. Reading it fails with {!Error}: with
          [Transport] if the transfer breaks off, or a timeout if nothing
          happens for the timeout's duration (no data arrives while a read
          waits, or no read is made). It never ends early. *)
  close : unit -> unit;
      (** Stop the transfer now, e.g. to give up on a body: the connection
          (and, with the curl backend, its thread) is released at once,
          instead of when the timeout expires. Reads then fail. Idempotent;
          not needed once the body has been read to the end. *)
}

val download :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  'a Cloudflare_runtime.op ->
  download Lwt.t
(** Send the request of an operation and stream its response body (meant for
    operations with raw bodies, e.g. R2 object or KV value reads). Retries
    apply until the response headers arrive, within [timeout] (default
    60 s) for each attempt. For the body, [timeout] is an idle timeout: a
    body may take any time as long as it keeps moving, but one that stalls,
    or is left unread, for [timeout] seconds is aborted (a reader that
    pauses for longer than [timeout] between reads gets a timeout).
    Non-2xx responses fail with {!Error}. *)

val upload :
  ?base_url:string ->
  ?timeout:float ->
  ?content_type:string ->
  ?length:int ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  string Lwt_stream.t ->
  'a Cloudflare_runtime.op ->
  'a Lwt.t
(** [upload ~auth chunks op] sends [op] with its body streamed from [chunks]
    and decodes the response. [content_type] defaults to the one of [op]'s
    raw body, else [application/octet-stream]. With [length], it is sent as
    [Content-Length] (some endpoints need it); otherwise the body is sent
    chunked. [timeout] (default 60 s) is an idle timeout: the upload may
    take any time as long as it progresses (the body is taken from
    [chunks]), and fails if [chunks] stalls, or the response does not come,
    for [timeout] seconds. Not retried: the stream is consumed. *)

(** {1 Code written once for every runner}

    E.g. the REST implementations of the services, see
    {!Cloudflare_runtime.RUNNER}. *)

module Io : Cloudflare_runtime.IO with type 'a t = 'a Lwt.t

(** {1 Clients}

    The credentials and settings of several calls, e.g.
    [let client = Cloudflare_lwt.Client.from_env ()] and
    [Cloudflare_lwt.Client.all client (Cloudflare_api_zones.list ())]. *)

module Client : sig
  type t

  val make :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?log:(Cloudflare_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    Cloudflare_runtime.auth ->
    t
  (** See {!Cloudflare_runtime.Config.make}. *)

  val from_env :
    ?getenv:(string -> string option) ->
    ?timeout:float ->
    ?retry:retry ->
    ?log:(Cloudflare_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    unit ->
    t
  (** Credentials from [CLOUDFLARE_API_TOKEN] (or [CLOUDFLARE_API_KEY] and
      [CLOUDFLARE_EMAIL], or [CLOUDFLARE_API_USER_SERVICE_KEY]), and
      [CLOUDFLARE_BASE_URL] and [CLOUDFLARE_LOG]; see
      {!Cloudflare_runtime.Config.from_env}. Raises [Failure] without
      credentials. In a Worker, pass [~getenv:(Cloudflare_worker.var env)]. *)

  val of_config : Cloudflare_runtime.Config.t -> t
  val config : t -> Cloudflare_runtime.Config.t

  (** As the functions above, with the client's settings ([timeout] and
      [retry] can be overridden per call). *)

  val run :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.op ->
    'a Lwt.t

  val fold_pages :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    ('acc -> 'a Cloudflare_runtime.page -> 'acc Lwt.t) ->
    'acc ->
    'a Cloudflare_runtime.page Cloudflare_runtime.op ->
    'acc Lwt.t

  val all :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.page Cloudflare_runtime.op ->
    'a list Lwt.t

  val download :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.op ->
    download Lwt.t

  val upload :
    ?timeout:float -> ?content_type:string -> ?length:int -> t -> string Lwt_stream.t -> 'a Cloudflare_runtime.op -> 'a Lwt.t
end

module Runner : Cloudflare_runtime.RUNNER with module Io = Io and type client = Client.t
