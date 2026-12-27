(* The credentials that the generated Api reads from the environment. *)

let show env =
  let getenv v = List.assoc_opt v env in
  let config = Scheme_api.Api.config_from_env ~getenv () in
  let headers =
    match config.auth with
    | Openapi_runner.Token t -> [ ("Authorization", "Bearer " ^ t) ]
    | Headers h -> h
  in
  Printf.printf "%s: %s\n"
    (String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) env))
    (String.concat ", " (List.map (fun (k, v) -> k ^ ": " ^ v) headers))

let () =
  (* The User-Agent of a request, without openapi-gen's version. *)
  let r =
    Openapi_runner.to_http ~base_url:"https://bots.example/api"
      ~agent:Scheme_api.Api.user_agent ~auth:(Headers [])
      {
        Openapi_runtime.meth = `GET;
        base_url = None;
        path = "/";
        query = [];
        headers = [];
        body = None;
        response = Empty;
        paging = Openapi_runtime.default_paging;
        idempotent = None;
        mutation = None;
        secret = false;
      }
  in
  let ua = List.assoc "User-Agent" r.headers in
  print_endline
    ("User-Agent: " ^ String.sub ua 0 (String.index ua ')' + 1) ^ " ...");
  show [ ("BOTS_TOKEN", "abc") ];
  show [ ("BOTS_TOKEN", "Bot abc") ];
  show [ ("BOTS_BEARER", "xyz") ];
  (* The first variable set, in the profile's order. *)
  show [ ("BOTS_BEARER", "xyz"); ("BOTS_TOKEN", "abc") ];
  (* The documentation of the Api module. *)
  In_channel.with_open_bin "api.mli" In_channel.input_all
  |> String.split_on_char '\n'
  |> List.filter (fun l ->
      let has s =
        let n = String.length s and m = String.length l in
        let rec go i = i + n <= m && (String.sub l i n = s || go (i + 1)) in
        go 0
      in
      has "Authorization" || has "BOTS_" || has "User-Agent")
  |> List.iter print_endline
