(** How {!Openapi_async} sends a request and receives its response. This
    virtual module has two implementations: httpc's, the default
    ([openapi-async.navette-backend]), and libcurl's, in
    [openapi-async-curl], which a program may link instead.

    The runner calls these functions from Async, and the callbacks run in
    Async. It times the transfers itself, and stops them with {!abort}. *)

val times_attempts : bool
(** Whether {!start} honours its [timeout]: httpc's backend does, so
    that a request whose time ran out before it went out gives
    [`Not_sent]. The runner gives the others no more than [timeout]
    itself, and a backend that times attempts a little more, in case it
    overruns. *)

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
  | `Unsendable of string
    (** The request was not performed, and another attempt cannot
        perform it either: its client is closed, or its URL or the request
        is invalid. The runner gives
        {!Openapi_runner.constructor-Unsendable}, without trying again. *)
  ]
(** Why a transfer did not complete. *)

val start :
  ?upload:int option * ((chunk -> unit) -> unit) ->
  ?idempotent:bool ->
  ?decode:bool ->
  ?timeout:[ `Start of float | `Headers of float | `Total of float ] ->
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
    response, and then hands over its body decoded.

    [timeout] is the attempt's time limit, in seconds: up to the moment
    the request has its connection ([`Start], for a streamed body, which
    the runner times while it progresses), up to the response's headers,
    or up to its end. A backend that {!times_attempts}
    ends the transfer with [`Not_sent], or [`Transport], whose message is
    {!Openapi_runner.Retry.timed_out}'s, when it runs out; the others
    ignore it. *)

val abort : t -> unit
(** [abort t] stops [t] at once, and releases what it holds. [on_done]
    then gets an error, unless it has been called already. Calling it
    again does nothing. *)
