(* Graphql_select_openapi without a network: requests, decoded replies, the
   classification of rate limits in a 200, and a connection folded over a
   fake runner answering canned pages. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end
module G = Graphql_select_openapi
module Response = Graphql_select.Response

type repo = { name : string; stars : int }

let repo_jsont =
  Jsont.Object.map (fun name stars -> { name; stars })
  |> Jsont.Object.mem "name" Jsont.string ~enc:(fun r -> r.name)
  |> Jsont.Object.mem "stargazerCount" Jsont.int ~dec_absent:0 ~enc:(fun r -> r.stars)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let data_jsont = Jsont.Object.map Fun.id |> Jsont.Object.mem "repository" (Jsont.option repo_jsont) ~enc:Fun.id |> Jsont.Object.finish
let query = "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { name stargazerCount } }"

let () =
  print_endline "request:";
  let op =
    G.op ~query ~variables:[ ("owner", Jsont.Json.string "ocaml"); ("name", G.var Jsont.string "dune") ] data_jsont
  in
  let r = R.to_http ~base_url:"https://api.github.com" ~auth:(R.Token "t") op in
  Printf.printf "  %s %s idempotent=%b\n  %s\n" r.meth r.url (op.idempotent = Some true) (Option.get r.body);
  let m = G.op ~query:"  # a comment\n mutation { addStar(input: {starrableId: \"x\"}) { clientMutationId } }" Jsont.json in
  Printf.printf "  mutation: idempotent=%b\n" (m.idempotent = Some true)

let show name body =
  let op = G.op ~query data_jsont in
  match R.of_http op ~status:200 body with
  | Ok { data; errors } ->
      Printf.printf "  %s: data %s, %d error(s)%s\n" name
        (match data with Some (Some r) -> Printf.sprintf "%s (%d)" r.name r.stars | Some None -> "null repository" | None -> "-")
        (List.length errors)
        (String.concat "" (List.map (fun e -> Format.asprintf "; %a" Response.pp_error e) errors))
  | Error e ->
      Format.printf "  %s: error %a@." name R.pp_error e;
      List.iter
        (fun (e : Response.error) ->
          Format.printf "    %a, locations [%s], extensions %s@." Response.pp_error e
            (String.concat "; " (List.map (fun (l : Response.location) -> Printf.sprintf "%d:%d" l.line l.column) e.locations))
            (match e.extensions with Some j -> Result.get_ok (Jsont_bytesrw.encode_string Jsont.json j) | None -> "-"))
        (G.errors e)

let () =
  print_endline "replies:";
  show "data" {|{"data":{"repository":{"name":"dune","stargazerCount":1700}}}|};
  show "partial"
    {|{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","path":["repository"],"locations":[{"line":1,"column":45}],"message":"Could not resolve to a Repository with the name 'ocaml/nope'."}]}|};
  show "errors"
    {|{"errors":[{"path":["query","repository","stars"],"extensions":{"code":"undefinedField","typeName":"Repository","fieldName":"stars"},"locations":[{"line":1,"column":70}],"message":"Field 'stars' doesn't exist on type 'Repository'"}]}|};
  show "no data, no errors" {|{}|}

let () =
  print_endline "classification (the github profile's rules: Graphql.classify):";
  let rules = { R.Retry.github_rules with classify = G.classify R.Retry.github_rules.classify } in
  let now = 1_700_000_000. in
  let case name ~status ~headers body =
    let op = G.op ~query data_jsont in
    match R.Retry.decode ~rules ~now ~headers op ~status body with
    | `Ok _ -> Printf.printf "  %s: ok\n" name
    | `Error (e, v) ->
        Format.printf "  %s: %s; %a@." name
          (match v with
          | R.Retry.Fail -> "fail"
          | Retry { delay; safe } -> Printf.sprintf "retry (delay %s, safe %b)" (match delay with Some d -> Printf.sprintf "%gs" d | None -> "-") safe
          | Rate_limit { delay; reset; _ } ->
              Printf.sprintf "rate limit (delay %s, reset %s)"
                (match delay with Some d -> Printf.sprintf "%gs" d | None -> "-")
                (match reset with Some r -> R.utc r | None -> "-"))
          R.pp_error e
  in
  let limited = {|{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded for user ID 1."}]}|} in
  case "RATE_LIMITED, reset in 2 min" ~status:200
    ~headers:[ ("X-RateLimit-Remaining", "0"); ("X-RateLimit-Reset", "1700000120") ] limited;
  case "RATE_LIMITED, no headers" ~status:200 ~headers:[] limited;
  case "an error, remaining 0" ~status:200
    ~headers:[ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "1700000030") ]
    {|{"errors":[{"message":"Something went wrong"}]}|};
  case "an error, remaining 10" ~status:200 ~headers:[ ("x-ratelimit-remaining", "10") ] {|{"errors":[{"message":"Something went wrong"}]}|};
  case "502 (a timeout)" ~status:502 ~headers:[] "Bad Gateway";
  case "403 secondary limit" ~status:403 ~headers:[ ("retry-after", "30") ]
    {|{"message":"You have exceeded a secondary rate limit."}|};
  case "data" ~status:200 ~headers:[ ("x-ratelimit-remaining", "0") ] {|{"data":{"repository":null}}|};
  (* Other APIs' codes, in extensions.code. *)
  case "Linear's RATELIMITED" ~status:200 ~headers:[ ("retry-after", "5") ]
    {|{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}|};
  case "Shopify's THROTTLED" ~status:200 ~headers:[]
    {|{"errors":[{"message":"Throttled","extensions":{"code":"THROTTLED","documentation":"https://shopify.dev/api/usage/rate-limits"}}]}|};
  case "another code" ~status:200 ~headers:[] {|{"errors":[{"message":"No","extensions":{"code":"FORBIDDEN"}}]}|};
  let rules = { R.Retry.github_rules with classify = G.classify ~codes:[ "SLOW_DOWN" ] R.Retry.github_rules.classify } in
  let case name body =
    match R.Retry.decode ~rules ~now ~headers:[] (G.op ~query data_jsont) ~status:200 body with
    | `Error (_, R.Retry.Rate_limit _) -> Printf.printf "  ~codes:[SLOW_DOWN], %s: rate limit\n" name
    | `Error _ -> Printf.printf "  ~codes:[SLOW_DOWN], %s: not a rate limit\n" name
    | `Ok _ -> print_endline "ok?"
  in
  case "SLOW_DOWN" {|{"errors":[{"message":"Slow down","extensions":{"code":"SLOW_DOWN"}}]}|};
  case "RATE_LIMITED" {|{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}|}

(* A runner answering canned pages, by the [after] variable. *)
module Fake = struct
  module Io = struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail = raise
    let catch f h = try f () with e -> h e
  end

  type client = string option -> string

  let run (client : client) (op : 'a R.op) =
    let r = R.to_http ~base_url:"https://x" ~auth:(R.Headers []) op in
    let body = Option.get r.body in
    let after =
      match R.decode_json (Jsont.Object.map Fun.id |> Jsont.Object.mem "variables" (Jsont.Object.as_string_map Jsont.json) ~dec_absent:R.String_map.empty ~enc:Fun.id |> Jsont.Object.skip_unknown |> Jsont.Object.finish) body with
      | Ok m -> Option.bind (R.String_map.find_opt "after" m) (fun j -> Result.to_option (Jsont.Json.decode Jsont.string j))
      | Error _ -> None
    in
    Printf.printf "  request: after=%s\n" (Option.value ~default:"-" after);
    R.of_http op ~status:200 (client after)
end

module F = G.Make (Fake)

let () =
  print_endline "connection:";
  let pages = function
    | None -> {|{"data":{"viewer":{"repositories":{"nodes":[{"name":"a"},{"name":"b"}],"pageInfo":{"hasNextPage":true,"endCursor":"Y3Vyc29yOjI="}}}}}|}
    | Some "Y3Vyc29yOjI=" -> {|{"data":{"viewer":{"repositories":{"nodes":[{"name":"c"},null],"pageInfo":{"hasNextPage":false,"endCursor":"Y3Vyc29yOjM="}}}}}|}
    | Some _ -> {|{"errors":[{"message":"bad cursor"}]}|}
  in
  let viewer_jsont =
    Jsont.Object.map Fun.id
    |> Jsont.Object.mem "viewer"
         (Jsont.Object.map Fun.id |> Jsont.Object.mem "repositories" (Graphql_select.Connection.jsont repo_jsont) ~enc:Fun.id |> Jsont.Object.finish)
         ~enc:Fun.id
    |> Jsont.Object.finish
  in
  let q = "query($after: String) { viewer { repositories(first: 2, after: $after) { nodes { name } pageInfo { hasNextPage endCursor } } } }" in
  (match F.fold_connection pages ~query:q viewer_jsont ~connection:Fun.id (fun acc l -> acc @ List.map (fun r -> r.name) l) [] with
  | Ok names -> Printf.printf "  repositories: %s\n" (String.concat ", " names)
  | Error (`Request e) -> Format.printf "  error %a@." R.pp_error e
  | Error (`Graphql l) -> Printf.printf "  %d GraphQL error(s)\n" (List.length l));
  match
    F.fold_connection pages ~variables:[ ("after", Jsont.Json.string "zzz") ] ~query:q viewer_jsont ~connection:Fun.id
      (fun acc l -> acc @ l) []
  with
  | Ok _ -> print_endline "  ok?"
  | Error (`Request e) -> Format.printf "  from a bad cursor: %a@." R.pp_error e
  | Error (`Graphql l) -> Printf.printf "  %d GraphQL error(s)\n" (List.length l)
