(** How {!Openapi_async} sends a request and receives its response. This
    virtual module has two implementations: libcurl, in
    [openapi-async.curl], the default, and httpc, in [openapi-async-httpc].
    A program that links [openapi-async-httpc] gets httpc's.

    The runner calls these functions from Async, and the callbacks run in
    Async. It times the transfers itself, and stops them with {!abort}. *)

type t
(** A request and its response. *)

(** A request body's next chunk, as the runner gives it. *)
type chunk =
  | Chunk of string  (** Not empty. *)
  | End  (** The body is over. *)
  | Failed  (** The body cannot be had: the transfer must stop. *)

type failure =
  [ `Transport of string
    (** The request failed, and may have been performed. *)
  | `Not_sent of string
    (** The request was not performed: no byte of it was sent, or the
        server refused it without processing it (HTTP/2's
        [REFUSED_STREAM], or a [GOAWAY] before its stream). The runner
        sends it again whatever its method
        ({!Openapi_runner.Retry.not_sent}). *)
  ]
(** Why a transfer did not complete. *)

val start :
  ?upload:int option * ((chunk -> unit) -> unit) ->
  ?idempotent:bool ->
  ?decode:bool ->
  on_head:(int * (string * string) list -> unit) ->
  on_data:(string -> (unit -> unit) -> unit) ->
  on_done:((unit, failure) result -> unit) ->
  Openapi_runner.http_request ->
  t
(** [start r] starts sending the request [r], and returns at once. Then,
    in order:
    - [on_head] gets the status and headers of the final response. It may
      be called again with the same values, until [on_done].
    - [on_data c ack] gets each chunk [c] of the response's body. The body
      waits until [ack ()] is called, at most for a few chunks.
    - [on_done] gets the outcome, once. After a failure, [on_head] may not
      have been called.

    With [upload], a length if known and a function [pull], the request
    body is streamed: [pull k] gets the next chunk and passes it to [k],
    once. Otherwise the body is [r.body].

    [idempotent] says whether [r] may be sent twice, as the runner decides
    ({!Openapi_runner.Retry.prepare}); by default, whether its method is
    idempotent. With [decode], the transfer may ask for a compressed
    response, and then hands over its body decoded. *)

val abort : t -> unit
(** [abort t] stops [t] at once, and releases what it holds. [on_done]
    then gets an error, unless it has been called already. Calling it
    again does nothing. *)
