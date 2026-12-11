(* What the generated operations send and how their pages are followed. *)
module R = Openapi_runner
module Files = Gen_test_stripe.Files
module Things = Gen_test_stripe.Things

let () =
  let op =
    Files.create
      ~body:
        (Files.Create_body.make ~expand:[ "links" ]
           ~file:
             (Openapi_runtime.Multipart.file ~filename:"a.txt"
                ~content_type:"text/plain" "hello")
           ~file_link_data:
             (Files.Create_body_file_link_data.make ~create:true
                ~metadata:
                  (Openapi_runtime.String_map.add "k" "v"
                     Openapi_runtime.String_map.empty)
                ())
           ~purpose:"dispute_evidence" ())
      ()
  in
  let base_url =
    Option.get
      (Openapi_runtime.request_base_url
         ~default:(Some "https://api.example.com/") op)
  in
  let r = R.to_http ~base_url ~user_agent:"test" ~auth:(R.Headers []) op in
  Printf.printf "%s %s\n" r.meth r.url;
  (* Each part's name, and its value when it is text. *)
  let body = Option.get r.body in
  let lines = List.map String.trim (String.split_on_char '\n' body) in
  let rec parts = function
    | l :: rest when String.starts_with ~prefix:"Content-Disposition" l ->
        let rec value = function
          | "" :: v :: _ -> v
          | _ :: r -> value r
          | [] -> "?"
        in
        Printf.printf "  %s -> %s\n" l (value rest);
        parts rest
    | _ :: rest -> parts rest
    | [] -> ()
  in
  parts lines

let () =
  let op = Things.list ~limit:2 () in
  let page body =
    match R.of_http op ~status:200 ~headers:[] body with
    | Ok p -> p
    | Error e -> failwith (Format.asprintf "%a" R.pp_error e)
  in
  let show body =
    let p = page body in
    Printf.printf "%d items, next: %s\n"
      (List.length p.Openapi_runtime.items)
      (match Openapi_runtime.next_page op p with
      | None -> "none"
      | Some next ->
          let r =
            R.to_http ~base_url:"https://api.example.com/" ~user_agent:"test"
              ~auth:(R.Headers []) next
          in
          r.url)
  in
  show
    {|{"data":[{"id":"a"},{"id":"b"}],"next_page_url":"/v2/things?limit=2&page=p_1","previous_page_url":null}|};
  show
    {|{"data":[{"id":"c"}],"next_page_url":null,"previous_page_url":"/v2/things?page=p_0"}|}
