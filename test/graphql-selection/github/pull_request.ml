(* type PullRequest *)

open Openapi_graphql_selection

type t = Types.pull_request

let author (sel : ('a, Types.actor) Selection.t) : ('a option, t) Selection.t = Field.obj "author" "Actor" Field.named sel
let closed : (bool, t) Selection.t = Field.scalar "closed" "Boolean" Field.(non_null named) Jsont.bool
let created_at : (Ptime.t, t) Selection.t = Field.scalar "createdAt" "DateTime" Field.(non_null named) Openapi_runtime.date_time
let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont

(* labels(after: String, before: String, first: Int, last: Int, orderBy: LabelOrder = {...}): LabelConnection *)
let labels ?after ?before ?first ?last (sel : ('a, Types.label_connection) Selection.t) : ('a option, t) Selection.t =
  Field.obj "labels" "LabelConnection" Field.named
    ~args:
      [
        Field.opt "after" "String" Jsont.string after;
        Field.opt "before" "String" Jsont.string before;
        Field.opt "first" "Int" Jsont.int first;
        Field.opt "last" "Int" Jsont.int last;
      ]
    sel

let merged : (bool, t) Selection.t = Field.scalar "merged" "Boolean" Field.(non_null named) Jsont.bool

let number : (int64, t) Selection.t = Field.scalar "number" "Int" Field.(non_null named) Openapi_runtime.int64

let repository (sel : ('a, Types.repository) Selection.t) : ('a, t) Selection.t =
  Field.obj "repository" "Repository" Field.(non_null named) sel

let state : (Types.pull_request_state, t) Selection.t =
  Field.scalar "state" "PullRequestState" Field.(non_null named) Pull_request_state.jsont

let title : (string, t) Selection.t = Field.scalar "title" "String" Field.(non_null named) Jsont.string
let url : (Types.uri, t) Selection.t = Field.scalar "url" "URI" Field.(non_null named) Uri.jsont
