(* stream: a streamed message (stream: true), live: the runner's streamed
   download, Openapi_runtime.Sse, and the generated stream events
   (Messages.Message_stream_event). Billed, but tiny: Claude Haiku 5.5, at
   most 64 output tokens. The key is read from $ANTHROPIC_API_KEY. *)

let ( let* ) = Lwt.bind

module M = Anthropic_test_api.Messages

let () =
  let key =
    match Sys.getenv_opt "ANTHROPIC_API_KEY" with
    | Some k when k <> "" -> k
    | _ ->
        prerr_endline "set ANTHROPIC_API_KEY";
        exit 2
  in
  let auth = Cloudflare_runtime.Headers [ ("x-api-key", key); ("anthropic-version", "2023-06-01") ] in
  let op =
    M.create
      ~body:
        (M.Create_message_params.make ~model:"claude-haiku-5-5" ~max_tokens:64 ~stream:true
           ~messages:
             [
               M.Input_message_union.make
                 ~role:(User (M.User_input_message.make ~content:(String "Say hello in five words.") ()))
                 ();
             ]
           ())
      ()
  in
  let p = Openapi_runtime.Sse.parser () in
  let text = Buffer.create 64 in
  let on_event (e : Openapi_runtime.Sse.event) =
    let name = Option.value ~default:"-" e.event in
    match Openapi_runtime.Sse.decode M.Message_stream_event.jsont e with
    | Error err -> Printf.printf "%-20s decode error: %s\n" name err
    | Ok ev -> (
        match ev.type_ with
        | Message_start s -> Printf.printf "%-20s %s (%s)\n" name s.message.id s.message.model
        | Content_block_delta { delta = { type_ = Text_delta t }; _ } ->
            Buffer.add_string text t.text;
            Printf.printf "%-20s %S\n" name t.text
        | Message_delta d ->
            Printf.printf "%-20s stop_reason %s, %d output tokens\n" name
              (Option.fold ~none:"null" ~some:M.Stop_reason.to_string d.delta.stop_reason)
              d.usage.output_tokens
        | Other _ -> Printf.printf "%-20s (not in the union)\n" name
        | _ -> Printf.printf "%-20s\n" name)
  in
  Lwt_main.run
    (Lwt.catch
       (fun () ->
         let* d = Cloudflare_lwt.download ~base_url:"https://api.anthropic.com" ~auth op in
         Printf.printf "HTTP %d, %s\n" d.status
           (Option.value ~default:"?"
              (List.find_map (fun (k, v) -> if String.lowercase_ascii k = "content-type" then Some v else None) d.headers));
         let* () = Lwt_stream.iter (fun chunk -> List.iter on_event (Openapi_runtime.Sse.feed p chunk)) d.body in
         List.iter on_event (Openapi_runtime.Sse.finish p);
         Printf.printf "text: %S\n" (Buffer.contents text);
         Lwt.return_unit)
       (function
         | Cloudflare_lwt.Error e ->
             Format.printf "error: %a@." Cloudflare_runtime.pp_error e;
             Lwt.return_unit
         | e -> Lwt.fail e))
