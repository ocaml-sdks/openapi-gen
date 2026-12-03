(* input AddStarInput *)

open Openapi_graphql_selection

type t = Types.add_star_input

(* clientMutationId: String; starrableId: ID! *)
let make ?client_mutation_id ~(starrable_id : _ Id.t) () : t =
  Input.make [ Input.opt "clientMutationId" Jsont.string client_mutation_id; Input.field "starrableId" Id.jsont starrable_id ]

let clear_client_mutation_id (t : t) : t = Input.clear "clientMutationId" t
