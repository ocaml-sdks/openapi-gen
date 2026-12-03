(** HTTP backend of {!Openapi_lwt} (virtual module): one implementation
    per environment. *)

type response = { status : int; headers : (string * string) list; body : string }

val send : ?idempotent:bool -> Openapi_runtime.http_request -> (response, string) result Lwt.t
(** [send r] performs [r], or returns [Error] when no response was
    received. [idempotent]: whether [r] may be sent twice (the runners'
    notion, {!Openapi_runtime.Retry.prepare}; by default, whether its
    method is idempotent). With the curl backend, a request that may not
    goes on a new connection: libcurl sends a request again, on another
    connection, when a reused one turns out to be closed. *)

val sleep : float -> unit Lwt.t
(** [sleep s] waits for [s] seconds. *)

val now : unit -> float
(** The current time, in seconds since the epoch. *)

(** {1 Streaming} *)

type stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;  (** The body, as it arrives. *)
  abort : unit -> unit;
      (** Stop the transfer now and release what it holds (connection or
          stream). Idempotent. [chunks] may then end or fail: callers that
          abort must not trust what they read afterwards. *)
}

val send_stream :
  ?idempotent:bool ->
  ?body:int option * string Lwt_stream.t ->
  Openapi_runtime.http_request ->
  (stream_response, string) result Lwt.t
(** Like {!send}, but returns as soon as the status and headers are known,
    with the body as a stream. With [body] (an optional length and chunks),
    the request body is streamed instead of [r.body]. *)
