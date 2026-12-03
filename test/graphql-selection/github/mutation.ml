(* type Mutation: the mutation root. *)

open Openapi_graphql_selection
include Openapi_graphql_selection.Mutation

(* addStar(input: AddStarInput!): AddStarPayload *)
let add_star ~(input : Types.add_star_input) (sel : ('a, Types.add_star_payload) Selection.t) :
    ('a option, Types.mutation) Selection.t =
  Field.obj "addStar" "AddStarPayload" Field.named ~args:[ Field.arg "input" "AddStarInput!" Input.jsont input ] sel
