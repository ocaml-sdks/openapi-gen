(* interface Starrable: implemented by Gist, Repository, Topic. *)

open Openapi_graphql_selection

type t = Types.starrable

let id : (t Id.t, t) Selection.t = Field.scalar "id" "ID" Field.(non_null named) Id.jsont
let stargazer_count : (int64, t) Selection.t = Field.scalar "stargazerCount" "Int" Field.(non_null named) Openapi_runtime.int64
let viewer_has_starred : (bool, t) Selection.t = Field.scalar "viewerHasStarred" "Boolean" Field.(non_null named) Jsont.bool

let on_repository (sel : ('a, Types.repository) Selection.t) : ('a option, t) Selection.t =
  Field.on "Repository" [ "Repository" ] sel
