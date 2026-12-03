(* type AddStarPayload *)

open Openapi_graphql_selection

type t = Types.add_star_payload

let client_mutation_id : (string option, t) Selection.t =
  Field.scalar "clientMutationId" "String" Field.named Jsont.string

let starrable (sel : ('a, Types.starrable) Selection.t) : ('a option, t) Selection.t =
  Field.obj "starrable" "Starrable" Field.named sel
