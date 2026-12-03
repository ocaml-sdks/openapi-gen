(** A runtime that keeps everything, as Cloudflare's SDK has: both
    modules included ({!Openapi_runtime}, {!Openapi_runner}: nothing in
    common), its own {!Log}, {!to_http} and {!version} replacing theirs.
    Failures raise {!Both.Error}, {!Openapi_runner.Error}. *)

include module type of struct
  include Openapi_runtime
end

include module type of struct
  include Openapi_runner
end

val to_http : ?user_agent:string -> auth:auth -> 'a op -> http_request
(** With its base URL. *)

val version : string

module Log : sig
  include module type of struct
    include Log
  end

  val to_stderr : event -> unit
  (** On stderr, after [[both]]. *)
end
