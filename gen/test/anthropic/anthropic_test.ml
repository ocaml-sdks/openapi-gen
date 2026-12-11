(* The bindings generated from Anthropic's specification (plain mode, OpenAPI
   3.1), without calling the API: a Messages request built with make, a
   typical response decoded, and the two kinds of paginated lists. *)
module M = Anthropic_test_api.Messages

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let () =
  let op =
    M.create
      ~body:
        (M.Create_message_params.make ~model:"claude-opus-5-5" ~max_tokens:1024
           ~thinking:
             (M.Thinking_config_param.make
                ~type_:(Adaptive (M.Thinking_config_adaptive.make ()))
                ())
           ~messages:
             [
               M.Input_message_union.make
                 ~role:
                   (User
                      (M.User_input_message.make
                         ~content:(String "Hello, Claude") ()))
                 ();
             ]
           ())
      ()
  in
  let r =
    R.to_http ~base_url:"https://api.anthropic.com" ~auth:(R.Token "k") op
  in
  Printf.printf "%s %s\n" r.meth r.url;
  List.iter
    (fun (k, v) ->
      if k <> "Authorization" && k <> "User-Agent" then
        Printf.printf "%s: %s\n" k v)
    r.headers;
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
        ^
        match m.stop_reason with
        | Some r -> M.Stop_reason.to_string r
        | None -> "null")

(* Pages: the request for the next one, from the cursor of this one. *)
let pages name (op : 'a R.page R.op) item_name responses =
  List.fold_left
    (fun op body ->
      match op with
      | None -> None
      | Some op -> (
          let r =
            R.to_http ~base_url:"https://api.anthropic.com" ~auth:(R.Token "k")
              op
          in
          Printf.printf "%s: %s %s\n" name r.meth r.url;
          match R.of_http op ~status:200 body with
          | Error e ->
              Format.printf "  error: %a@." R.pp_error e;
              None
          | Ok (page : _ R.page) ->
              Printf.printf "  %s\n"
                (String.concat ", " (List.map item_name page.items));
              R.next_page op page))
    (Some op) responses
  |> function
  | None -> Printf.printf "%s: no more pages\n" name
  | Some _ -> Printf.printf "%s: more pages\n" name

module Mo = Anthropic_test_api.Models
module F = Anthropic_test_api.Files

let () =
  pages "models" (Mo.list ~limit:2 ())
    (fun (m : Mo.Model_info.t) -> m.id)
    [
      {|{"data":[{"type":"model","id":"claude-opus-5-5","display_name":"Claude Opus 5.5","lifecycle":"active","created_at":"2026-11-01T00:00:00Z"},
                 {"type":"model","id":"claude-sonnet-5-5","display_name":"Claude Sonnet 5.5","lifecycle":"active","created_at":"2026-11-01T00:00:00Z"}],
         "has_more":true,"first_id":"claude-opus-5-5","last_id":"claude-sonnet-5-5"}|};
      {|{"data":[{"type":"model","id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5","lifecycle":"active","created_at":"2026-11-01T00:00:00Z"}],
         "has_more":false,"first_id":"claude-haiku-5-5","last_id":"claude-haiku-5-5"}|};
    ];
  pages "files" (F.list ())
    (fun (f : F.File_metadata_schema.t) -> f.filename)
    [
      {|{"data":[{"type":"file","id":"file_1","filename":"a.pdf","mime_type":"application/pdf","size_bytes":10,"created_at":"2026-11-01T00:00:00Z"}],"next_page":"page_2"}|};
      {|{"data":[{"type":"file","id":"file_2","filename":"b.txt","mime_type":"text/plain","size_bytes":3,"created_at":"2026-11-01T00:00:00Z"}],"next_page":null}|};
    ]

(* A streamed message (stream: true): server-sent events, in chunks that
   split lines and events anywhere, decoded with the generated union. *)
let () =
  print_endline "stream:";
  let stream =
    String.concat "\n"
      [
        "event: message_start";
        {|data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"claude-opus-5-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":25,"output_tokens":1}}}|};
        "";
        "event: content_block_start";
        {|data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"","citations":null}}|};
        "";
        "event: ping";
        {|data: {"type": "ping"}|};
        "";
        "event: content_block_delta";
        {|data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}|};
        "";
        "event: content_block_delta";
        {|data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":", world"}}|};
        "";
        "event: content_block_stop";
        {|data: {"type":"content_block_stop","index":0}|};
        "";
        "event: message_delta";
        {|data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":15}}|};
        "";
        "event: message_stop";
        {|data: {"type":"message_stop"}|};
        "";
        "";
      ]
  in
  let p = Openapi_runtime.Sse.parser () in
  let chunks =
    List.init
      ((String.length stream + 36) / 37)
      (fun i ->
        String.sub stream (i * 37) (min 37 (String.length stream - (i * 37))))
  in
  (* Fed in order, then finished (not [feed ... @ finish p], whose
     arguments OCaml evaluates right to left). *)
  let fed = List.concat_map (Openapi_runtime.Sse.feed p) chunks in
  let events = fed @ Openapi_runtime.Sse.finish p in
  List.iter
    (fun (e : Openapi_runtime.Sse.event) ->
      let name = Option.value ~default:"-" e.event in
      match Openapi_runtime.Sse.decode M.Message_stream_event.jsont e with
      | Error err -> Printf.printf "  %s: decode error: %s\n" name err
      | Ok ev ->
          Printf.printf "  %s: %s\n" name
            (match ev.type_ with
            | Message_start s -> "message " ^ s.message.id
            | Content_block_delta { delta = { type_ = Text_delta t }; _ } ->
                Printf.sprintf "text %S" t.text
            | Message_delta d ->
                "stop_reason "
                ^ Option.fold ~none:"null" ~some:M.Stop_reason.to_string
                    d.delta.stop_reason
            | Message_stop -> "stop"
            | Other _ -> "other"
            | _ -> "another kind"))
    events

(* Api: the base URL from the specification, the credentials and version
   header from the profile. *)
let () =
  let module A = Anthropic_test_api.Api in
  Printf.printf "Api: %s; headers: %s\n"
    (Option.value A.base_url ~default:"-")
    (String.concat ", " (List.map (fun (k, v) -> k ^ ": " ^ v) A.headers));
  let c =
    A.config_from_env
      ~getenv:(function "ANTHROPIC_API_KEY" -> Some "k" | _ -> None)
      ()
  in
  (* The profile's timeout, for a client that sets none. *)
  Printf.printf "timeout: %g s, from the environment %g s\n" A.timeout c.timeout;
  match R.with_headers A.headers c.auth with
  | R.Headers h ->
      Printf.printf "credentials: %s\n"
        (String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) h))
  | R.Token _ -> print_endline "credentials: a token?!"
