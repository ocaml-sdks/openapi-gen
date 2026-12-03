(* GitHub's error codes (its errors' top-level [type]), as a generated
   GitHub SDK is to classify them; others are [`Unknown]. *)

type t =
  [ `Not_found
  | `Forbidden
  | `Rate_limited
  | `Insufficient_scopes
  | `Max_node_limit_exceeded
  | `Unprocessable
  | `Unknown of string ]

let of_code : string -> t = function
  | "NOT_FOUND" -> `Not_found
  | "FORBIDDEN" -> `Forbidden
  | "RATE_LIMITED" -> `Rate_limited
  | "INSUFFICIENT_SCOPES" -> `Insufficient_scopes
  | "MAX_NODE_LIMIT_EXCEEDED" -> `Max_node_limit_exceeded
  | "UNPROCESSABLE" -> `Unprocessable
  | s -> `Unknown s

let to_string : t -> string = function
  | `Not_found -> "`Not_found"
  | `Forbidden -> "`Forbidden"
  | `Rate_limited -> "`Rate_limited"
  | `Insufficient_scopes -> "`Insufficient_scopes"
  | `Max_node_limit_exceeded -> "`Max_node_limit_exceeded"
  | `Unprocessable -> "`Unprocessable"
  | `Unknown s -> "`Unknown " ^ s

(* An error's kind, if it has a code. *)
let of_error (e : Graphql_select.Response.error) = Option.map of_code (Graphql_select.Response.code e)

(* The kinds of a list of errors (Graphql_select.Error.errors,
   Graphql_select_openapi.failure_errors), those without a code left out. *)
let of_errors l = List.filter_map of_error l
