(* Titled constants become enumerations: decoding, encoding, an unknown
   value, a query parameter, and what the interface says. *)
module C = Gen_test_titled_enums.Channels

let decode json =
  match Jsont_bytesrw.decode_string C.Channel.jsont json with
  | Ok c -> c
  | Error e -> failwith e

let encode c =
  match Jsont_bytesrw.encode_string C.Channel.jsont c with
  | Ok s -> s
  | Error e -> failwith e

let () =
  List.iter
    (fun json ->
      let c = decode json in
      Printf.printf "%s -> %s (%d), %s, position %s\n  -> %s\n" json
        (match c.type_ with
        | Guild_text -> "Guild_text"
        | Dm -> "Dm"
        | Guild_voice -> "Guild_voice"
        | Guild_store -> "Guild_store"
        | Other i -> Printf.sprintf "Other %d" i)
        (C.Channel_types.to_int c.type_)
        (match c.locale with
        | Some l -> C.Locales.to_string l
        | None -> "no locale")
        (match c.position with Some p -> string_of_int p | None -> "none")
        (encode c))
    [
      {|{"id":"1","type":0,"locale":"en-US","position":2}|};
      {|{"id":"2","type":1,"locale":"fr"}|};
      {|{"id":"3","type":15,"locale":"pt-BR"}|};
    ];
  let r =
    Openapi_runner.to_http ~base_url:"https://chat.example/api"
      ~auth:(Openapi_runner.Headers [])
      (C.list ~type_:Guild_voice ())
  in
  print_endline r.url;
  In_channel.with_open_bin "channels.mli" In_channel.input_all
  |> String.split_on_char '\n'
  |> List.filter (fun l ->
      let l = String.trim l in
      String.starts_with ~prefix:"| " l
      || String.starts_with ~prefix:"position :" l
      || String.starts_with ~prefix:"val to_int" l)
  |> List.iter (fun l -> print_endline (String.trim l))
