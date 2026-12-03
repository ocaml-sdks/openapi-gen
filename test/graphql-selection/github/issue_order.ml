(* input IssueOrder: ways in which lists of issues can be ordered upon return. *)

open Openapi_graphql_selection

type t = Types.issue_order

(* direction: OrderDirection!; field: IssueOrderField! *)
let make ~(direction : Types.order_direction) ~(field : Types.issue_order_field) () : t =
  Input.make [ Input.field "direction" Order_direction.jsont direction; Input.field "field" Issue_order_field.jsont field ]
