(* interface Actor: implemented by Bot, EnterpriseUserAccount, Mannequin,
   Organization, User. *)

open Openapi_graphql_selection

type t = Types.actor

(* avatarUrl(size: Int): URI! *)
let avatar_url ?size () : (Types.uri, t) Selection.t =
  Field.scalar "avatarUrl" "URI" Field.(non_null named) ~args:[ Field.opt "size" "Int" Openapi_runtime.int64 size ] Uri.jsont

let login : (string, t) Selection.t = Field.scalar "login" "String" Field.(non_null named) Jsont.string
let url : (Types.uri, t) Selection.t = Field.scalar "url" "URI" Field.(non_null named) Uri.jsont
let on_user (sel : ('a, Types.user) Selection.t) : ('a option, t) Selection.t = Field.on "User" [ "User" ] sel
