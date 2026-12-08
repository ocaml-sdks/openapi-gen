(* A front end with a GitHub-like profile, as GitHub's SDK has
   (ocaml-sdks/github): int64 integers but small ones, GitHub's headers,
   retry rules and pacing. gen SPEC writes repos.ml(i) and api.ml(i). *)

open Openapi_gen

let profile =
  {
    Profile.default with
    api = "GitHub's REST API";
    spec = "GitHub's OpenAPI description";
    integer = `Int64;
    small_integer = (fun n -> List.mem n [ "per_page"; "page"; "number" ] || String.ends_with ~suffix:"_number" n);
    retry_rules = Some "{ Retry.github_rules with classify = Retry.graphql_rate_limits Retry.github_rules.classify }";
    pacing = Some "Pacing.make ~max_concurrent:4 ~max_concurrent_mutations:1 ~mutation_interval:1. ()";
    client_headers = [ ("accept", "application/vnd.github+json"); ("x-github-api-version", "2022-11-28") ];
  }

let write f s = Out_channel.with_open_bin f (fun oc -> output_string oc s)

let () =
  let spec = Library.prepare (Yojson.Safe.from_file Sys.argv.(1)) in
  let ir = Normalise.run ~strip_area:false ~profile ~spec ~group:"repos" ~prefix:"" () in
  let mli, ml = Emit.generate ~profile ~title:"repos" ~group:"repos" ir in
  write "repos.mli" mli;
  write "repos.ml" ml;
  let mli, ml = Api_emit.generate ~profile ~spec ~library:"github_api" in
  write "api.mli" mli;
  write "api.ml" ml
