(* type PullRequestConnection: nodes and pageInfo are Connection's. *)

open Openapi_graphql_selection

type t = Types.pull_request_connection

let total_count : (int64, t) Selection.t = Field.scalar "totalCount" "Int" Field.(non_null named) Openapi_runtime.int64
