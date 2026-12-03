(* The github profile's code: responses by status, and the Api. *)
module G = Gen_test_github
module R = Openapi_runtime

let () =
  let stats status body =
    match R.of_http (G.Repos.get_contributors_stats ~owner:"o" ~repo:"r" ()) ~status body with
    | Ok None -> Printf.printf "stats %d: no content\n" status
    | Ok (Some (Success l)) -> Printf.printf "stats %d: Ok, %d contributor(s)\n" status (List.length l)
    | Ok (Some (Accepted _)) -> Printf.printf "stats %d: Accepted (being computed)\n" status
    | Ok (Some (Other _)) -> Printf.printf "stats %d: Other\n" status
    | Error e -> Format.printf "stats %d: %a@." status R.pp_error e
  in
  stats 200 {|[{"total":3},{"total":5}]|};
  stats 202 "{}";
  stats 204 "";
  let deploy status body =
    let op = G.Repos.create_deployment ~owner:"o" ~repo:"r" ~body:(G.Repos.Create_deployment_body.make ~ref:"main" ()) () in
    match R.of_http op ~status body with
    | Ok (Created d) -> Printf.printf "deployment %d: Created %Ld\n" status d.id
    | Ok (Accepted a) -> Printf.printf "deployment %d: Accepted, %s\n" status (Option.value ~default:"-" a.message)
    | Ok (Other _) -> Printf.printf "deployment %d: Other\n" status
    | Error e -> Format.printf "deployment %d: %a@." status R.pp_error e
  in
  deploy 201 {|{"id":42,"ref":"main"}|};
  deploy 202 {|{"message":"Auto-merged main into topic-branch on deployment."}|};
  match R.of_http (G.Repos.get ~owner:"o" ~repo:"r" ()) ~status:200 {|{"id":1,"ref":"x"}|} with
  | Ok d -> Printf.printf "get: %s (the single-2xx case)\n" d.ref
  | Error e -> Format.printf "get: %a@." R.pp_error e

let () =
  let r = R.to_http ~base_url:"https://api.github.com" ~auth:(R.with_headers G.Api.headers (R.Token "t")) (G.Repos.get ~owner:"o" ~repo:"r" ()) in
  List.iter (fun (k, v) -> if k <> "User-Agent" && k <> "Authorization" then Printf.printf "%s: %s\n" k v) r.headers;
  let r =
    R.to_http ~base_url:"https://api.github.com"
      ~auth:(R.with_headers G.Api.headers (R.Headers [ ("Authorization", "token t"); ("Accept", "application/vnd.github.raw+json") ]))
      (G.Repos.get ~owner:"o" ~repo:"r" ())
  in
  List.iter (fun (k, v) -> if k <> "User-Agent" && k <> "Authorization" then Printf.printf "with the credentials' Accept: %s: %s\n" k v) r.headers;
  (* GraphQL's rate limits, by the Api's rules. *)
  let op = Graphql_select_openapi.op ~query:"{ viewer { login } }" Jsont.json in
  match
    R.Retry.decode ~rules:G.Api.retry_rules ~now:0. ~headers:[ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "30") ] op
      ~status:200 {|{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}|}
  with
  | `Error (_, R.Retry.Rate_limit { delay = Some d; _ }) -> Printf.printf "GraphQL RATE_LIMITED: a rate limit, retry after %gs\n" d
  | `Error _ -> print_endline "GraphQL RATE_LIMITED: not a rate limit?"
  | `Ok _ -> print_endline "ok?"
