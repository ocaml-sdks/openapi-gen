(** How openapi-lwt sends requests: the functions of its HTTP backend
    ([Openapi_http]), which every client uses unless it has a transport of
    its own ([Client.make ~transport]), such as an httpc client with
    settings of its own:
    {[
      let http = Httpc_lwt.create ~tls ~certificate () in
      Client.make ~transport:(Openapi_lwt_navette.transport http) auth
    ]}
    A client's transport keeps its own connections: the clients made from
    it ([with_], [foreign]) share them, and the others do not. *)

type response = {
  status : int;
  headers : (string * string) list;
  body : string;
}
(** A response: its status, headers and body. *)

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

exception Not_sent of string
(** Raised by [send] and [send_stream], instead of returning [Error], for
    a request that was not performed: no byte of it was sent, or the
    server refused it without processing it (HTTP/2's [REFUSED_STREAM], or
    a [GOAWAY] before its stream). The runner then sends it again whatever
    its method ({!Openapi_runner.Retry.not_sent}). A transport that can
    tell raises it, as httpc's does; the others report every failure as
    [Error]. *)

exception Unsendable of string
(** Raised by [send] and [send_stream], instead of returning [Error], for
    a request that was not sent and that another attempt cannot send
    either: its client is closed, or its URL or the request is invalid.
    The runner gives {!Openapi_runner.constructor-Unsendable}, without
    trying again. httpc's transport raises it; the others do not tell
    such failures apart. *)

type t = {
  send :
    ?idempotent:bool ->
    ?decode:bool ->
    ?timeout:float ->
    Openapi_runner.http_request ->
    (response, string) result Lwt.t;
      (** Sends a request, or gives [Error] with a message when no
          response came: [Openapi_http.send] documents it. *)
  send_stream :
    ?idempotent:bool ->
    ?timeout:float ->
    ?body:int option * string Lwt_stream.t ->
    Openapi_runner.http_request ->
    (stream_response, string) result Lwt.t;
      (** Sends a request and gives its response as soon as its status and
          headers are known: [Openapi_http.send_stream] documents it. *)
  times_attempts : bool;
      (** Whether [send] and [send_stream] honour their [timeout], as
          [Openapi_http.times_attempts] says. *)
}
(** A transport. *)
