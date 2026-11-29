(** Run generated Cloudflare API operations with Async.

    Requests go through libcurl, in Async's thread pool. libcurl verifies
    the certificate chain and the host name. Failures raise
    {!Cloudflare_runtime.Error} (to the current monitor: catch it with
    [Monitor.try_with ~extract_exn:true]).

    Requests are retried on transport errors (including timeouts) and on
    HTTP statuses 408, 409, 429 and 5xx, with exponential backoff and
    jitter, honouring [Retry-After] (as Cloudflare's official SDKs do); see
    {!Cloudflare_runtime.Retry}. *)

open Async_kernel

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
  'a Deferred.t
(** Send the request and decode the response.
    [timeout]: per attempt, in seconds (default 60). A timed-out transfer
    is aborted.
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
  ('acc -> 'a Cloudflare_runtime.page -> 'acc Deferred.t) ->
  'acc ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'acc Deferred.t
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
  'a list Deferred.t
(** All the items of a paginated list. *)

(** {1 Streaming}

    For large bodies: neither function holds the whole body in memory. *)

type download = {
  status : int;
  headers : (string * string) list;
      (** Response headers (names as sent by the server; compare
          case-insensitively). *)
  body : string Pipe.Reader.t;
      (** The body, as it arrives. Closing it aborts the transfer at once
          (and releases its thread). The pipe has a size budget: a slow
          reader slows the transfer down. *)
  transfer : (unit, Cloudflare_runtime.error) result Deferred.t;
      (** Determined when the transfer is over: [Error] if it did not
          complete, whatever was read ([Transport] if it broke off or the
          pipe was closed, a timeout if it stalled). The pipe also ends
          then: check [transfer] to know whether the body is whole. *)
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
  download Deferred.t
(** Send the request of an operation and stream its response body (meant for
    operations with raw bodies, e.g. R2 object or KV value reads). Retries
    apply until the response headers arrive, within [timeout] (default
    60 s) for each attempt. For the body, [timeout] is an idle timeout: a
    body may take any time as long as it keeps moving, but one that stalls,
    or is left unread, for [timeout] seconds is aborted. Non-2xx responses
    raise {!Cloudflare_runtime.Error}. *)

val upload :
  ?base_url:string ->
  ?timeout:float ->
  ?content_type:string ->
  ?length:int ->
  ?log:(Cloudflare_runtime.Log.event -> unit) ->
  ?user_agent:string ->
  auth:Cloudflare_runtime.auth ->
  string Pipe.Reader.t ->
  'a Cloudflare_runtime.op ->
  'a Deferred.t
(** [upload ~auth chunks op] sends [op] with its body read from [chunks] and
    decodes the response. [content_type] defaults to the one of [op]'s raw
    body, else [application/octet-stream]. With [length], it is sent as
    [Content-Length] (some endpoints need it); otherwise the body is sent
    chunked. [timeout] (default 60 s) is an idle timeout: the upload may
    take any time as long as it progresses (the body is taken from
    [chunks]), and fails if [chunks] stalls, or the response does not come,
    for [timeout] seconds. Not retried: the pipe is consumed. *)

(** {1 Clients}

    A client carries the settings shared by requests: credentials, base URL,
    timeout, retry policy, logging and User-Agent. *)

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
      credentials. *)

  val of_config : Cloudflare_runtime.Config.t -> t
  val config : t -> Cloudflare_runtime.Config.t

  val run :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.op ->
    'a Deferred.t

  val fold_pages :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    ('acc -> 'a Cloudflare_runtime.page -> 'acc Deferred.t) ->
    'acc ->
    'a Cloudflare_runtime.page Cloudflare_runtime.op ->
    'acc Deferred.t

  val all :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.page Cloudflare_runtime.op ->
    'a list Deferred.t

  val download :
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
    t ->
    'a Cloudflare_runtime.op ->
    download Deferred.t

  val upload :
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    t ->
    string Pipe.Reader.t ->
    'a Cloudflare_runtime.op ->
    'a Deferred.t
end

(** {1 Code written once for every runner}

    E.g. the REST implementations of the services, see
    {!Cloudflare_runtime.RUNNER}. *)

module Io : Cloudflare_runtime.IO with type 'a t = 'a Deferred.t
(** [fail e] raises [e] (to the current monitor); [catch] uses
    [Monitor.try_with ~extract_exn:true]. *)

module Runner : Cloudflare_runtime.RUNNER with module Io = Io and type client = Client.t
