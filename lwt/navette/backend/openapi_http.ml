(* httpc (ocaml-sdks/navette), with its Lwt driver: one client for the
   program, whose pool keeps connections and shares HTTP/2 ones, through
   Openapi_lwt_navette's transport, which has the code. ocaml-tls checks
   the certificate chain and the host name against the system's CA
   certificates. *)

exception Not_sent = Openapi_lwt_transport.Not_sent
exception Unsendable = Openapi_lwt_transport.Unsendable

type response = Openapi_lwt_transport.response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

type stream_response = Openapi_lwt_transport.stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

let times_attempts = Openapi_lwt_navette.default.times_attempts
let send = Openapi_lwt_navette.default.send
let send_stream = Openapi_lwt_navette.default.send_stream
let sleep = Lwt_unix.sleep
let now = Unix.gettimeofday
