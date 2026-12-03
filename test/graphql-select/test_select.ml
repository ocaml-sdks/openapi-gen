(* Graphql_select without a transport: fields defined as generated code
   would, a document printed, canned responses decoded. *)
open Graphql_select
open Selection

type repository
type issue
type union

let name : (string, repository) Selection.t = Field.scalar "name" "String" Field.(non_null named) Jsont.string
let title : (string, issue) Selection.t = Field.scalar "title" "String" Field.(non_null named) Jsont.string
let state : (string, issue) Selection.t = Field.scalar "state" "IssueState" Field.(non_null named) Jsont.string
let pr_state : (string, union) Selection.t = Field.scalar "state" "PullRequestState" Field.(non_null named) Jsont.string

let repository ~owner ~name (sel : ('a, repository) Selection.t) : ('a option, query) Selection.t =
  Field.obj "repository" "Repository" Field.named
    ~args:[ Field.arg "owner" "String!" Jsont.string owner; Field.arg "name" "String!" Jsont.string name ]
    sel

let issues ?first (sel : ('a, issue) Selection.t) : ('a list, repository) Selection.t =
  Field.obj "issues" "IssueConnection" Field.(non_null named) ~args:[ Field.opt "first" "Int" Jsont.int first ] (Connection.nodes sel)

let item (sel : ('a, union) Selection.t) : ('a option, issue) Selection.t = Field.obj "item" "Item" Field.named sel

let q =
  let+ a = catch (repository ~owner:"ocaml" ~name:"dune" (let+ n = name and+ i = issues ~first:2 title in (n, i)))
  and+ b = catch (repository ~owner:"ocaml" ~name:"nope" name)
  and+ c = repository ~owner:"ocaml" ~name:"dune" (issues ~first:2 (let+ s = state and+ k = item (Field.on "PullRequest" [ "PullRequest" ] pr_state) in (s, k))) in
  (a, b, c)

let pp_error_t ppf e = Error.pp ppf e

let () =
  let r = Query.request q in
  print_string r.query;
  List.iter (fun (v, j) -> Printf.printf "  $%s = %s\n" v (Result.get_ok (Jsont_bytesrw.encode_string Jsont.json j))) r.variables;
  let decode body =
    match Jsont_bytesrw.decode_string (Response.reply_jsont Jsont.json) body with
    | Error e -> print_endline ("cannot parse: " ^ e)
    | Ok reply -> (
        match Query.decode q reply with
        | Ok (a, b, c) ->
            let res pp ppf = function Ok v -> pp ppf v | Error e -> Format.fprintf ppf "Error (%a)" pp_error_t e in
            let opt pp ppf = function Some v -> pp ppf v | None -> Format.fprintf ppf "None" in
            Format.printf "ok: %a; %a; %d issue(s)@."
              (res (opt (fun ppf (n, l) -> Format.fprintf ppf "%s [%s]" n (String.concat ", " l))))
              a
              (res (opt Format.pp_print_string))
              b
              (match c with Some l -> List.length l | None -> 0)
        | Error e -> Format.printf "error: %a@." pp_error_t e)
  in
  decode
    {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":"A","state":"OPEN","item":{"__typename":"PullRequest","state":"MERGED"}},null]}},
       "repository_2":null},
       "errors":[{"type":"NOT_FOUND","path":["repository_2"],"message":"no such repository"}]}|};
  decode
    {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":"A","state":"OPEN","item":null}]}},"repository_2":{"name":"x"}},
       "errors":[{"message":"boom","path":["repository_1","issues","nodes",0,"item","state"]}]}|};
  decode {|{"data":null,"errors":[{"message":"Field 'x' doesn't exist","path":["query","x"]}]}|};
  decode {|{"data":{"repository_1":{"name":"dune","issues":{"nodes":[{"title":1}]}},"repository_2":null}}|}
