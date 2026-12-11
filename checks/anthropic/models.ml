(* models: Anthropic's models, live, through the bindings generated from its
   specification (gen/test/anthropic) and Openapi_lwt's runner for its Api,
   two at a time (following the after_id pagination). GET /v1/models is not
   billed. The key is read from $ANTHROPIC_API_KEY (Api). *)

let ( let* ) = Lwt.bind

module Models = Anthropic_test_api.Models
module Anthropic = Openapi_lwt.Make (Anthropic_test_api.Api)

let () =
  let client = Anthropic.Client.from_env () in
  Lwt_main.run
    (Lwt.catch
       (fun () ->
         let* pages =
           Anthropic.fold_pages client
             (fun n (p : Models.Model_info.t Openapi_runtime.page) ->
               List.iter
                 (fun (m : Models.Model_info.t) ->
                   Printf.printf "%-28s %s\n" m.id m.display_name)
                 p.items;
               Lwt.return (n + 1))
             0 (Models.list ~limit:2 ())
         in
         Printf.printf "(%d pages of 2)\n" pages;
         (* An error, as Anthropic reports it. *)
         Lwt.catch
           (fun () ->
             let* _ =
               Anthropic.run client (Models.get ~model_id:"no-such-model" ())
             in
             Lwt.return (print_endline "no-such-model: found?!"))
           (function
             | Openapi_lwt.Error e ->
                 Lwt.return
                   (Format.printf "no-such-model: %a@." Openapi_runner.pp_error
                      e)
             | e -> Lwt.fail e))
       (function
         | Openapi_lwt.Error e ->
             Format.printf "error: %a@." Openapi_runner.pp_error e;
             Lwt.return_unit
         | e -> Lwt.fail e))
