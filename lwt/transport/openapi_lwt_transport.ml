type response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

type stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

exception Not_sent of string
exception Unsendable of string

type t = {
  send :
    ?idempotent:bool ->
    ?decode:bool ->
    ?timeout:float ->
    Openapi_runner.http_request ->
    (response, string) result Lwt.t;
  send_stream :
    ?idempotent:bool ->
    ?timeout:float ->
    ?body:int option * string Lwt_stream.t ->
    Openapi_runner.http_request ->
    (stream_response, string) result Lwt.t;
  times_attempts : bool;
}
