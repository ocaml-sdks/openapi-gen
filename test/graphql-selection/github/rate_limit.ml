(* type RateLimit *)

open Openapi_graphql_selection

type t = Types.rate_limit

let cost : (int64, t) Selection.t = Field.scalar "cost" "Int" Field.(non_null named) Openapi_runtime.int64
let limit : (int64, t) Selection.t = Field.scalar "limit" "Int" Field.(non_null named) Openapi_runtime.int64
let node_count : (int64, t) Selection.t = Field.scalar "nodeCount" "Int" Field.(non_null named) Openapi_runtime.int64
let remaining : (int64, t) Selection.t = Field.scalar "remaining" "Int" Field.(non_null named) Openapi_runtime.int64
let reset_at : (Ptime.t, t) Selection.t = Field.scalar "resetAt" "DateTime" Field.(non_null named) Openapi_runtime.date_time
let used : (int64, t) Selection.t = Field.scalar "used" "Int" Field.(non_null named) Openapi_runtime.int64
