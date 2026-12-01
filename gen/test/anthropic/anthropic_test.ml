(* The bindings generated from Anthropic's specification (plain mode, OpenAPI
   3.1), without calling the API: a Messages
   request built with make, and a typical response decoded. *)
module M = Anthropic_test_api.Messages
module R = Cloudflare_runtime

let () =
  let op =
    M.messages_post ~anthropic_version:"2023-06-01"
      ~body:
        (M.Create_message_params.make ~model:"claude-opus-5-5" ~max_tokens:1024
           ~thinking:(M.Thinking_config_param.make ~type_:(Adaptive (M.Thinking_config_adaptive.make ())) ())
           ~messages:
             [ M.Input_message_union.make ~role:(User (M.User_input_message.make ~content:(String "Hello, Claude") ())) () ]
           ())
      ()
  in
  let r = R.to_http ~base_url:"https://api.anthropic.com" ~auth:(R.Token "k") op in
  Printf.printf "%s %s\n" r.meth r.url;
  List.iter (fun (k, v) -> if k <> "Authorization" && k <> "User-Agent" then Printf.printf "%s: %s\n" k v) r.headers;
  print_endline (Option.value ~default:"" r.body);
  let response =
    {|{"id":"msg_01","type":"message","role":"assistant","model":"claude-opus-5-5",
       "content":[{"type":"thinking","thinking":"","signature":"sig"},
                  {"type":"text","text":"Hi!","citations":null},
                  {"type":"tool_use","id":"toolu_1","name":"get_weather","input":{"city":"Paris"},"caller":{"type":"direct"}},
                  {"type":"new_block_kind","x":1}],
       "stop_reason":"tool_use","stop_sequence":null,
       "usage":{"input_tokens":10,"output_tokens":5,"cache_creation_input_tokens":null,"cache_read_input_tokens":0}}|}
  in
  match R.decode_json M.Message.jsont response with
  | Error e -> print_endline ("decode error: " ^ e)
  | Ok m ->
      List.iter
        (fun (b : M.Content_block.t) ->
          print_endline
            (match b.type_ with
            | Text t -> "text: " ^ t.text
            | Thinking _ -> "thinking"
            | Tool_use u -> "tool_use: " ^ u.name
            | Other _ -> "other (an unknown kind of block)"
            | _ -> "another known kind"))
        m.content;
      print_endline
        ("stop_reason: "
        ^ match m.stop_reason with Some r -> M.Stop_reason.to_string r | None -> "null")
