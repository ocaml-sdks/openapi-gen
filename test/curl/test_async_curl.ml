(* openapi-async: which requests reuse a connection (see dune). *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f
let base_url = Reuse_server.start ()
let auth = R.Token "unused"

module Api (Rules : sig
  val rules : R.Retry.rules
end) =
struct
  include R.Default_api

  let retry_rules = Rules.rules
end

module Stripe = Openapi_async.Make (Api (struct
  let rules = { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
end))

module Cloudflare = Openapi_async.Make (Api (struct
  let rules = { R.Retry.default_rules with retry_all_methods = true }
end))

let op ?idempotent meth = R.make ~meth ~path:"/" ?idempotent ~response:R.Text ()

let case name f =
  let* (r : R.raw) = f () in
  Printf.printf "%-50s %s\n%!" name (Reuse_server.verdict r.body);
  return ()

(* Without a base URL, the deferred fails with [Invalid_argument], as any
   failure does: the call itself does not raise. *)
let no_base_url name f =
  let at_call = ref false in
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        match f () with d -> d | exception e -> at_call := true; raise e)
  in
  Printf.printf "%-50s %s\n%!" (name ^ ", no base URL")
    (match r with
    | Error (Invalid_argument _) -> if !at_call then "Invalid_argument, raised by the call" else "Invalid_argument, in the deferred"
    | Error e -> Printexc.to_string e
    | Ok _ -> "succeeded");
  return ()

(* Pages: [all] and [items] stop at the last page, and fail with Page_cycle
   when the server comes back to a cursor already sent ([items] gives the
   error as the pipe's last element). *)
let pages path =
  R.make ~meth:`GET ~path
    ~paging:{ R.default_paging with cursor_param = Some "cursor"; page_param = None; offset_param = None }
    ~response:(R.Json (R.list_page_jsont ~items:"data" ~next:"next" Jsont.string))
    ()

let show name = function
  | Ok l -> Printf.printf "%-50s %s\n%!" name (String.concat ", " l)
  | Error (R.Error e) -> Format.printf "%-50s %a@." name R.pp_error e
  | Error e -> Printf.printf "%-50s %s\n%!" name (Printexc.to_string e)

(* Polling: done at the third request; a deadline. *)
let job path =
  R.make ~meth:`GET ~path
    ~response:
      (R.Json
         Jsont.Object.(
           map (fun n d -> (n, d)) |> mem "requests" Jsont.int ~enc:fst |> mem "done" Jsont.bool ~enc:snd |> finish))
    ()

let quick = { R.Poll.initial = 0.01; multiplier = 1.; max_delay = 0.01 }
let ready (n, d) = if d then Some n else None

(* Streams, as in test_lwt_curl. *)
let n_codec = Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)
let stream_op path = R.make ~meth:`GET ~path ~response:(R.Json n_codec) ()
let summed d () = R.Stream.fold ( + ) 0 (d ())

let stream_case name f =
  let seen = ref [] in
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        f (fun n ->
            seen := n :: !seen;
            return ()))
  in
  (match r with
  | Ok r ->
      let items = if !seen = [] then "none" else String.concat " " (List.rev_map string_of_int !seen) in
      Printf.printf "%-50s items %s, %s\n%!" name items r
  | Error (R.Error (R.Unexpected { status; _ })) -> Printf.printf "%-50s Unexpected, status %d\n%!" name status
  | Error (R.Error (R.Status { status; _ })) -> Printf.printf "%-50s Status %d\n%!" name status
  | Error (Failure m) -> Printf.printf "%-50s Failure %s\n%!" name m
  | Error e -> raise e);
  return ()

let stream_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let* () =
    stream_case "stream, events up to [DONE]" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed sse) (stream_op "/stream/sse") >>| sum)
  in
  let* () =
    stream_case "stream, a whole answer (~whole)" (fun on_item ->
        Openapi_async.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/whole") >>| sum)
  in
  let* () =
    stream_case "stream, events, with ~whole" (fun on_item ->
        Openapi_async.stream_with ~on_item ~whole:(fun n -> (n, false)) c (summed sse) (stream_op "/stream/sse") >>| sum)
  in
  let* () =
    stream_case "stream, JSON Lines" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed (fun () -> R.Stream.json_lines n_codec)) (stream_op "/stream/lines")
        >>| fun (s, ()) -> Printf.sprintf "sum %d" s)
  in
  let* () =
    stream_case "stream, data that does not decode" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed sse) (stream_op "/stream/bad") >>| sum)
  in
  let* () =
    stream_case "stream, a 404" (fun on_item -> Openapi_async.stream_with ~on_item c (summed sse) (stream_op "/stream/no") >>| sum)
  in
  let* () =
    stream_case "stream, on_item fails" (fun _ ->
        Openapi_async.stream_with ~on_item:(fun _ -> failwith "on_item") c (summed sse) (stream_op "/stream/sse") >>| sum)
  in
  let sleep s = Async_unix.after (Core.Time_float.Span.of_sec s) in
  let ask path =
    let* (r : R.raw) = Openapi_async.exchange c (R.make ~meth:`GET ~path ~response:R.Text ()) in
    return r.body
  in
  let outcome d =
    Monitor.try_with ~extract_exn:true d >>| function
    | Ok _ -> "succeeded?!"
    | Error (R.Error (R.Deadline _)) -> "Deadline"
    | Error e -> Printexc.to_string e
  in
  (* A deadline of 0.35 s: the call fails with Deadline, no item comes
     after it, and the server sees the connection closed. An on_item that
     waits cannot be cancelled: the call fails once it returns. *)
  let deadline label name on_item =
    let over = ref false and late = ref 0 in
    let* r =
      outcome (fun () ->
          Openapi_async.stream_with ~deadline:0.35 c
            ~on_item:(fun i ->
              if !over then incr late;
              on_item i)
            (summed sse)
            (stream_op ("/slow/" ^ name)))
    in
    over := true;
    let* () = sleep 0.5 in
    let* gone = ask ("/gone/" ^ name) in
    let early = match String.split_on_char ' ' gone with [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10 | _ -> false in
    Printf.printf "%-50s %s, %s, %s\n%!" ("stream_with ~deadline, " ^ label) r
      (if !late = 0 then "no item after it" else "items after it?!")
      (if early then "the connection closed" else gone);
    return ()
  in
  let* () = deadline "during the body" "async-d1" (fun _ -> return ()) in
  let* () = deadline "on_item waiting" "async-d2" (fun _ -> sleep 0.6) in
  let* () =
    let* r = outcome (fun () -> Openapi_async.stream_with ~deadline:0.35 c (summed sse) (stream_op "/late/async-d4")) in
    let* hits = ask "/hits/async-d4" in
    return (Printf.printf "%-50s %s, requests: %s\n%!" "stream_with ~deadline, before the headers" r hits)
  in
  let* () =
    let* r =
      outcome (fun () ->
          let* d = Openapi_async.download ~deadline:0.35 c (stream_op "/slow/async-d5") in
          let* () = Pipe.drain d.body in
          d.transfer >>| function Ok () -> () | Error e -> raise (R.Error e))
    in
    return (Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r)
  in
  let* () =
    stream_case "stream_with ~deadline, ended in time" (fun on_item ->
        Openapi_async.stream_with ~deadline:5. ~on_item c (summed sse) (stream_op "/stream/sse") >>| sum)
  in
  stream_case "stream of a bound client" (fun on_item ->
      (Openapi_async.bound c).stream_with ~on_item (summed sse) (stream_op "/stream/sse") >>| sum)

let poll_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let* n = Openapi_async.poll ~backoff:quick c ready (job "/jobs/async/done-3") in
  Printf.printf "%-50s done at request %d\n%!" "poll, done at the third request" n;
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~deadline:0.2 ~backoff:{ quick with initial = 10.; max_delay = 10. } c ready (job "/jobs/async/never"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout { path; waited })) ->
      Printf.printf "%-50s Poll_timeout %s, after the deadline: %b\n%!" "poll, a deadline (0.2 s, delays of 10 s)" path
        (waited >= 0.2 && waited < 5.)
  | Error e -> Printf.printf "poll, a deadline: %s\n%!" (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, a deadline: done?! %d\n%!" n);
  let* n = (Openapi_async.bound c).poll ~backoff:quick ready (job "/jobs/async/bound/done-2") in
  Printf.printf "%-50s done at request %d\n%!" "poll of a bound client, done-2" n;
  let* n = Openapi_async.poll ~first:(0, true) c ready (job "/jobs/async/unused") in
  Printf.printf "%-50s %d requests\n%!" "poll, an answer in hand, done" n;
  let* n = Openapi_async.poll ~backoff:quick ~first:(0, false) c ready (job "/jobs/async/first/done-2") in
  Printf.printf "%-50s done at request %d\n%!" "poll, an answer in hand, then done-2" n;
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~retry:Openapi_async.no_retry ~deadline:0.3 ~min_timeout:0.1 c ready (job "/jobs/async/slow"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout { path; _ })) ->
      Printf.printf "%-50s Poll_timeout %s\n%!" "poll, a request past the deadline (2 s, 0.3 s)" path
  | Error (R.Error e) -> Printf.printf "%-50s %s\n%!" "poll, a request past the deadline" (Format.asprintf "%a" R.pp_error e)
  | Error e -> Printf.printf "poll, a request past the deadline: %s\n%!" (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, a request past the deadline: done?! %d\n%!" n);
  let started = Unix.gettimeofday () in
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~deadline:0.3 ~min_timeout:0.1 c ready (job "/jobs/async/retried/slow"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout _)) ->
      Printf.printf "%-50s Poll_timeout, no retry after it: %b\n%!" "poll, retries and a deadline (2 s, 0.3 s)"
        (Unix.gettimeofday () -. started < 1.)
  | Error (R.Error e) -> Printf.printf "%-50s %s\n%!" "poll, retries and a deadline" (Format.asprintf "%a" R.pp_error e)
  | Error e -> Printf.printf "poll, retries and a deadline: %s\n%!" (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, retries and a deadline: done?! %d\n%!" n);
  return ()

let pages_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let all name path =
    let* r = Monitor.try_with ~extract_exn:true (fun () -> Openapi_async.all c (pages path)) in
    show name r;
    return ()
  in
  let items name path =
    let* l = Pipe.to_list (Openapi_async.items c (pages path)) in
    let rec gather acc = function
      | [] -> Ok (List.rev acc)
      | Ok i :: rest -> gather (i :: acc) rest
      | Error e :: _ -> Error e
    in
    show name (gather [] l);
    return ()
  in
  let* () = all "all, A, B, end" "/pages/end" in
  let* () = all "all, A, B, A" "/pages/cycle" in
  let* () = items "items, A, B, end" "/pages/end" in
  items "items, A, B, A" "/pages/cycle"

let main () =
  let* () = case "GET" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `GET)) in
     let* () = case "GET" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `GET)) in
     let* () =
       case "GET, ~idempotent:false" (fun () -> Openapi_async.exchange ~idempotent:false (Openapi_async.Client.make ~base_url auth) (op `GET))
     in
     let* () = case "POST" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `POST)) in
     let* () = case "PATCH" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `PATCH)) in
     let* () = case "PUT" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `PUT)) in
     let* () = case "DELETE" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `DELETE)) in
     let* () =
       case "POST, ~idempotent:true" (fun () -> Openapi_async.exchange ~idempotent:true (Openapi_async.Client.make ~base_url auth) (op `POST))
     in
     let* () =
       case "POST, an idempotent operation" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op ~idempotent:true `POST))
     in
     let* () =
       case "POST, ~idempotent:false (on an idempotent op)" (fun () ->
           Openapi_async.exchange ~idempotent:false (Openapi_async.Client.make ~base_url auth) (op ~idempotent:true `POST))
     in
     let* () = case "POST, an idempotency key (Stripe's rules)" (fun () -> Stripe.exchange (Stripe.Client.make ~base_url auth) (op `POST)) in
     let* () =
       case "POST, every method retried (Cloudflare's rules)" (fun () -> Cloudflare.exchange (Cloudflare.Client.make ~base_url auth) (op `POST))
     in
     let* () =
       case "PUT, streamed body" (fun () ->
           Deferred.map
             ~f:(fun body -> { R.status = 200; headers = []; body })
             (Openapi_async.upload ~length:3 (Openapi_async.Client.make ~base_url auth) (Pipe.of_list [ "abc" ]) (op `PUT)))
     in
     let* () = no_base_url "run" (fun () -> Openapi_async.run (Openapi_async.Client.make auth) (op `GET)) in
     let* () =
       no_base_url "upload" (fun () -> Openapi_async.upload (Openapi_async.Client.make auth) (Pipe.of_list [ "abc" ]) (op `PUT))
     in
     let* () = case "GET" (fun () -> Openapi_async.exchange (Openapi_async.Client.make ~base_url auth) (op `GET)) in
     let* () = pages_cases () in
     let* () = poll_cases () in
     stream_cases ()

let () = Async_unix.Thread_safe.block_on_async_exn main
