(** The HTTP backend of {!Openapi_lwt}. This virtual module has several
    implementations: httpc's, the default ([openapi-lwt.navette-backend]),
    [openapi-lwt-curl] and [openapi-lwt-js]. A
    program that links none of them gets httpc's. *)

type response = {
  status : int;
  headers : (string * string) list;
  body : string;
}
(** A response: its status, headers and body. *)

exception Not_sent of string
(** Raised by {!send} and {!send_stream}, instead of returning [Error],
    for a request that was not performed: no byte of it was sent, or the
    server refused it without processing it (HTTP/2's [REFUSED_STREAM], or
    a [GOAWAY] before its stream). The runner then sends it again whatever
    its method ({!Openapi_runner.Retry.not_sent}). A backend that can
    tell raises it, as httpc's does; the others report every failure as
    [Error]. *)

exception Unsendable of string
(** Raised by {!send} and {!send_stream}, instead of returning [Error],
    for a request that was not sent and that another attempt cannot send
    either: its client is closed, or its URL or the request is invalid.
    The runner gives {!Openapi_runner.constructor-Unsendable}, without
    trying again. httpc's backend raises it; the others do not tell such
    failures apart. *)

val times_attempts : bool
(** Whether {!send} and {!send_stream} honour their [timeout]: httpc's
    backend does, so that a request whose time ran out before it went out
    gives {!Not_sent}. The runner gives the others no more than [timeout]
    itself, and a backend that times attempts a little more, in case it
    overruns. *)

val send :
  ?idempotent:bool ->
  ?decode:bool ->
  ?timeout:float ->
  Openapi_runner.http_request ->
  (response, string) result Lwt.t
(** [send r] sends the request [r], or returns [Error] with a message when
    no response came. [idempotent] says whether [r] may be sent twice, as
    the runner decides ({!Openapi_runner.Retry.prepare}). By default, that
    is whether its method is idempotent. The libcurl backend sends a
    request that must not be sent twice on a new connection, since libcurl
    sends a request again, on another connection, when a reused one turns
    out to be closed.

    With [decode] ([false] by default), the libcurl backend asks for a
    compressed response and hands over its body decoded, while the headers
    still describe it encoded ([Content-Encoding], [Content-Length]).
    Otherwise the body is the bytes as sent. fetch always asks for
    compression, and decodes. [send_stream] does not
    decode.

    [timeout] is the attempt's time limit, in seconds, up to the end of
    the response. A backend that {!times_attempts} fails with
    {!Not_sent}, or [Error], whose message is
    {!Openapi_runner.Retry.timed_out}'s, when it runs out; the others
    ignore it. *)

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
      (** Stops the transfer at once, and releases what it holds: a
          connection or an HTTP/2 stream. Calling it again does nothing.
          [chunks] may then end or fail, so a caller that aborts must not
          trust what it reads afterwards. *)
}
(** A response whose body is streamed. *)

val send_stream :
  ?idempotent:bool ->
  ?timeout:float ->
  ?body:int option * string Lwt_stream.t ->
  Openapi_runner.http_request ->
  (stream_response, string) result Lwt.t
(** [send_stream r] sends the request [r], as {!send} does, but returns as
    soon as the status and headers are known, with the body as a stream.
    With [body], a length if known and the chunks, the request body is
    streamed instead of [r.body]. [timeout] is as {!send}'s, up to the
    response's headers; with [body], up to the moment the request has its
    connection, since the runner times a streamed body while it
    progresses. *)
