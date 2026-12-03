(* type Query: the query root. *)

open Openapi_graphql_selection
include Openapi_graphql_selection.Query

(* node(id: ID!): Node *)
let node ~(id : _ Id.t) (sel : ('a, Types.node) Selection.t) : ('a option, Types.query) Selection.t =
  Field.obj "node" "Node" Field.named ~args:[ Field.arg "id" "ID!" Id.jsont id ] sel

(* rateLimit(dryRun: Boolean = false): RateLimit *)
let rate_limit ?dry_run (sel : ('a, Types.rate_limit) Selection.t) : ('a option, Types.query) Selection.t =
  Field.obj "rateLimit" "RateLimit" Field.named ~args:[ Field.opt "dryRun" "Boolean" Jsont.bool dry_run ] sel

(* repository(followRenames: Boolean = true, name: String!, owner: String!): Repository *)
let repository ?follow_renames ~name ~owner (sel : ('a, Types.repository) Selection.t) :
    ('a option, Types.query) Selection.t =
  Field.obj "repository" "Repository" Field.named
    ~args:
      [
        Field.opt "followRenames" "Boolean" Jsont.bool follow_renames;
        Field.arg "name" "String!" Jsont.string name;
        Field.arg "owner" "String!" Jsont.string owner;
      ]
    sel

(* viewer: User! *)
let viewer (sel : ('a, Types.user) Selection.t) : ('a, Types.query) Selection.t =
  Field.obj "viewer" "User" Field.(non_null named) sel

(* nodes(ids: [ID!]!): [Node]! *)
let nodes ~(ids : _ Id.t list) (sel : ('a, Types.node) Selection.t) : ('a option list, Types.query) Selection.t =
  Field.obj "nodes" "Node" Field.(non_null (list named)) ~args:[ Field.arg "ids" "[ID!]!" (Jsont.list Id.jsont) ids ] sel
