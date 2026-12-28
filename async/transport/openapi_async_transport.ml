type chunk = Chunk of string | End | Failed

type failure =
  [ `Transport of string | `Not_sent of string | `Unsendable of string ]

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
  times_attempts : bool;
}
