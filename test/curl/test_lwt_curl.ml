(* openapi-lwt-curl: which requests reuse a connection (see dune). *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let ( let* ) = Lwt.bind
let base_url = Reuse_server.start ()
let auth = R.Token "unused"

module Api (Rules : sig
  val rules : R.Retry.rules
end) =
struct
  include R.Default_api

  let retry_rules = Rules.rules
end

module Stripe = Openapi_lwt.Make (Api (struct
  let rules = { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
end))

module Cloudflare = Openapi_lwt.Make (Api (struct
  let rules = { R.Retry.default_rules with retry_all_methods = true }
end))

let op ?idempotent meth = R.make ~meth ~path:"/" ?idempotent ~response:R.Text ()

let case name f =
  let* (r : R.raw) = f () in
  Printf.printf "%-50s %s\n%!" name (Reuse_server.verdict r.body);
  Lwt.return ()

(* Pages: [all] and [items] stop at the last page, and fail with Page_cycle
   when the server comes back to a cursor already sent. *)
let pages path =
  R.make ~meth:`GET ~path
    ~paging:{ R.default_paging with cursor_param = Some "cursor"; page_param = None; offset_param = None }
    ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"next" Jsont.string))
    ()

let pages_case name f =
  Lwt.catch
    (fun () ->
      let* l = f () in
      Printf.printf "%-50s %s\n%!" name (String.concat ", " l);
      Lwt.return ())
    (function
      | R.Error e ->
          Format.printf "%-50s %a@." name R.pp_error e;
          Lwt.return ()
      | e -> Lwt.fail e)

let pages_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let items op = Lwt_seq.to_list (Openapi_lwt.items c op) in
  let* () = pages_case "all, A, B, end" (fun () -> Openapi_lwt.all c (pages "/pages/end")) in
  let* () = pages_case "all, A, B, A" (fun () -> Openapi_lwt.all c (pages "/pages/cycle")) in
  let* () = pages_case "items, A, B, end" (fun () -> items (pages "/pages/end")) in
  pages_case "items, A, B, A" (fun () -> items (pages "/pages/cycle"))

let () =
  Lwt_main.run
    (let* () = case "GET" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `GET)) in
     let* () = case "GET" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `GET)) in
     let* () =
       case "GET, ~idempotent:false" (fun () -> Openapi_lwt.exchange ~idempotent:false (Openapi_lwt.Client.make ~base_url auth) (op `GET))
     in
     let* () = case "POST" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `POST)) in
     let* () = case "PATCH" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `PATCH)) in
     let* () = case "PUT" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `PUT)) in
     let* () = case "DELETE" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `DELETE)) in
     let* () =
       case "POST, ~idempotent:true" (fun () -> Openapi_lwt.exchange ~idempotent:true (Openapi_lwt.Client.make ~base_url auth) (op `POST))
     in
     let* () =
       case "POST, an idempotent operation" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op ~idempotent:true `POST))
     in
     let* () =
       case "POST, ~idempotent:false (on an idempotent op)" (fun () ->
           Openapi_lwt.exchange ~idempotent:false (Openapi_lwt.Client.make ~base_url auth) (op ~idempotent:true `POST))
     in
     let* () = case "POST, an idempotency key (Stripe's rules)" (fun () -> Stripe.exchange (Stripe.Client.make ~base_url auth) (op `POST)) in
     let* () =
       case "POST, every method retried (Cloudflare's rules)" (fun () -> Cloudflare.exchange (Cloudflare.Client.make ~base_url auth) (op `POST))
     in
     let* () =
       case "PUT, streamed body" (fun () ->
           Lwt.map
             (fun body -> { R.status = 200; headers = []; body })
             (Openapi_lwt.upload ~length:3 (Openapi_lwt.Client.make ~base_url auth) (Lwt_stream.of_list [ "abc" ]) (op `PUT)))
     in
     let* () = case "GET" (fun () -> Openapi_lwt.exchange (Openapi_lwt.Client.make ~base_url auth) (op `GET)) in
     (* A credentials provider that raises rather than failing its promise:
        the call returns a failed promise, for run, exchange and upload. *)
     let client = Cloudflare.Client.make ~base_url ~credentials:(fun ?rejected:_ () -> failwith "no token") auth in
     let check name f =
       match f () with
       | exception e -> Lwt.return (Printf.printf "%-50s raised at the call: %s\n%!" name (Printexc.to_string e))
       | p ->
           Lwt.catch
             (fun () -> Lwt.map (fun _ -> Printf.printf "%-50s succeeded\n%!" name) p)
             (fun e -> Lwt.return (Printf.printf "%-50s a failed promise: %s\n%!" name (Printexc.to_string e)))
     in
     (* A client's copy with another base URL, or none: the same headers
        and credentials; with none, the operation's own base URL. *)
     let unreachable = Cloudflare.Client.make ~base_url:"http://127.0.0.1:9" ~headers:[ ("X-Client", "1") ] auth in
     let* () =
       case "with_base_url (Some _)" (fun () ->
           Cloudflare.exchange (Cloudflare.Client.with_base_url unreachable (Some base_url)) (op `GET))
     in
     let* () =
       case "with_base_url None, the operation's" (fun () ->
           Cloudflare.exchange
             (Cloudflare.Client.with_base_url unreachable None)
             (R.make ~base_url ~meth:`GET ~path:"/" ~response:R.Text ()))
     in
     Printf.printf "headers of the copy: %s\n%!"
       (String.concat ", "
          (List.map (fun (k, v) -> k ^ ": " ^ v) (Cloudflare.Client.headers (Cloudflare.Client.with_base_url unreachable None))));
     let* () = check "provider raises: run" (fun () -> Lwt.map ignore (Cloudflare.run client (op `GET))) in
     let* () = check "provider raises: exchange" (fun () -> Lwt.map ignore (Cloudflare.exchange client (op `GET))) in
     let* () =
       check "provider raises: upload" (fun () ->
           Lwt.map ignore (Cloudflare.upload ~length:3 client (Lwt_stream.of_list [ "abc" ]) (op `PUT)))
     in
     pages_cases ())
