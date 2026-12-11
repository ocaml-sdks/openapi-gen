(** A runtime with errors of its own, as Google's SDK has: the generated
    code's runtime ({!Openapi_runtime}, included), its own credentials
    ({!auth}), errors ({!error}, {!Front_end.Error}) and runner signature
    ({!RUNNER}), and the runners' modules it keeps ({!Retry}, {!Log},
    {!API}), from {!Openapi_runner}. *)

include module type of struct
  include Openapi_runtime
end

module Retry = Openapi_runner.Retry
module Log = Openapi_runner.Log

module type API = Openapi_runner.API

type auth = Anonymous | Bearer of string  (** Its own credentials. *)

val runner_auth : auth -> Openapi_runner.auth
(** As the runners take them. *)

type error =
  | Failed of string
  | Other of Openapi_runner.error  (** What a runner reported. *)

exception Error of error
(** Raised by this runtime's runners: {!Error}, {!exception-Error}. *)

val classify :
  now:float ->
  status:int ->
  headers:(string * string) list ->
  string ->
  Retry.verdict
(** {!Retry.val-classify}, for its API. *)

module type RUNNER = sig
  type client

  val run : client -> 'a op -> 'a
  (** Fails with {!Front_end.exception-Error}. *)
end
