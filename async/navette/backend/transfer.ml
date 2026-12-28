(* httpc (ocaml-sdks/navette), with its Async driver: one client for the
   program, whose pool keeps connections and shares HTTP/2 ones, through
   Openapi_async_navette's transport, which has the code. ocaml-tls checks
   the certificate chain and the host name against the system's CA
   certificates. *)

type t = unit -> unit
type chunk = Openapi_async_transport.chunk = Chunk of string | End | Failed
type failure = Openapi_async_transport.failure

let times_attempts = Openapi_async_navette.default.times_attempts
let start = Openapi_async_navette.default.start
let abort t = t ()
