(** A library that names [Openapi_oauth2.S], as an SDK's runner does: the
    references of [S]'s documentation must resolve here too. *)

module Oauth : Openapi_oauth2.S with type 'a io := 'a and type http := unit
