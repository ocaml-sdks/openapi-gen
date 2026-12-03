(* The GraphQL checks, once for every runner: a fake server (server.py)
   answering data, errors, a partial result, rate limits in a 200, a 502
   and a 2-page connection. [run client ~id]: one line per case, its
   outcome first ("ok" or "error"). *)
module R = Openapi_runtime
module G = Graphql_select_openapi
module Response = Graphql_select.Response

(* GitHub's rules (the github profile's Api): GraphQL's rate limits. *)
let rules = { R.Retry.github_rules with classify = G.classify R.Retry.github_rules.classify }

type user = { login : string }

let user_jsont =
  Jsont.Object.map (fun login -> { login })
  |> Jsont.Object.mem "login" Jsont.string ~enc:(fun u -> u.login)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let viewer t = Jsont.Object.map Fun.id |> Jsont.Object.mem "viewer" (Jsont.option t) ~enc:Fun.id |> Jsont.Object.finish
let query = "query { viewer { login } }"

let followers_query =
  "query($after: String) { viewer { followers(first: 2, after: $after) { nodes { login } pageInfo { hasNextPage endCursor } } } }"

let followers_jsont =
  viewer (Jsont.Object.map Fun.id |> Jsont.Object.mem "followers" (Graphql_select.Connection.jsont user_jsont) ~enc:Fun.id |> Jsont.Object.finish)

module Make (Runner : R.RUNNER) = struct
  module P = G.Make (Runner)

  let ( let* ) = Runner.Io.bind

  let run client ~id =
    let b = Buffer.create 256 in
    let line name outcome = Printf.bprintf b "%-34s %s\n" name outcome in
    let path case = Printf.sprintf "/graphql/%s/%s" case id in
    let error e =
      match G.errors e with
      | [] -> Format.asprintf "error: %a" R.pp_error e
      | l ->
          Printf.sprintf "error: %s%s" (String.concat "; " (List.map (Format.asprintf "%a" Response.pp_error) l))
            (match e with R.Rate_limited _ -> " (rate limited)" | _ -> "")
    in
    let case name ?(query = query) c =
      let* r = Runner.run client (G.op ~path:(path c) ~query (viewer user_jsont)) in
      line name
        (match r with
        | Ok { data = Some (Some u); errors } -> Printf.sprintf "ok, login %s, %d error(s)" u.login (List.length errors)
        | Ok { data; errors } ->
            Printf.sprintf "ok, %s, %s" (if data = Some None then "viewer null" else "no data")
              (String.concat "; " (List.map (Format.asprintf "%a" Response.pp_error) errors))
        | Error e -> error e);
      Runner.Io.return ()
    in
    let* () = case "data" "data" in
    let* () = case "errors, no data" "errors" in
    let* () = case "partial result" "partial" in
    let* () = case "RATE_LIMITED, reset in 1 s" "limited" in
    let* () = case "RATE_LIMITED, reset in an hour" "limitedfar" in
    let* () = case "query, 502 then data" "timeout" in
    let* () = case "mutation, 502 (not sent again)" ~query:"mutation { viewer { login } }" "timeout_mutation" in
    let* r =
      P.fold_connection client ~path:(path "connection") ~query:followers_query followers_jsont
        ~connection:(function Some c -> c | None -> ([], { Graphql_select.Connection.has_next_page = false; end_cursor = None }))
        (fun acc l -> Runner.Io.return (acc @ List.map (fun u -> u.login) l))
        []
    in
    line "connection, 2 pages"
      (match r with
      | Ok l -> "ok, " ^ String.concat ", " l
      | Error (`Request e) -> error e
      | Error (`Graphql l) -> Printf.sprintf "error: %d GraphQL error(s)" (List.length l));
    Runner.Io.return (Buffer.contents b)
end
