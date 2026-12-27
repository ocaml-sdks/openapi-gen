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
      has "Authorization" || has "BOTS_")
  |> List.iter print_endline
