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

(* Polling: done at the third request; a deadline; cancelled while it
   sleeps; an answer in hand, done or not; a request that outlives the
   deadline. *)
let job path =
  R.make ~meth:`GET ~path
    ~response:
      (R.Json
         Jsont.Object.(
           map (fun n d -> (n, d)) |> mem "requests" Jsont.int ~enc:fst |> mem "done" Jsont.bool ~enc:snd |> finish))
    ()

let quick = { R.Poll.initial = 0.01; multiplier = 1.; max_delay = 0.01 }
let ready (n, d) = if d then Some n else None

(* Streams: events up to [DONE], a whole answer with ~whole, JSON Lines,
   data that does not decode, a 404, an on_item that fails, a bound
   client. *)
let n_codec = Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
let stream_op path = R.make ~meth:`GET ~path ~response:(R.Json n_codec) ()
let summed d () = R.Stream.fold ( + ) 0 (d ())

let stream_case name f =
  Lwt.catch
    (fun () ->
      let seen = ref [] in
      let* r = f (fun n -> seen := n :: !seen; Lwt.return ()) in
      let items = if !seen = [] then "none" else String.concat " " (List.rev_map string_of_int !seen) in
      Printf.printf "%-50s items %s, %s\n%!" name items r;
      Lwt.return ())
    (function
      | R.Error (R.Unexpected { status; _ }) -> Lwt.return (Printf.printf "%-50s Unexpected, status %d\n%!" name status)
      | R.Error (R.Status { status; _ }) -> Lwt.return (Printf.printf "%-50s Status %d\n%!" name status)
      | Failure m -> Lwt.return (Printf.printf "%-50s Failure %s\n%!" name m)
      | e -> Lwt.fail e)

let stream_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let* () =
    stream_case "stream, events up to [DONE]" (fun on_item ->
        Lwt.map sum (Openapi_lwt.stream_with ~on_item c (summed sse) (stream_op "/stream/sse")))
  in
  let* () =
    stream_case "stream, a whole answer (~whole)" (fun on_item ->
        Lwt.map sum (Openapi_lwt.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/whole")))
  in
  let* () =
    stream_case "stream, events, with ~whole" (fun on_item ->
        Lwt.map sum (Openapi_lwt.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/sse")))
  in
  let* () =
    stream_case "stream, JSON Lines" (fun on_item ->
        Lwt.map
          (fun (s, ()) -> Printf.sprintf "sum %d" s)
          (Openapi_lwt.stream_with ~on_item c (summed (fun () -> R.Stream.json_lines n_codec)) (stream_op "/stream/lines")))
  in
  let* () =
    stream_case "stream, data that does not decode" (fun on_item ->
        Lwt.map sum (Openapi_lwt.stream_with ~on_item c (summed sse) (stream_op "/stream/bad")))
  in
  let* () =
    stream_case "stream, a 404" (fun on_item -> Lwt.map sum (Openapi_lwt.stream_with ~on_item c (summed sse) (stream_op "/stream/no")))
  in
  let* () =
    stream_case "stream, on_item fails" (fun _ ->
        Lwt.map sum (Openapi_lwt.stream_with ~on_item:(fun _ -> failwith "on_item") c (summed sse) (stream_op "/stream/sse")))
  in
  (* Cancelling the promise closes the connection, also while on_item
     waits: the server's next write fails. *)
  let cancelled name ~wait =
    let p =
      Openapi_lwt.stream_with c
        ~on_item:(fun _ -> if wait then Lwt_unix.sleep 10. else Lwt.return ())
        (summed sse)
        (stream_op ("/slow/" ^ name))
    in
    let* () = Lwt_unix.sleep 0.35 in
    Lwt.cancel p;
    let* () = Lwt_unix.sleep 0.5 in
    let* (r : R.raw) = Openapi_lwt.exchange c (R.make ~meth:`GET ~path:("/gone/" ^ name) ~response:R.Text ()) in
    let early = match String.split_on_char ' ' r.body with [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10 | _ -> false in
    Printf.printf "%-50s %s, %s\n%!" ("stream_with, cancelled" ^ if wait then ", on_item waiting" else "")
      (match Lwt.state p with Lwt.Fail Lwt.Canceled -> "Canceled" | _ -> "not Canceled?!")
      (if early then "the connection closed" else r.body);
    Lwt.return ()
  in
  let* () = cancelled "lwt-1" ~wait:false in
  let* () = cancelled "lwt-2" ~wait:true in
  let ask path =
    let* (r : R.raw) = Openapi_lwt.exchange c (R.make ~meth:`GET ~path ~response:R.Text ()) in
    Lwt.return r.body
  in
  (* A deadline of 0.35 s: the call fails with Deadline, no item comes
     after it, and the server sees the connection closed. *)
  let deadline label name on_item =
    let over = ref false and late = ref 0 in
    let* r =
      Lwt.catch
        (fun () ->
          let* _ =
            Openapi_lwt.stream_with ~deadline:0.35 c
              ~on_item:(fun i -> if !over then incr late; on_item i)
              (summed sse)
              (stream_op ("/slow/" ^ name))
          in
          Lwt.return "succeeded?!")
        (function R.Error (R.Deadline _) -> Lwt.return "Deadline" | e -> Lwt.return (Printexc.to_string e))
    in
    over := true;
    let* () = Lwt_unix.sleep 0.5 in
    let* gone = ask ("/gone/" ^ name) in
    let early = match String.split_on_char ' ' gone with [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10 | _ -> false in
    Printf.printf "%-50s %s, %s, %s\n%!" ("stream_with ~deadline, " ^ label) r
      (if !late = 0 then "no item after it" else "items after it?!")
      (if early then "the connection closed" else gone);
    Lwt.return ()
  in
  let* () = deadline "during the body" "lwt-d1" (fun _ -> Lwt.return ()) in
  let* () = deadline "on_item waiting" "lwt-d2" (fun _ -> Lwt_unix.sleep 10.) in
  let* () = deadline "on_item not cancelable" "lwt-d3" (fun _ -> Lwt.protected (Lwt_unix.sleep 0.6)) in
  let* () =
    let* r =
      Lwt.catch
        (fun () -> Lwt.map (fun _ -> "succeeded?!") (Openapi_lwt.stream_with ~deadline:0.35 c (summed sse) (stream_op "/late/lwt-d4")))
        (function R.Error (R.Deadline _) -> Lwt.return "Deadline" | e -> Lwt.return (Printexc.to_string e))
    in
    let* hits = ask "/hits/lwt-d4" in
    Lwt.return (Printf.printf "%-50s %s, requests: %s\n%!" "stream_with ~deadline, before the headers" r hits)
  in
  let* () =
    let* r =
      Lwt.catch
        (fun () ->
          let* d = Openapi_lwt.download ~deadline:0.35 c (stream_op "/slow/lwt-d5") in
          Lwt.map (fun () -> "succeeded?!") (Lwt_stream.iter ignore d.body))
        (function R.Error (R.Deadline _) -> Lwt.return "Deadline" | e -> Lwt.return (Printexc.to_string e))
    in
    Lwt.return (Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r)
  in
  (* Without stream_with's own timer: the retry budget cut to the deadline
     and the timeout read as a Deadline. *)
  let* () =
    let* r =
      Lwt.catch
        (fun () -> Lwt.map (fun _ -> "succeeded?!") (Openapi_lwt.download ~deadline:0.35 c (stream_op "/late/lwt-d6")))
        (function R.Error (R.Deadline _) -> Lwt.return "Deadline" | e -> Lwt.return (Printexc.to_string e))
    in
    let* hits = ask "/hits/lwt-d6" in
    Lwt.return (Printf.printf "%-50s %s, requests: %s\n%!" "download ~deadline, before the headers" r hits)
  in
  let* () =
    stream_case "stream_with ~deadline, ended in time" (fun on_item ->
        Lwt.map sum (Openapi_lwt.stream_with ~deadline:5. ~on_item c (summed sse) (stream_op "/stream/sse")))
  in
  stream_case "stream of a bound client" (fun on_item ->
      Lwt.map sum ((Openapi_lwt.bound c).stream_with ~on_item (summed sse) (stream_op "/stream/sse")))

let poll_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let* n = Openapi_lwt.poll ~backoff:quick c ready (job "/jobs/lwt/done-3") in
  Printf.printf "%-50s done at request %d\n%!" "poll, done at the third request" n;
  let* () =
    Lwt.catch
      (fun () ->
        let* n = Openapi_lwt.poll ~deadline:0.2 ~backoff:{ quick with initial = 10.; max_delay = 10. } c ready (job "/jobs/lwt/never") in
        Printf.printf "%-50s done?! %d\n%!" "poll, a deadline" n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout { path; waited }) ->
            Printf.printf "%-50s Poll_timeout %s, after the deadline: %b\n%!" "poll, a deadline (0.2 s, delays of 10 s)" path
              (waited >= 0.2 && waited < 5.);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let* n = (Openapi_lwt.bound c).poll ~backoff:quick ready (job "/jobs/lwt/bound/done-2") in
  Printf.printf "%-50s done at request %d\n%!" "poll of a bound client, done-2" n;
  let* n = Openapi_lwt.poll ~first:(0, true) c ready (job "/jobs/lwt/unused") in
  Printf.printf "%-50s %d requests\n%!" "poll, an answer in hand, done" n;
  let* n = Openapi_lwt.poll ~backoff:quick ~first:(0, false) c ready (job "/jobs/lwt/first/done-2") in
  Printf.printf "%-50s done at request %d\n%!" "poll, an answer in hand, then done-2" n;
  let* () =
    Lwt.catch
      (fun () ->
        let* n =
          Openapi_lwt.poll ~retry:Openapi_lwt.no_retry ~deadline:0.3 ~min_timeout:0.1 c ready (job "/jobs/lwt/slow")
        in
        Printf.printf "%-50s done?! %d\n%!" "poll, a request past the deadline" n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout { path; _ }) ->
            Printf.printf "%-50s Poll_timeout %s\n%!" "poll, a request past the deadline (2 s, 0.3 s)" path;
            Lwt.return ()
        | R.Error e ->
            Printf.printf "%-50s %s\n%!" "poll, a request past the deadline" (Format.asprintf "%a" R.pp_error e);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let* () =
    let started = Unix.gettimeofday () in
    Lwt.catch
      (fun () ->
        let* n = Openapi_lwt.poll ~deadline:0.3 ~min_timeout:0.1 c ready (job "/jobs/lwt/retried/slow") in
        Printf.printf "%-50s done?! %d\n%!" "poll, retries and a deadline" n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout _) ->
            Printf.printf "%-50s Poll_timeout, no retry after it: %b\n%!" "poll, retries and a deadline (2 s, 0.3 s)"
              (Unix.gettimeofday () -. started < 1.);
            Lwt.return ()
        | R.Error e ->
            Printf.printf "%-50s %s\n%!" "poll, retries and a deadline" (Format.asprintf "%a" R.pp_error e);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let started = Unix.gettimeofday () in
  let p = Openapi_lwt.poll ~backoff:{ quick with initial = 10.; max_delay = 10. } c ready (job "/jobs/lwt/cancelled") in
  let* () = Lwt_unix.sleep 0.2 in
  Lwt.cancel p;
  Lwt.catch
    (fun () -> Lwt.map (fun _ -> print_endline "poll, cancelled: done?!") p)
    (function
      | Lwt.Canceled ->
          Printf.printf "%-50s Canceled, at once: %b\n%!" "poll, cancelled while it sleeps" (Unix.gettimeofday () -. started < 5.);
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
     let* () = pages_cases () in
     let* () = poll_cases () in
     stream_cases ())
