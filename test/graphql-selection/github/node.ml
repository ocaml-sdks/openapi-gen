(* interface Node: an object with an ID (here: Issue, Label, PullRequest,
   Repository, User, among others). *)

open Openapi_graphql_selection

type t = Types.node

let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont
let on_issue (sel : ('a, Types.issue) Selection.t) : ('a option, t) Selection.t = Field.on "Issue" [ "Issue" ] sel
let on_label (sel : ('a, Types.label) Selection.t) : ('a option, t) Selection.t = Field.on "Label" [ "Label" ] sel

let on_pull_request (sel : ('a, Types.pull_request) Selection.t) : ('a option, t) Selection.t =
  Field.on "PullRequest" [ "PullRequest" ] sel

let on_repository (sel : ('a, Types.repository) Selection.t) : ('a option, t) Selection.t =
  Field.on "Repository" [ "Repository" ] sel

let on_user (sel : ('a, Types.user) Selection.t) : ('a option, t) Selection.t = Field.on "User" [ "User" ] sel
