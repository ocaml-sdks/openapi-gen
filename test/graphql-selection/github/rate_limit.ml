(* type RateLimit *)

open Graphql_select

type t = Types.rate_limit

let cost : (int64, t) Selection.t = Field.scalar "cost" "Int" Field.(non_null named) Scalar.int
let limit : (int64, t) Selection.t = Field.scalar "limit" "Int" Field.(non_null named) Scalar.int
let node_count : (int64, t) Selection.t = Field.scalar "nodeCount" "Int" Field.(non_null named) Scalar.int
let remaining : (int64, t) Selection.t = Field.scalar "remaining" "Int" Field.(non_null named) Scalar.int
let reset_at : (Ptime.t, t) Selection.t = Field.scalar "resetAt" "DateTime" Field.(non_null named) Scalar.date_time
let used : (int64, t) Selection.t = Field.scalar "used" "Int" Field.(non_null named) Scalar.int
