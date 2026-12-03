(* type Label *)

open Openapi_graphql_selection

type t = Types.label

let color : (string, t) Selection.t = Field.scalar "color" "String" Field.(non_null named) Jsont.string
let description : (string option, t) Selection.t = Field.scalar "description" "String" Field.named Jsont.string
let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont
let name : (string, t) Selection.t = Field.scalar "name" "String" Field.(non_null named) Jsont.string
