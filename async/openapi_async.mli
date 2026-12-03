(** Run operations generated from OpenAPI specifications with Async.

    Requests go through libcurl: one multi handle for the program, driven
    by a worker thread (not Async's pool), so connections are reused and
    HTTP/2 connections multiplexed (a request that may not be sent twice,
    one the retry rules would not retry, and {!upload} open a connection
    of their own: libcurl sends a request again when a reused connection
    turns out to be closed). A transfer cancelled or timed out closes
    its connection at once: a test server in the same process, still
    writing, gets [SIGPIPE] unless it ignores it. libcurl verifies
    the certificate chain and the host name. Failures raise
    {!Openapi_runner.Error} (to the current monitor: catch it with
    [Monitor.try_with ~extract_exn:true]).

    Requests are retried on rate limits (whatever their method), and on
    transport errors (including timeouts), 408 and 5xx when they are
    idempotent, with exponential backoff and jitter, honouring
    [Retry-After] and [x-ratelimit-reset]: see {!Openapi_runner.Retry}
    and the API's rules ({!Openapi_runner.API.retry_rules}). [?idempotent]
    says whether a request may be sent again after a failure that may have
    been performed (default: the operation's, else by method, idempotency
    key and API).

    Redirects are followed, as {!Openapi_runner.Redirect} says:
    [?follow_redirects] (default: [run], [fold_pages] and [all] unless the
    operation's response is [Raw]; [download] yes; [exchange] no; [upload]
    never). Requests are paced as the API says
    ({!Openapi_runner.API.pacing}; nothing by default): each {!S.Client.t}
    has its own pacing, the functions without client share one. A
    [download] holds its slot until the response's head comes.

    Each call takes [?headers] (added to the operation's, replacing those
    of the same names: e.g. GitHub's [Accept:
    application/vnd.github.raw]; see {!Openapi_runtime.add_headers}) and
    [?on_response] (called with the status and headers of every response,
    e.g. for GitHub's [X-Poll-Interval], {!Openapi_runner.poll_interval}).
    A client made with [?cache] sends conditional requests
    ({!Openapi_runner.Cache}).

    The functions are those of an API ({!Openapi_runner.API}): its default
    base URL, environment variables and [User-Agent]. [Make (A)] gives
    them for API [A] (e.g. [Cloudflare_async] is
    [Make (Cloudflare_runtime.Api)]); this module includes the instance for
    {!Openapi_runner.Default_api}, without a default base URL. *)

open Async_kernel

type download = {
  status : int;
  headers : (string * string) list;
      (** Response headers (names as sent by the server; compare
          case-insensitively). *)
  body : string Pipe.Reader.t;
      (** The body, as it arrives. Closing it aborts the transfer at once
          (and releases its connection or stream). The pipe has a size budget: a slow
          reader slows the transfer down. *)
  transfer : (unit, Openapi_runner.error) result Deferred.t;
      (** Determined when the transfer is over: [Error] if it did not
          complete, whatever was read ([Transport] if it broke off or the
          pipe was closed, a timeout if it stalled). The pipe also ends
          then: check [transfer] to know whether the body is whole. *)
}

(** {1 Running operations} *)

module type S = sig
  exception Error of Openapi_runner.error
  (** How failures are raised: an API error, an undecodable response, a
      transport failure (including a timeout), a rate limit. The same
      exception as {!Openapi_runner.Error}, whatever the instance. *)

  type retry = Openapi_runner.Retry.t = {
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
            else the API's, {!Openapi_runner.API.retry_rules}). *)
  }

  val default_retry : retry
  (** 2 retries, 0.5 s doubling up to 8 s; a server's delay honoured up to
      60 s. *)

  val no_retry : retry

  val sleep : float -> unit Deferred.t
  (** [sleep s] waits for [s] seconds. *)

  val now : unit -> float
  (** The current time, in seconds since the epoch. *)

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
    'a Openapi_runtime.op ->
    'a Deferred.t
  (** Send the request and decode the response.
      [timeout]: per attempt, in seconds (default 60). A timed-out transfer
      is aborted.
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
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    'a Openapi_runtime.op ->
    Openapi_runtime.raw Deferred.t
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
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?log:(Openapi_runner.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runner.auth ->
    ('acc -> 'a Openapi_runtime.page -> 'acc Deferred.t) ->
    'acc ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'acc Deferred.t
  (** Fetch the pages of a paginated list one after the other. *)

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
    'a Openapi_runtime.page Openapi_runtime.op ->
    'a list Deferred.t
  (** All the items of a paginated list. *)

  (** {1 Streaming}

      For large bodies: neither function holds the whole body in memory. *)

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Pipe.Reader.t;
    transfer : (unit, Openapi_runner.error) result Deferred.t;
  }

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
    'a Openapi_runtime.op ->
    download Deferred.t
  (** Send the request of an operation and stream its response body (meant for
      operations with raw bodies, e.g. R2 object or KV value reads). Retries
      apply until the response headers arrive, within [timeout] (default
      60 s) for each attempt. For the body, [timeout] is an idle timeout: a
      body may take any time as long as it keeps moving, but one that stalls,
      or is left unread, for [timeout] seconds is aborted. Non-2xx responses
      raise {!Openapi_runner.Error}. *)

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
    string Pipe.Reader.t ->
    'a Openapi_runtime.op ->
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
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      Openapi_runner.auth ->
      t

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      unit ->
      t
    (** Settings from environment variables, the API's
        ({!Openapi_runner.API.config_from_env}): e.g. [CLOUDFLARE_API_TOKEN]
        for [Cloudflare_runtime.Api], [OPENAPI_TOKEN] for
        {!Openapi_runner.Default_api}. Raises [Failure] without
        credentials. *)

    val of_config : ?cache:Openapi_runner.Cache.t -> Openapi_runner.Config.t -> t
    val config : t -> Openapi_runner.Config.t

    val run :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      t ->
      'a Openapi_runtime.op ->
      'a Deferred.t

    val exchange :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      t ->
      'a Openapi_runtime.op ->
      Openapi_runtime.raw Deferred.t

    val fold_pages :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      t ->
      ('acc -> 'a Openapi_runtime.page -> 'acc Deferred.t) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc Deferred.t

    val all :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      t ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a list Deferred.t

    val download :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      t ->
      'a Openapi_runtime.op ->
      download Deferred.t

    val upload :
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      t ->
      string Pipe.Reader.t ->
      'a Openapi_runtime.op ->
      'a Deferred.t
  end

  (** {1 Code written once for every runner}

      E.g. the REST implementations of Cloudflare's services, see
      {!Openapi_runner.RUNNER}. *)

  module Io : Openapi_runner.IO with type 'a t = 'a Deferred.t
  (** [fail e] raises [e] (to the current monitor); [catch] uses
      [Monitor.try_with ~extract_exn:true]. *)

  module Runner : Openapi_runner.RUNNER with module Io = Io and type client = Client.t
end

module Make (_ : Openapi_runner.API) : S

include S with type download := download
