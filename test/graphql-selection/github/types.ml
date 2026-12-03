(* The phantom types of GitHub's GraphQL types (those used here), its enum
   types, scalars and input objects: types only, so that the modules of
   the types refer to each other without recursive modules. *)

type query = Openapi_graphql_selection.query
type mutation = Openapi_graphql_selection.mutation

(* Objects. *)
type add_star_payload
type issue
type label
type pull_request
type rate_limit
type repository
type user

(* Interfaces. *)
type actor
type node
type starrable

(* Unions. *)
type issue_or_pull_request

(* Connections. *)
type issue_connection = (issue, [ `IssueConnection ]) Openapi_graphql_selection.connection
type label_connection = (label, [ `LabelConnection ]) Openapi_graphql_selection.connection
type pull_request_connection = (pull_request, [ `PullRequestConnection ]) Openapi_graphql_selection.connection

(* Enums. *)
type issue_order_field = [ `COMMENTS | `CREATED_AT | `UPDATED_AT | `Unknown of string ]
type issue_state = [ `CLOSED | `OPEN | `Unknown of string ]
type order_direction = [ `ASC | `DESC | `Unknown of string ]
type pull_request_state = [ `CLOSED | `MERGED | `OPEN | `Unknown of string ]

(* Scalars. *)
type uri = Uri of string [@@unboxed]

(* Input objects. *)
type add_star_input = [ `AddStarInput ] Openapi_graphql_selection.Input.t
type issue_order = [ `IssueOrder ] Openapi_graphql_selection.Input.t
