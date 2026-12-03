(* type Repository *)

open Openapi_graphql_selection

type t = Types.repository

let created_at : (Ptime.t, t) Selection.t = Field.scalar "createdAt" "DateTime" Field.(non_null named) Openapi_runtime.date_time
let description : (string option, t) Selection.t = Field.scalar "description" "String" Field.named Jsont.string
let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont

(* issue(number: Int!): Issue *)
let issue ~number (sel : ('a, Types.issue) Selection.t) : ('a option, t) Selection.t =
  Field.obj "issue" "Issue" Field.named ~args:[ Field.arg "number" "Int!" Openapi_runtime.int64 number ] sel

(* issueOrPullRequest(number: Int!): IssueOrPullRequest *)
let issue_or_pull_request ~number (sel : ('a, Types.issue_or_pull_request) Selection.t) : ('a option, t) Selection.t =
  Field.obj "issueOrPullRequest" "IssueOrPullRequest" Field.named
    ~args:[ Field.arg "number" "Int!" Openapi_runtime.int64 number ]
    sel

(* issues(after: String, before: String, filterBy: IssueFilters, first: Int,
   labels: [String!], last: Int, orderBy: IssueOrder, states: [IssueState!]):
   IssueConnection! (filterBy left out here) *)
let issues ?after ?before ?first ?labels ?last ?order_by ?states (sel : ('a, Types.issue_connection) Selection.t) :
    ('a, t) Selection.t =
  Field.obj "issues" "IssueConnection" Field.(non_null named)
    ~args:
      [
        Field.opt "after" "String" Jsont.string after;
        Field.opt "before" "String" Jsont.string before;
        Field.opt "first" "Int" Jsont.int first;
        Field.opt "labels" "[String!]" (Jsont.list Jsont.string) labels;
        Field.opt "last" "Int" Jsont.int last;
        Field.opt "orderBy" "IssueOrder" Input.jsont (order_by : Types.issue_order option);
        Field.opt "states" "[IssueState!]" (Jsont.list Issue_state.jsont) states;
      ]
    sel

let name : (string, t) Selection.t = Field.scalar "name" "String" Field.(non_null named) Jsont.string
let name_with_owner : (string, t) Selection.t = Field.scalar "nameWithOwner" "String" Field.(non_null named) Jsont.string

(* pullRequest(number: Int!): PullRequest *)
let pull_request ~number (sel : ('a, Types.pull_request) Selection.t) : ('a option, t) Selection.t =
  Field.obj "pullRequest" "PullRequest" Field.named ~args:[ Field.arg "number" "Int!" Openapi_runtime.int64 number ] sel

(* pullRequests(after: String, baseRefName: String, before: String, first: Int,
   headRefName: String, labels: [String!], last: Int, orderBy: IssueOrder,
   states: [PullRequestState!]): PullRequestConnection! *)
let pull_requests ?after ?base_ref_name ?before ?first ?head_ref_name ?labels ?last ?order_by ?states
    (sel : ('a, Types.pull_request_connection) Selection.t) : ('a, t) Selection.t =
  Field.obj "pullRequests" "PullRequestConnection" Field.(non_null named)
    ~args:
      [
        Field.opt "after" "String" Jsont.string after;
        Field.opt "baseRefName" "String" Jsont.string base_ref_name;
        Field.opt "before" "String" Jsont.string before;
        Field.opt "first" "Int" Jsont.int first;
        Field.opt "headRefName" "String" Jsont.string head_ref_name;
        Field.opt "labels" "[String!]" (Jsont.list Jsont.string) labels;
        Field.opt "last" "Int" Jsont.int last;
        Field.opt "orderBy" "IssueOrder" Input.jsont (order_by : Types.issue_order option);
        Field.opt "states" "[PullRequestState!]" (Jsont.list Pull_request_state.jsont) states;
      ]
    sel

let stargazer_count : (int64, t) Selection.t = Field.scalar "stargazerCount" "Int" Field.(non_null named) Openapi_runtime.int64
let url : (Types.uri, t) Selection.t = Field.scalar "url" "URI" Field.(non_null named) Uri.jsont
