(** How openapi-async sends requests: the functions of its backend
    ([Transfer]), which every client uses unless it has a transport of its
    own ([Client.make ~transport]), such as an httpc client with settings
    of its own:
    {[
      let http = Httpc_async.create ~tls ~certificate () in
      Client.make ~transport:(Openapi_async_navette.transport http) auth
    ]}
    A client's transport keeps its own connections: the clients made from
    it ([with_], [foreign]) share them, and the others do not. *)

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
        server refused it without processing it. The runner sends it
        again whatever its method ({!Openapi_runner.Retry.not_sent}). *)
  | `Unsendable of string
    (** The request was not performed, and another attempt cannot
        perform it either: its client is closed, or its URL or the request
        is invalid. *)
  ]
(** Why a transfer did not complete. *)

type t = {
  start :
    ?upload:int option * ((chunk -> unit) -> unit) ->
    ?idempotent:bool ->
    ?decode:bool ->
    ?timeout:[ `Start of float | `Headers of float | `Total of float ] ->
    on_head:(int * (string * string) list -> unit) ->
    on_data:(string -> (unit -> unit) -> unit) ->
    on_done:((unit, failure) result -> unit) ->
    Openapi_runner.http_request ->
    unit ->
    unit;
      (** Starts a transfer, as [Transfer.start] does, and gives the
          function that aborts it, as [Transfer.abort] does. *)
  times_attempts : bool;
      (** Whether [start] honours its [timeout], as
          [Transfer.times_attempts] says. *)
}
(** A transport. *)
