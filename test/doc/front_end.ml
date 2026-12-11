include Openapi_runtime
module Retry = Openapi_runner.Retry
module Log = Openapi_runner.Log

module type API = Openapi_runner.API

type auth = Anonymous | Bearer of string

let runner_auth = function
  | Anonymous -> Openapi_runner.Headers []
  | Bearer t -> Openapi_runner.Token t

type error = Failed of string | Other of Openapi_runner.error

exception Error of error

let classify = Retry.classify ~conflict:false

module type RUNNER = sig
  type client

  val run : client -> 'a op -> 'a
end
