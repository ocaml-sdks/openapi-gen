(** The HTTP backend of {!Openapi_lwt}. This virtual module has one
    implementation for each environment: [openapi-lwt-curl],
    [openapi-lwt-cohttp], [openapi-lwt-httpc] and [openapi-lwt-js]. A
    program links one of them. *)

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
    its method ({!Openapi_runner.Retry.not_sent}). The httpc backend raises
    it; the others report every failure as [Error]. *)

val send :
  ?idempotent:bool ->
  ?decode:bool ->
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
    still describe it encoded ([Content-Encoding], [Content-Length]); the
    httpc backend asks for gzip, and drops these two headers from a
    response it decodes. Otherwise the body is the bytes as sent. cohttp never asks for
    compression; fetch always does, and decodes. [send_stream] does not
    decode. *)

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
  ?body:int option * string Lwt_stream.t ->
  Openapi_runner.http_request ->
  (stream_response, string) result Lwt.t
(** [send_stream r] sends the request [r], as {!send} does, but returns as
    soon as the status and headers are known, with the body as a stream.
    With [body], a length if known and the chunks, the request body is
    streamed instead of [r.body]. *)
