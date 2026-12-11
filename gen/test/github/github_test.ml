(* A GitHub-like profile's code (gen.ml): responses by status, and the Api. *)
module G = Gen_test_github
module R = Openapi_runner

let () =
  let stats status body =
    match
      R.of_http
        (G.Repos.get_contributors_stats ~owner:"o" ~repo:"r" ())
        ~status body
    with
    | Ok None -> Printf.printf "stats %d: no content\n" status
    | Ok (Some (Success l)) ->
        Printf.printf "stats %d: Ok, %d contributor(s)\n" status (List.length l)
    | Ok (Some (Accepted _)) ->
        Printf.printf "stats %d: Accepted (being computed)\n" status
    | Ok (Some (Other _)) -> Printf.printf "stats %d: Other\n" status
    | Error e -> Format.printf "stats %d: %a@." status R.pp_error e
  in
  stats 200 {|[{"total":3},{"total":5}]|};
  stats 202 "{}";
  stats 204 "";
  let deploy status body =
    let op =
      G.Repos.create_deployment ~owner:"o" ~repo:"r"
        ~body:(G.Repos.Create_deployment_body.make ~ref:"main" ())
        ()
    in
    match R.of_http op ~status body with
    | Ok (Created d) -> Printf.printf "deployment %d: Created %Ld\n" status d.id
    | Ok (Accepted a) ->
        Printf.printf "deployment %d: Accepted, %s\n" status
          (Option.value ~default:"-" a.message)
    | Ok (Other _) -> Printf.printf "deployment %d: Other\n" status
    | Error e -> Format.printf "deployment %d: %a@." status R.pp_error e
  in
  deploy 201 {|{"id":42,"ref":"main"}|};
  deploy 202 {|{"message":"Auto-merged main into topic-branch on deployment."}|};
  (match
     R.of_http
       (G.Repos.get ~owner:"o" ~repo:"r" ())
       ~status:200 {|{"id":1,"ref":"x"}|}
   with
  | Ok d -> Printf.printf "get: %s (the single-2xx case)\n" d.ref
  | Error e -> Format.printf "get: %a@." R.pp_error e);
  let request op =
    let r =
      R.to_http
        ~base_url:
          (Option.value op.Openapi_runtime.base_url
             ~default:"https://api.github.com")
        ~auth:(R.Token "t") op
    in
    Printf.printf "%s %s%s\n" r.meth r.url
      (match op.body with
      | Some (Raw_body { content_type; _ }) -> " (" ^ content_type ^ ")"
      | _ -> "")
  in
  (* Small integers are ints ([per_page], [number]); others int64s. *)
  request
    (G.Repos.list_issues ~owner:"o" ~repo:"r" ~per_page:100 ~page:2
       ~since:5_000_000_000L ());
  (match
     R.of_http
       (G.Repos.list_issues ~owner:"o" ~repo:"r" ())
       ~status:200 {|[{"id":5000000000,"number":7}]|}
   with
  | Ok [ (i : G.Repos.Issue.t) ] ->
      Printf.printf "issue %d, id %Ld\n" i.number i.id
  | Ok _ -> print_endline "issues?!"
  | Error e -> Format.printf "issues: %a@." R.pp_error e);
  (* Slashes kept, another host, a body's own media type. *)
  request (G.Repos.get_ref ~owner:"o" ~repo:"r" ~ref:"heads/main" ());
  request
    (G.Repos.upload_release_asset ~owner:"o" ~repo:"r" ~release_id:1L
       ~name:"a.zip" ~content_type:"application/zip" ~body:"PK" ());
  request
    (G.Repos.upload_release_asset ~owner:"o" ~repo:"r" ~release_id:1L
       ~name:"a.bin" ~body:"" ());
  (* Yes or no. *)
  List.iter
    (fun (status, body) ->
      match
        R.of_http (G.Repos.check_starred ~owner:"o" ~repo:"r" ()) ~status body
      with
      | Ok b -> Printf.printf "starred %d: %b\n" status b
      | Error e -> Format.printf "starred %d: %a@." status R.pp_error e)
    [
      (204, "");
      (404, {|{"message":"Not Found"}|});
      (401, {|{"message":"Requires authentication"}|});
    ]

let () =
  let r =
    R.to_http ~base_url:"https://api.github.com"
      ~auth:(R.with_headers G.Api.headers (R.Token "t"))
      (G.Repos.get ~owner:"o" ~repo:"r" ())
  in
  List.iter
    (fun (k, v) ->
      if k <> "User-Agent" && k <> "Authorization" then
        Printf.printf "%s: %s\n" k v)
    r.headers;
  let r =
    R.to_http ~base_url:"https://api.github.com"
      ~auth:
        (R.with_headers G.Api.headers
           (R.Headers
              [
                ("Authorization", "token t");
                ("Accept", "application/vnd.github.raw+json");
              ]))
      (G.Repos.get ~owner:"o" ~repo:"r" ())
  in
  List.iter
    (fun (k, v) ->
      if k <> "User-Agent" && k <> "Authorization" then
        Printf.printf "with the credentials' Accept: %s: %s\n" k v)
    r.headers;
  (* GraphQL's rate limits, reported in a 200, by the Api's rules. *)
  match
    G.Api.retry_rules.classify ~now:0. ~status:200
      ~headers:[ ("x-ratelimit-remaining", "0"); ("x-ratelimit-reset", "30") ]
      {|{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}|}
  with
  | R.Retry.Rate_limit { delay = Some d; _ } ->
      Printf.printf "GraphQL RATE_LIMITED: a rate limit, retry after %gs\n" d
  | _ -> print_endline "GraphQL RATE_LIMITED: not a rate limit?"

(* The other media types of a response: an operation each, which asks
   for its media type. *)
let () =
  let show op =
    let r =
      R.to_http ~base_url:"https://api.github.com"
        ~auth:(R.with_headers G.Api.headers (R.Token "t"))
        op
    in
    let accept =
      List.filter (fun (k, _) -> String.lowercase_ascii k = "accept") r.headers
    in
    Printf.printf "%s %s, %s\n" r.meth r.url
      (String.concat ", " (List.map (fun (k, v) -> k ^ ": " ^ v) accept))
  in
  show (G.Repos.get_commit ~owner:"o" ~repo:"r" ~ref:"main" ());
  show (G.Repos.get_commit_diff ~owner:"o" ~repo:"r" ~ref:"main" ());
  show (G.Repos.get_commit_sha ~owner:"o" ~repo:"r" ~ref:"main" ());
  show (G.Repos.get_content_object ~owner:"o" ~repo:"r" ~path:"src" ());
  show (G.Repos.list_starred_star ());
  (match
     R.of_http
       (G.Repos.get_commit_patch ~owner:"o" ~repo:"r" ~ref:"main" ())
       ~status:200 "From 1a2b3c\n"
   with
  | Ok s -> Printf.printf "patch: %S\n" s
  | Error e -> Format.printf "patch: %a@." R.pp_error e);
  (* A call's own Accept wins. *)
  let r =
    R.to_http ~base_url:"https://api.github.com"
      ~auth:(R.with_headers G.Api.headers (R.Token "t"))
      (Openapi_runtime.add_headers
         [ ("accept", "application/vnd.github.patch") ]
         (G.Repos.get_commit_diff ~owner:"o" ~repo:"r" ~ref:"main" ()))
  in
  List.iter
    (fun (k, v) ->
      if String.lowercase_ascii k = "accept" then
        Printf.printf "with a call's Accept: %s: %s\n" k v)
    r.headers
