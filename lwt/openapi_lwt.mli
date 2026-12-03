(** Run operations generated from OpenAPI specifications with Lwt.

    The same API works natively (link with [openapi-lwt-curl] or
    [openapi-lwt-cohttp]) and in a Worker or browser compiled with
    js_of_ocaml or wasm_of_ocaml (link with [openapi-lwt-js]). Failures are
    Lwt failures with exception {!Error}.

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
    [download] holds its slot until the response's head comes.

    Each call takes [?headers] (added to the operation's, replacing those
    of the same names: e.g. GitHub's [Accept:
    application/vnd.github.raw]; see {!Openapi_runtime.add_headers}) and
    [?on_response] (called with the status and headers of every response,
    e.g. for GitHub's [X-Poll-Interval], {!Openapi_runtime.poll_interval}).
    A client made with [?cache] sends conditional requests
    ({!Openapi_runtime.Cache}).

    Every function takes [?log], which receives
    {!Openapi_runtime.Log.event}s (default: the API's, from an environment
    variable), and [?user_agent] (an application's name, prepended to the
    [User-Agent]). A {!Client} bundles these settings with the
    credentials.

    The functions are those of an API ({!Openapi_runtime.API}): its default
    base URL, environment variables and [User-Agent]. [Make (A)] gives
    them for API [A] (e.g. [Cloudflare_lwt] is
    [Make (Cloudflare_runtime.Api)]); this module includes the instance for
    {!Openapi_runtime.Default_api}, without a default base URL. *)

(** {1 Streaming}

    For large bodies: neither {!S.val-download} nor {!S.upload} holds the whole
    body in memory. *)

type download = {
  status : int;
  headers : (string * string) list;
      (** Response headers (header name casing depends on the backend;
          compare case-insensitively). With fetch ([openapi-lwt-js]), a
          body with a [Content-Encoding] (gzip) arrives decoded, while
          [Content-Length] is its encoded size: do not compare them (the
          runners never do). *)
  body : string Lwt_stream.t;
      (** The body, as it arrives. Reading it fails with {!Error}: with
          [Transport] if the transfer breaks off, or a timeout if nothing
          happens for the timeout's duration (no data arrives while a read
          waits, or no read is made). It never ends early. *)
  close : unit -> unit;
      (** Stop the transfer now, e.g. to give up on a body: the connection
          (or, with the curl backend, its HTTP/2 stream) is released at once,
          instead of when the timeout expires. Reads then fail. Idempotent;
          not needed once the body has been read to the end. *)
}

(** {1 Running operations} *)

module type S = sig
  exception Error of Openapi_runtime.error
  (** An API error, an undecodable response, or a transport failure
      (including a timeout). The same exception as {!Openapi_runtime.Error},
      whatever the instance. *)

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

  val sleep : float -> unit Lwt.t
  (** [sleep s] waits for [s] seconds (the backend's timer). *)

  val now : unit -> float
  (** The backend's current time, in seconds since the epoch. *)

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
    'a Openapi_runtime.op ->
    'a Lwt.t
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
    'a Openapi_runtime.op ->
    Openapi_runtime.raw Lwt.t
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
    ('acc -> 'a Openapi_runtime.page -> 'acc Lwt.t) ->
    'acc ->
    'a Openapi_runtime.page Openapi_runtime.op ->
    'acc Lwt.t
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
    'a Openapi_runtime.page Openapi_runtime.op ->
    'a list Lwt.t
  (** All the items of a paginated list. *)

  (** {1 Streaming}

      For large bodies: neither function holds the whole body in memory. *)

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }
  (** See {!Openapi_lwt.type-download}. *)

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
    'a Openapi_runtime.op ->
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
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?log:(Openapi_runtime.Log.event -> unit) ->
    ?user_agent:string ->
    auth:Openapi_runtime.auth ->
    string Lwt_stream.t ->
    'a Openapi_runtime.op ->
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

      E.g. the REST implementations of Cloudflare's services, see
      {!Openapi_runtime.RUNNER}. *)

  module Io : Openapi_runtime.IO with type 'a t = 'a Lwt.t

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
      ?log:(Openapi_runtime.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runtime.Cache.t ->
      Openapi_runtime.auth ->
      t
    (** See {!Openapi_runtime.Config.make}. Without [log], the API's
        ({!Openapi_runtime.API.log}). With [cache] (e.g.
        [Openapi_runtime.Cache.lru ()]), [run], [fold_pages] and [all] make
        conditional requests ({!Openapi_runtime.Cache}). *)

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runtime.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runtime.Cache.t ->
      unit ->
      t
    (** Settings from environment variables, the API's
        ({!Openapi_runtime.API.config_from_env}): e.g. [CLOUDFLARE_API_TOKEN]
        for [Cloudflare_runtime.Api], [OPENAPI_TOKEN] for
        {!Openapi_runtime.Default_api}. Raises [Failure] without
        credentials. In a Worker, pass [~getenv:(Cloudflare_worker.var env)]. *)

    val of_config : ?cache:Openapi_runtime.Cache.t -> Openapi_runtime.Config.t -> t
    val config : t -> Openapi_runtime.Config.t

    (** As the functions above, with the client's settings ([timeout] and
        [retry] can be overridden per call). *)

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
      'a Lwt.t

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
      Openapi_runtime.raw Lwt.t

    val fold_pages :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runtime.error -> unit) ->
      t ->
      ('acc -> 'a Openapi_runtime.page -> 'acc Lwt.t) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc Lwt.t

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
      'a list Lwt.t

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
      download Lwt.t

    val upload :
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      t ->
      string Lwt_stream.t ->
      'a Openapi_runtime.op ->
      'a Lwt.t
  end

  module Runner : Openapi_runtime.RUNNER with module Io = Io and type client = Client.t
end

module Make (_ : Openapi_runtime.API) : S

include S with type download := download
