(* models: Anthropic's models, live, through the bindings generated from its
   specification (gen/test/anthropic) and Cloudflare_lwt's runner, two at a
   time (following the after_id pagination). GET /v1/models is not billed.
   The key is read from $ANTHROPIC_API_KEY. *)

let ( let* ) = Lwt.bind

module Models = Anthropic_test_api.Models

let () =
  let key =
    match Sys.getenv_opt "ANTHROPIC_API_KEY" with
    | Some k when k <> "" -> k
    | _ ->
        prerr_endline "set ANTHROPIC_API_KEY";
        exit 2
  in
  (* Anthropic's credentials and version, as headers. *)
  let auth = Cloudflare_runtime.Headers [ ("x-api-key", key); ("anthropic-version", "2023-06-01") ] in
  let base_url = "https://api.anthropic.com" in
  Lwt_main.run
    (Lwt.catch
       (fun () ->
         let* pages =
           Cloudflare_lwt.fold_pages ~base_url ~auth
             (fun n (p : Models.Model_info.t Cloudflare_runtime.page) ->
               List.iter (fun (m : Models.Model_info.t) -> Printf.printf "%-28s %s\n" m.id m.display_name) p.items;
               Lwt.return (n + 1))
             0 (Models.list ~limit:2 ())
         in
         Printf.printf "(%d pages of 2)\n" pages;
         (* An error, as Anthropic reports it. *)
         Lwt.catch
           (fun () ->
             let* _ = Cloudflare_lwt.run ~base_url ~auth (Models.get ~model_id:"no-such-model" ()) in
             Lwt.return (print_endline "no-such-model: found?!"))
           (function
             | Cloudflare_lwt.Error e -> Lwt.return (Format.printf "no-such-model: %a@." Cloudflare_runtime.pp_error e)
             | e -> Lwt.fail e))
       (function
         | Cloudflare_lwt.Error e ->
             Format.printf "error: %a@." Cloudflare_runtime.pp_error e;
             Lwt.return_unit
         | e -> Lwt.fail e))
