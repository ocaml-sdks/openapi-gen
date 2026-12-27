(* The multipart bodies of uploads: a message with its JSON in
   payload_json and its files in files[0], files[1]..., and a sticker,
   whose file part comes from contentEncoding: binary. *)
module U = Gen_test_uploads.Uploads
module R = Openapi_runner

let show op =
  let r =
    R.to_http ~base_url:"https://uploads.example/api" ~auth:(R.Headers []) op
  in
  Printf.printf "%s %s\n" r.meth r.url;
  Option.iter
    (fun b ->
      List.iter
        (fun l ->
          let l = String.trim l in
          if l <> "" then
            Printf.printf "  | %s\n"
              (if String.starts_with ~prefix:"--" l then "--BOUNDARY" else l))
        (String.split_on_char '\n' b))
    r.body

let () =
  let file = Openapi_runtime.Multipart.file in
  show
    (U.create_message
       ~body:
         (U.Create_message_body.make
            ~payload_json:
              (U.Message.make ~content:"two cats"
                 ~attachments:
                   [
                     U.Message_attachments_item.make ~id:0 ~filename:"a.png" ();
                     U.Message_attachments_item.make ~id:1 ~filename:"b.png" ();
                   ]
                 ())
            ~files:
              [
                file ~filename:"a.png" ~content_type:"image/png" "A";
                file ~filename:"b.png" ~content_type:"image/png" "B";
              ]
            ())
       ());
  show
    (U.create_sticker
       ~body:
         (U.Create_sticker_body.make ~name:"wave"
            ~file:(file ~filename:"wave.png" "W")
            ())
       ());
  (* How the parts are documented. *)
  In_channel.with_open_bin "uploads.mli" In_channel.input_all
  |> String.split_on_char '\n'
  |> List.filter (fun l ->
      let l = String.trim l in
      String.length l > 3
      && (String.starts_with ~prefix:"files :" l
         || String.starts_with ~prefix:"file :" l
         || String.starts_with ~prefix:"payload_json :" l))
  |> List.iter (fun l -> print_endline (String.trim l))
