(* Graphql_select without a network, with the GitHub modules
   of ./github: printed documents (merging, aliases, variables, type
   conditions, empty selections, mutations), and canned responses decoded
   through the operations (partial data, errors routed by path, requests
   without data, nulls, unknown enum values and union members). *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end
module S = Graphql_select
module O = Graphql_select_openapi
open Github_graphql
open Selection

let json j = Result.get_ok (Jsont_bytesrw.encode_string Jsont.json j)

let print_request title (r : S.Request.t) =
  Printf.printf "== %s\n%s" title r.query;
  if not (String.ends_with ~suffix:"\n" r.query) then print_newline ();
  List.iter (fun (v, j) -> Printf.printf "  $%s = %s\n" v (json j)) r.variables

let query title q = print_request title (Query.request q)
let mutation title q = print_request title (Mutation.request q)

(* Printing. *)

type issue = { number : int64; title : string; labels : string list }

let issue =
  let+ number = Issue.number
  and+ title = Issue.title
  and+ labels = Issue.labels ~first:10 (Connection.nodes Label.name) in
  { number; title; labels = Option.value labels ~default:[] }

let dune_issues ?after () =
  Query.repository ~owner:"ocaml" ~name:"dune"
    (Repository.issues ~first:2 ?after ~states:[ `OPEN ]
       (let+ nodes = Connection.nodes issue and+ page = Connection.page_info in
        (nodes, page)))

let () =
  query "nested: a connection, its nodes and pageInfo" (dune_issues ());
  query "with a cursor" (dune_issues ~after:"Y3Vyc29yOjI=" ());
  Printf.printf "== the document depends only on the shape: other cursor, same document: %b\n"
    ((Query.request (dune_issues ~after:"Y3Vyc29yOjI=" ())).query = (Query.request (dune_issues ~after:"Y3Vyc29yOjQ=" ())).query);
  query "merging: equal arguments merge, recursively"
    (Query.repository ~owner:"ocaml" ~name:"dune"
       (let+ _ = Repository.name
        and+ _ = Repository.issues ~first:10 (Connection.nodes Issue.number)
        and+ _ = Repository.name
        and+ _ = Repository.issues ~first:10 (Connection.nodes Issue.title)
        and+ _ = Repository.issues ~first:5 (Connection.nodes Issue.title)
        and+ _ = Repository.issues ~first:10 (Connection.nodes Issue.url) in
        ()));
  query "two repositories at the root (and+): one request, aliased"
    (let+ a = Query.repository ~owner:"ocaml" ~name:"dune" Repository.stargazer_count
     and+ b = Query.repository ~owner:"ocaml" ~name:"opam" Repository.stargazer_count
     and+ c = Query.repository ~owner:"ocaml" ~name:"dune" Repository.name_with_owner in
     (a, b, c));
  query "a union: state differs in type, title does not"
    (Query.repository ~owner:"ocaml" ~name:"dune"
       (Repository.issue_or_pull_request ~number:1L
          (Issue_or_pull_request.cases
             ~issue:
               (let+ s = Issue.state and+ t = Issue.title in
                (Issue_state.to_string s, t))
             ~pull_request:
               (let+ s = Pull_request.state and+ t = Pull_request.title and+ m = Pull_request.merged in
                (Pull_request_state.to_string s ^ (if m then " (merged)" else ""), t))
             ~other:(fun t -> (t, "?"))
             ())));
  query "an interface: node(id:), on_<type>"
    (Query.node ~id:(Id.of_string "I_kwDOAB")
       (let+ id = Node.id
        and+ i = Node.on_issue (let+ n = Issue.number and+ a = Issue.author Actor.login in (n, a))
        and+ p = Node.on_pull_request Pull_request.number
        and+ u = Node.on_user (Selection.map Option.some User.login) in
        (id, i, p, u)));
  query "a field with a sub-selection in two fragments: two response keys"
    (Query.node ~id:(Id.of_string "I_kwDOAB")
       (let+ i = Node.on_issue (Issue.author Actor.login)
        and+ p = Node.on_pull_request (Pull_request.author Actor.url) in
        (i, p)));
  query "empty selections" (let+ () = Query.viewer (pure ()) and+ () = pure () in ());
  query "nothing at all" (pure ());
  query "an input object, a date, an enum list"
    (Query.repository ~owner:"ocaml" ~name:"dune"
       (Repository.issues ~last:3 ~labels:[ "bug" ] ~states:[ `OPEN; `Unknown "LOCKED" ]
          ~order_by:(Issue_order.make ~direction:`DESC ~field:`CREATED_AT ())
          (Connection.nodes Issue.created_at)));
  query "a required root, rate limit"
    (let+ v = Query.viewer User.login and+ r = Selection.required (Query.rate_limit Rate_limit.cost) in
     (v, r));
  print_request "an operation name" (Query.request ~operation_name:"Viewer" (Query.viewer User.login));
  print_request "compact: a union, aliases, an interface"
    (Query.request ~compact:true ~operation_name:"Compact"
       (let+ a =
          Query.repository ~owner:"ocaml" ~name:"dune"
            (Repository.issue_or_pull_request ~number:1L
               (Issue_or_pull_request.cases
                  ~issue:(let+ _ = Issue.state and+ _ = Issue.title in ())
                  ~pull_request:(let+ _ = Pull_request.state and+ _ = Pull_request.title in ())
                  ~other:ignore ()))
        and+ b = Query.node ~id:(Id.of_string "I_1") (Node.on_issue (Issue.author Actor.login))
        and+ c = Query.viewer (pure ()) in
        (a, b, c)));
  let star id = Mutation.add_star ~input:(Add_star_input.make ~starrable_id:(Id.of_string id) ()) Add_star_payload.client_mutation_id in
  mutation "mutations are never merged"
    (let+ a = star "R_1" and+ b = star "R_1" and+ c = star "R_2" in
     (a, b, c));
  print_request "compact: a mutation" (Mutation.request ~compact:true (let+ a = star "R_1" and+ b = star "R_2" in (a, b)));
  print_request "compact: no variables" (Query.request ~compact:true (Query.viewer (let+ a = User.login and+ () = pure () in a)));
  mutation "an explicit null"
    (Mutation.add_star
       ~input:
         (Add_star_input.make ~starrable_id:(Id.of_string "R_1") ~client_mutation_id:"x" ()
         |> Add_star_input.clear_client_mutation_id)
       (Add_star_payload.starrable Starrable.viewer_has_starred));
  let op = O.Query.op (Query.viewer User.login) and m = O.Mutation.op (star "R_1") in
  let http = R.to_http ~base_url:"https://api.github.com" ~auth:(R.Token "t") op in
  Printf.printf "== operations\n  query: %s %s, idempotent %b\n  mutation: idempotent %b\n  body: %s\n" http.meth http.url
    (op.idempotent = Some true) (m.idempotent = Some true) (Option.get http.body)

(* Decoding: canned responses through the operations, as a runner would
   decode them. *)

let decode ?(status = 200) (op : ('a, S.Error.t) result R.op) body =
  O.result (R.of_http op ~status body)

let show pp title op body =
  Printf.printf "== %s\n" title;
  match decode op body with
  | Ok v -> Format.printf "  ok: %a@." pp v
  | Error e ->
      Format.printf "  error: %a@." O.pp_failure e;
      let kinds = List.map Error_kind.to_string (Error_kind.of_errors (O.failure_errors e)) in
      if kinds <> [] then Printf.printf "  kinds: %s\n" (String.concat ", " kinds)

let pp_list pp = Format.pp_print_list ~pp_sep:(fun ppf () -> Format.fprintf ppf ";@ ") pp
let pp_opt pp ppf = function None -> Format.fprintf ppf "None" | Some v -> Format.fprintf ppf "Some %a" pp v
let pp_issue ppf i = Format.fprintf ppf "#%Ld %S [%s]" i.number i.title (String.concat ", " i.labels)

let pp_page ppf (p : S.Connection.page_info) =
  Format.fprintf ppf "{next %b, cursor %s}" p.has_next_page (Option.value p.end_cursor ~default:"-")

let pp_issues = pp_opt (fun ppf (l, p) -> Format.fprintf ppf "[%a] %a" (pp_list pp_issue) l pp_page p)
let pp_result pp ppf = function Ok v -> pp ppf v | Error e -> Format.fprintf ppf "Error (%a)" S.Error.pp e

let issues_op = O.Query.op (dune_issues ())

let issue_json n title labels =
  Printf.sprintf {|{"number":%d,"title":%S,"labels":{"nodes":[%s]}}|} n title
    (String.concat "," (List.map (Printf.sprintf {|{"name":%S}|}) labels))

let () =
  show pp_issues "a connection" issues_op
    (Printf.sprintf {|{"data":{"repository":{"issues":{"nodes":[%s,%s],"pageInfo":{"hasNextPage":true,"endCursor":"Y3Vyc29yOjI="}}}}}|}
       (issue_json 12 "A" [ "bug"; "easy" ]) (issue_json 15 "B" []));
  show pp_issues "a null node, no error: left out" issues_op
    (Printf.sprintf {|{"data":{"repository":{"issues":{"nodes":[null,%s],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}|}
       (issue_json 15 "B" []));
  show pp_issues "a null node with an error under it: the error" issues_op
    (Printf.sprintf
       {|{"data":{"repository":{"issues":{"nodes":[null,%s],"pageInfo":{"hasNextPage":false,"endCursor":null}}}},
          "errors":[{"type":"FORBIDDEN","message":"Resource not accessible","path":["repository","issues","nodes",0,"title"]}]}|}
       (issue_json 15 "B" []));
  show pp_issues "a missing repository: not None, but its error" issues_op
    {|{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","path":["repository"],"locations":[{"line":2,"column":3}],"message":"Could not resolve to a Repository with the name 'ocaml/dune'."}]}|};
  show pp_issues "a null repository without error" issues_op {|{"data":{"repository":null}}|};
  show pp_issues "a response without data (validation): rejected" issues_op
    {|{"errors":[{"path":["query","repository","stars"],"extensions":{"code":"undefinedField"},"locations":[{"line":3,"column":5}],"message":"Field 'stars' doesn't exist on type 'Repository'"}]}|};
  show pp_issues "the node limit" issues_op
    {|{"data":null,"errors":[{"type":"MAX_NODE_LIMIT_EXCEEDED","message":"This query requests up to 1,000,000 nodes which exceeds the maximum limit of 500,000."}]}|};
  show pp_issues "an error that no null explains" issues_op
    {|{"data":{"repository":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}},"errors":[{"type":"SOMETHING_NEW","message":"?","path":["repository","issues"]}]}|};
  show pp_issues "a value that does not decode" issues_op
    {|{"data":{"repository":{"issues":{"nodes":[{"number":"x","title":"A","labels":null}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}|};
  show pp_issues "a missing key" issues_op {|{"data":{"repository":{"issues":{"nodes":[{"title":"A","labels":null}]}}}}|};
  print_endline "== an HTTP failure";
  match decode ~status:502 issues_op "" with
  | Error (`Failed e) -> Format.printf "  `Failed (%a)@." R.pp_error e
  | _ -> print_endline "  ?"

(* Error-induced nulls: a non-null field fails, its nullable ancestor is
   null, the error is at the leaf. *)
let () =
  let q =
    Query.repository ~owner:"ocaml" ~name:"dune"
      (Repository.issues ~first:1
         (Connection.nodes
            (let+ n = Issue.number and+ a = Issue.author Actor.login in
             (n, a))))
  in
  let pp = pp_opt (pp_list (fun ppf (n, a) -> Format.fprintf ppf "#%Ld by %a" n (pp_opt Format.pp_print_string) a)) in
  show pp "a nullable author: null" (O.Query.op q) {|{"data":{"repository":{"issues":{"nodes":[{"number":1,"author":null}]}}}}|};
  show pp "a nullable author, nulled by an error under it" (O.Query.op q)
    {|{"data":{"repository":{"issues":{"nodes":[{"number":1,"author":null}]}}},"errors":[{"message":"boom","path":["repository","issues","nodes",0,"author","login"]}]}|};
  show pp "an error elsewhere: not the author's, unexplained" (O.Query.op q)
    {|{"data":{"repository":{"issues":{"nodes":[{"number":1,"author":{"login":"x"}}]}}},"errors":[{"message":"boom","path":["repository","issues","nodes",1]}]}|}

(* Aliases: each decoder reads its response key; errors by full path. *)
let () =
  let repo name = Query.repository ~owner:"ocaml" ~name Repository.stargazer_count in
  let pp = pp_opt (fun ppf -> Format.fprintf ppf "%Ld") in
  let both = O.Query.op (let+ a = repo "dune" and+ b = repo "nope" in (a, b)) in
  let body =
    {|{"data":{"repository_1":{"stargazerCount":1700},"repository_2":null},"errors":[{"type":"NOT_FOUND","path":["repository_2"],"message":"Could not resolve to a Repository with the name 'ocaml/nope'."}]}|}
  in
  show (fun ppf (a, b) -> Format.fprintf ppf "%a, %a" pp a pp b) "two repositories, one missing" both body;
  let caught = O.Query.op (let+ a = Selection.catch (repo "dune") and+ b = Selection.catch (repo "nope") in (a, b)) in
  show
    (fun ppf (a, b) -> Format.fprintf ppf "%a,@ %a" (pp_result pp) a (pp_result pp) b)
    "the same, each caught" caught body;
  show
    (fun ppf -> Format.fprintf ppf "%Ld")
    "required, null" (O.Query.op (Selection.required (repo "dune"))) {|{"data":{"repository":null}}|}

(* Type conditions: __typename decides; unknown members and enum values. *)
let () =
  let item =
    Issue_or_pull_request.cases
      ~issue:
        (let+ s = Issue.state and+ t = Issue.title in
         Printf.sprintf "issue %S, %s" t (Issue_state.to_string s))
      ~pull_request:
        (let+ s = Pull_request.state and+ t = Pull_request.title in
         Printf.sprintf "pull request %S, %s" t
           (match s with `MERGED -> "merged" | `OPEN | `CLOSED -> "not merged" | `Unknown s -> "unknown state " ^ s))
      ~other:(fun t -> "other: " ^ t)
      ()
  in
  let op =
    O.Query.op
      (Query.repository ~owner:"ocaml" ~name:"dune"
         (let+ a = Repository.issue_or_pull_request ~number:1L item
          and+ b = Repository.issue_or_pull_request ~number:2L item
          and+ c = Repository.issue_or_pull_request ~number:3L item
          and+ d = Repository.issue_or_pull_request ~number:4L item in
          [ a; b; c; d ]))
  in
  show
    (pp_opt (pp_list (pp_opt Format.pp_print_string)))
    "a union: cases, other, an unknown enum value" op
    {|{"data":{"repository":{
        "issueOrPullRequest_1":{"__typename":"Issue","state_1":"OPEN","title":"A"},
        "issueOrPullRequest_2":{"__typename":"PullRequest","state_2":"MERGED","title":"B"},
        "issueOrPullRequest_3":{"__typename":"Discussion"},
        "issueOrPullRequest_4":{"__typename":"PullRequest","state_2":"DRAFTED","title":"D"}}}}|};
  let node =
    O.Query.op
      (Query.node ~id:(Id.of_string "I_1")
         (let+ id = Node.id
          and+ i = Node.on_issue (let+ c = Issue.created_at and+ n = Issue.number in (c, n))
          and+ p = Node.on_pull_request Pull_request.number in
          (id, i, p)))
  in
  show
    (pp_opt (fun ppf (id, i, p) ->
         Format.fprintf ppf "%a, issue %a, pull request %a" Id.pp id
           (pp_opt (fun ppf (c, n) -> Format.fprintf ppf "#%Ld of %a" n (Ptime.pp_rfc3339 ()) c))
           i
           (pp_opt (fun ppf -> Format.fprintf ppf "#%Ld"))
           p))
    "an interface: on_<type>, a date, an int64" node
    {|{"data":{"node":{"id":"I_1","__typename":"Issue","createdAt":"2026-12-02T10:15:40+01:00","number":3000000001}}}|}

(* Lists: nodes(ids:), Selection.list with catch, __typename, and
   Query.decode on a reply. *)
let () =
  let ids = List.map Id.of_string [ "I_1"; "X_2"; "I_3" ] in
  let q = Query.nodes ~ids (let+ t = Selection.typename and+ n = Node.on_issue Issue.number in (t, n)) in
  query "nodes(ids:)" q;
  let pp = pp_list (pp_opt (fun ppf (t, n) -> Format.fprintf ppf "%s %a" t (pp_opt (fun ppf -> Format.fprintf ppf "#%Ld")) n)) in
  show pp "a null element, no error" (O.Query.op q)
    {|{"data":{"nodes":[{"__typename":"Issue","number":1},null,{"__typename":"PullRequest"}]}}|};
  show pp "a null element, its error" (O.Query.op q)
    {|{"data":{"nodes":[{"__typename":"Issue","number":1},null,{"__typename":"PullRequest"}]},"errors":[{"type":"NOT_FOUND","path":["nodes",1],"message":"Could not resolve to a node with the global id of 'X_2'"}]}|};
  let numbered =
    Query.repository ~owner:"ocaml" ~name:"dune"
      (Selection.list
         (List.map (fun n -> Selection.catch (Repository.issue_or_pull_request ~number:n (Issue_or_pull_request.on_issue Issue.title)))
            [ 1L; 2L; 3L ]))
  in
  show
    (pp_opt (pp_list (pp_result (pp_opt (pp_opt Format.pp_print_string)))))
    "Selection.list, each caught" (O.Query.op numbered)
    {|{"data":{"repository":{"issueOrPullRequest_1":{"__typename":"Issue","title":"A"},"issueOrPullRequest_2":{"__typename":"PullRequest"},"issueOrPullRequest_3":null}},
       "errors":[{"type":"NOT_FOUND","path":["repository","issueOrPullRequest_3"],"message":"Could not resolve to an issue or pull request with the number of 3."}]}|};
  print_endline "== Query.decode";
  let reply data errors = { S.Response.data = Some data; errors } in
  let data = Jsont_bytesrw.decode_string Jsont.json {|{"viewer":{"login":"octocat"}}|} |> Result.get_ok in
  (match Query.decode (Query.viewer User.login) (reply data []) with
  | Ok l -> Printf.printf "  ok: %s\n" l
  | Error e -> Format.printf "  error: %a@." S.Error.pp e);
  match Query.decode (Query.viewer User.login) { S.Response.data = None; errors = [] } with
  | Ok _ -> print_endline "  ok?"
  | Error e -> Format.printf "  no data: %a@." S.Error.pp e

(* Mutations, and running with a runner. *)
module Fake = struct
  module Io = struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail = raise
    let catch f h = try f () with e -> h e
  end

  type client = string

  let run (body : client) op =
    let r = R.to_http ~base_url:"https://x" ~auth:(R.Headers []) op in
    Printf.printf "  sent: %s\n" (Option.get r.body);
    R.of_http op ~status:200 body
end

module Run = O.Make (Fake)

let () =
  print_endline "== a mutation, run";
  let star id = Mutation.add_star ~input:(Add_star_input.make ~starrable_id:(Id.of_string id) ()) Add_star_payload.client_mutation_id in
  match
    Run.run {|{"data":{"addStar_1":{"clientMutationId":null},"addStar_2":{"clientMutationId":"m"}}}|}
      (O.Mutation.op (let+ a = star "R_1" and+ b = star "R_1" in (a, b)))
  with
  | Ok (a, b) -> Printf.printf "  ok: %s, %s\n" (Option.value (Option.join a) ~default:"-") (Option.value (Option.join b) ~default:"-")
  | Error e -> Format.printf "  error: %a@." O.pp_failure e
