(* union IssueOrPullRequest = Issue | PullRequest *)

open Openapi_graphql_selection

type t = Types.issue_or_pull_request

let on_issue (sel : ('a, Types.issue) Selection.t) : ('a option, t) Selection.t = Field.on "Issue" [ "Issue" ] sel

let on_pull_request (sel : ('a, Types.pull_request) Selection.t) : ('a option, t) Selection.t =
  Field.on "PullRequest" [ "PullRequest" ] sel

(* One case per member, and [other] for the others (members added since),
   given their [__typename]. *)
let cases ?(issue : ('a, Types.issue) Selection.t option)
    ?(pull_request : ('a, Types.pull_request) Selection.t option) ~(other : string -> 'a) () : ('a, t) Selection.t =
  Field.cases ~other
    [ Option.map (Field.case "Issue" [ "Issue" ]) issue; Option.map (Field.case "PullRequest" [ "PullRequest" ]) pull_request ]
