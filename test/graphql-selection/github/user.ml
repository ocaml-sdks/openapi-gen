(* type User *)

open Openapi_graphql_selection

type t = Types.user

let created_at : (Ptime.t, t) Selection.t = Field.scalar "createdAt" "DateTime" Field.(non_null named) Openapi_runtime.date_time
let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont
let login : (string, t) Selection.t = Field.scalar "login" "String" Field.(non_null named) Jsont.string
let name : (string option, t) Selection.t = Field.scalar "name" "String" Field.named Jsont.string
let url : (Types.uri, t) Selection.t = Field.scalar "url" "URI" Field.(non_null named) Uri.jsont
