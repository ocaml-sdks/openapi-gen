(* openapi-async: which requests reuse a connection (see dune). *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f
let base_url = Reuse_server.start ~expected:Sys.argv.(1) ()
let auth = R.Token "unused"

module Api (Rules : sig
  val rules : R.Retry.rules
end) =
struct
  include R.Default_api

  let retry_rules = Rules.rules
end

module Stripe = Openapi_async.Make (Api (struct
  let rules =
    { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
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
        match f () with
        | d -> d
        | exception e ->
            at_call := true;
            raise e)
  in
  Printf.printf "%-50s %s\n%!" (name ^ ", no base URL")
    (match r with
    | Error (Invalid_argument _) ->
        if !at_call then "Invalid_argument, raised by the call"
        else "Invalid_argument, in the deferred"
    | Error e -> Printexc.to_string e
    | Ok _ -> "succeeded");
  return ()

(* Pages: [all] and [items] stop at the last page, and fail with Page_cycle
   when the server comes back to a cursor already sent ([items] gives the
   error as the pipe's last element). *)
let pages path =
  R.make ~meth:`GET ~path
    ~paging:
      {
        R.default_paging with
        cursor_param = Some "cursor";
        page_param = None;
        offset_param = None;
      }
    ~response:
      (R.Json (R.list_page_jsont ~items:"data" ~next:"next" Jsont.string))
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
           map (fun n d -> (n, d))
           |> mem "requests" Jsont.int ~enc:fst
           |> mem "done" Jsont.bool ~enc:snd
           |> finish))
    ()

let quick = { R.Poll.initial = 0.01; multiplier = 1.; max_delay = 0.01 }
let ready (n, d) = if d then Some n else None

(* Streams, as in test_lwt_curl. *)
let n_codec =
  Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)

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
      let items =
        if !seen = [] then "none"
        else String.concat " " (List.rev_map string_of_int !seen)
      in
      Printf.printf "%-50s items %s, %s\n%!" name items r
  | Error (R.Error (R.Unexpected { status; _ })) ->
      Printf.printf "%-50s Unexpected, status %d\n%!" name status
  | Error (R.Error (R.Status { status; _ })) ->
      Printf.printf "%-50s Status %d\n%!" name status
  | Error (Failure m) -> Printf.printf "%-50s Failure %s\n%!" name m
  | Error e -> raise e);
  return ()

let stream_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let* () =
    stream_case "stream, events up to [DONE]" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed sse)
          (stream_op "/stream/sse")
        >>| sum)
  in
  let* () =
    stream_case "stream, a whole answer (~whole)" (fun on_item ->
        Openapi_async.stream_with ~on_item
          ~whole:(fun n -> (n, false))
          c (summed sse)
          (stream_op "/stream/whole")
        >>| sum)
  in
  let* () =
    stream_case "stream, events, with ~whole" (fun on_item ->
        Openapi_async.stream_with ~on_item
          ~whole:(fun n -> (n, false))
          c (summed sse) (stream_op "/stream/sse")
        >>| sum)
  in
  let* () =
    stream_case "stream, JSON Lines" (fun on_item ->
        Openapi_async.stream_with ~on_item c
          (summed (fun () -> R.Stream.json_lines n_codec))
          (stream_op "/stream/lines")
        >>| fun (s, ()) -> Printf.sprintf "sum %d" s)
  in
  let* () =
    stream_case "stream, data that does not decode" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed sse)
          (stream_op "/stream/bad")
        >>| sum)
  in
  let* () =
    stream_case "stream, a 404" (fun on_item ->
        Openapi_async.stream_with ~on_item c (summed sse)
          (stream_op "/stream/no")
        >>| sum)
  in
  let* () =
    stream_case "stream, on_item fails" (fun _ ->
        Openapi_async.stream_with
          ~on_item:(fun _ -> failwith "on_item")
          c (summed sse) (stream_op "/stream/sse")
        >>| sum)
  in
  let sleep s = Async_unix.after (Core.Time_float.Span.of_sec s) in
  let ask path =
    let* (r : R.raw) =
      Openapi_async.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())
    in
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
    let early =
      match String.split_on_char ' ' gone with
      | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10
      | _ -> false
    in
    Printf.printf "%-50s %s, %s, %s\n%!"
      ("stream_with ~deadline, " ^ label)
      r
      (if !late = 0 then "no item after it" else "items after it?!")
      (if early then "the connection closed" else gone);
    return ()
  in
  let* () = deadline "during the body" "async-d1" (fun _ -> return ()) in
  let* () = deadline "on_item waiting" "async-d2" (fun _ -> sleep 0.6) in
  let* () =
    let* r =
      outcome (fun () ->
          Openapi_async.stream_with ~deadline:0.35 c (summed sse)
            (stream_op "/late/async-d4"))
    in
    let* hits = ask "/hits/async-d4" in
    return
      (Printf.printf "%-50s %s, requests: %s\n%!"
         "stream_with ~deadline, before the headers" r hits)
  in
  let* () =
    let* r =
      outcome (fun () ->
          let* d =
            Openapi_async.download ~deadline:0.35 c (stream_op "/slow/async-d5")
          in
          let* () = Pipe.drain d.body in
          d.transfer >>| function Ok () -> () | Error e -> raise (R.Error e))
    in
    return (Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r)
  in
  let* () =
    stream_case "stream_with ~deadline, ended in time" (fun on_item ->
        Openapi_async.stream_with ~deadline:5. ~on_item c (summed sse)
          (stream_op "/stream/sse")
        >>| sum)
  in
  stream_case "stream of a derived client" (fun on_item ->
      Openapi_async.stream_with ~on_item
        (Openapi_async.Client.with_ ~timeout:5. c)
        (summed sse) (stream_op "/stream/sse")
      >>| sum)

let poll_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let* n =
    Openapi_async.poll ~backoff:quick c ready (job "/jobs/async/done-3")
  in
  Printf.printf "%-50s done at request %d\n%!" "poll, done at the third request"
    n;
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~deadline:0.2
          ~backoff:{ quick with initial = 10.; max_delay = 10. }
          c ready (job "/jobs/async/never"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout { path; waited })) ->
      Printf.printf "%-50s Poll_timeout %s, after the deadline: %b\n%!"
        "poll, a deadline (0.2 s, delays of 10 s)" path
        (waited >= 0.2 && waited < 5.)
  | Error e -> Printf.printf "poll, a deadline: %s\n%!" (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, a deadline: done?! %d\n%!" n);
  let* n =
    Openapi_async.poll ~backoff:quick
      (Openapi_async.Client.with_ ~timeout:5. c)
      ready
      (job "/jobs/async/derived/done-2")
  in
  Printf.printf "%-50s done at request %d\n%!"
    "poll of a derived client, done-2" n;
  let* n =
    Openapi_async.poll ~first:(0, true) c ready (job "/jobs/async/unused")
  in
  Printf.printf "%-50s %d requests\n%!" "poll, an answer in hand, done" n;
  let* n =
    Openapi_async.poll ~backoff:quick ~first:(0, false) c ready
      (job "/jobs/async/first/done-2")
  in
  Printf.printf "%-50s done at request %d\n%!"
    "poll, an answer in hand, then done-2" n;
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~deadline:0.3 ~min_timeout:0.1
          (Openapi_async.Client.with_ ~retry:Openapi_async.no_retry c)
          ready (job "/jobs/async/slow"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout { path; _ })) ->
      Printf.printf "%-50s Poll_timeout %s\n%!"
        "poll, a request past the deadline (2 s, 0.3 s)" path
  | Error (R.Error e) ->
      Printf.printf "%-50s %s\n%!" "poll, a request past the deadline"
        (Format.asprintf "%a" R.pp_error e)
  | Error e ->
      Printf.printf "poll, a request past the deadline: %s\n%!"
        (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, a request past the deadline: done?! %d\n%!" n);
  let started = Unix.gettimeofday () in
  let* r =
    Monitor.try_with ~extract_exn:true (fun () ->
        Openapi_async.poll ~deadline:0.3 ~min_timeout:0.1 c ready
          (job "/jobs/async/retried/slow"))
  in
  (match r with
  | Error (R.Error (R.Poll_timeout _)) ->
      Printf.printf "%-50s Poll_timeout, no retry after it: %b\n%!"
        "poll, retries and a deadline (2 s, 0.3 s)"
        (Unix.gettimeofday () -. started < 1.)
  | Error (R.Error e) ->
      Printf.printf "%-50s %s\n%!" "poll, retries and a deadline"
        (Format.asprintf "%a" R.pp_error e)
  | Error e ->
      Printf.printf "poll, retries and a deadline: %s\n%!"
        (Printexc.to_string e)
  | Ok n -> Printf.printf "poll, retries and a deadline: done?! %d\n%!" n);
  return ()

let pages_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let all name path =
    let* r =
      Monitor.try_with ~extract_exn:true (fun () ->
          Openapi_async.all c (pages path))
    in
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
  let* () = items "items, A, B, A" "/pages/cycle" in
  let until name f path =
    let* r =
      Monitor.try_with ~extract_exn:true (fun () ->
          Openapi_async.fold_pages_until c f [] (pages path))
    in
    show name r;
    return ()
  in
  (* Three pages, then a stop: the request that comes back to A is not sent. *)
  let* () =
    until "fold_pages_until, -, A, B, stop before A"
      (fun acc (p : _ R.page) ->
        let acc = acc @ p.items in
        return (if List.length acc >= 3 then `Stop acc else `Continue acc))
      "/pages/cycle"
  in
  until "fold_pages_until, stop after -"
    (fun acc (p : _ R.page) -> return (`Stop (acc @ p.items)))
    "/pages/end"

(* with_stream and verdict, as in test_lwt_curl. *)
let error_name = function
  | R.Error (R.Deadline _) -> "Deadline"
  | R.Error (R.Unexpected _) -> "Unexpected"
  | R.Error (R.Status { status; _ }) -> Printf.sprintf "Status %d" status
  | R.Error (R.Transport _) -> "Transport"
  | Invalid_argument _ -> "Invalid_argument"
  | e -> Printexc.to_string e

let with_stream_cases () =
  let c = Openapi_async.Client.make ~base_url auth in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let quick = R.Retry.make ~initial_delay:0.01 ~max_delay:0.01 () in
  let sleep s = Async_unix.after (Core.Time_float.Span.of_sec s) in
  let ask path =
    let* (r : R.raw) =
      Openapi_async.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())
    in
    return r.body
  in
  let line name s = return (Printf.printf "%-50s %s\n%!" name s) in
  let try_ f =
    Monitor.try_with ~extract_exn:true f >>| function
    | Ok s -> s
    | Error e -> error_name e
  in
  let all (r : _ Openapi_async.reader) =
    let rec go acc =
      r.next () >>= function
      | Some n -> go (n :: acc)
      | None ->
          r.next () >>| fun again ->
          Printf.sprintf "items %s, then %s, stopped %b"
            (String.concat " " (List.rev_map string_of_int acc))
            (if again = None then "None again" else "an item?!")
            (r.result ())
    in
    go []
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream c sse (stream_op "/stream/sse") all)
    >>= line "with_stream, read to the end"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream
          ~whole:(fun n -> n)
          c
          (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
          (stream_op "/stream/whole")
          (fun r ->
            r.next () >>| fun i ->
            Printf.sprintf "%s, result %d"
              (if i = None then "no item" else "an item?!")
              (r.result ())))
    >>= line "with_stream, a whole answer (~whole)"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream c sse (stream_op "/stream/sse") (fun r ->
            return
              (ignore (r.result ());
               "a result?!")))
    >>= line "with_stream, result before the end"
  in
  let* () =
    let* s =
      try_ (fun () ->
          Openapi_async.with_stream c sse (stream_op "/slow/async-w1") (fun r ->
              r.next () >>= fun _ ->
              r.next () >>| fun _ -> "stopped after two items"))
    in
    let* () = sleep 0.5 in
    let* gone = ask "/gone/async-w1" in
    let early =
      match String.split_on_char ' ' gone with
      | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10
      | _ -> false
    in
    line "with_stream, stopping early"
      (s ^ ", " ^ if early then "the connection closed" else gone)
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream c sse (stream_op "/flakylate/async-w2")
          (fun r ->
            let* first = r.next () in
            let* e1 = try_ (fun () -> r.next () >>| fun _ -> "an item?!") in
            let* e2 = try_ (fun () -> r.next () >>| fun _ -> "an item?!") in
            return
              (Printf.sprintf "item %s, then %s, then %s"
                 (match first with Some n -> string_of_int n | None -> "none")
                 e1 e2)))
    >>= line "with_stream, a failure after the first item"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream ~deadline:0.35 c sse
          (stream_op "/slow/async-w3") (fun r ->
            let rec go n =
              r.next () >>= function
              | Some _ -> go (n + 1)
              | None -> return "ended?!"
            in
            go 0))
    >>= line "with_stream ~deadline, during the body"
  in
  let unexpected e v =
    match e with
    | R.Unexpected _ -> R.Retry.Retry { delay = None; safe = true }
    | _ -> v
  in
  let retried name path ?verdict ?(meth = `GET) () =
    let op = R.make ~meth ~path ~response:(R.Json n_codec) () in
    let* r =
      try_ (fun () ->
          Openapi_async.with_stream
            (Openapi_async.Client.with_ ~retry:quick ?verdict c)
            sse op all)
    in
    let* hits = ask ("/hits/" ^ Filename.basename path) in
    line name (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    retried "with_stream, fails before the first item" "/flaky/async-r1-2" ()
  in
  let* () =
    retried "  with a verdict that retries it" "/flaky/async-r2-2"
      ~verdict:unexpected ()
  in
  let* () =
    retried "with_stream, a 503 to a POST" "/flaky503/async-r3-1" ~meth:`POST ()
  in
  let* () =
    retried "  with a verdict that retries it" "/flaky503/async-r4-1"
      ~meth:`POST
      ~verdict:(fun e v ->
        match (e, v) with
        | R.Status { status = 503; _ }, R.Retry.Retry r ->
            R.Retry.Retry { r with safe = true }
        | _ -> v)
      ()
  in
  let* () =
    retried "with_stream, fails after the first item" "/flakylate/async-r5"
      ~verdict:unexpected ()
  in
  let* () =
    let* r =
      try_ (fun () ->
          Openapi_async.stream_with
            (Openapi_async.Client.with_ ~retry:quick ~verdict:unexpected c)
            (summed sse)
            (stream_op "/flaky/async-r6-1")
          >>| fun (s, _) -> Printf.sprintf "sum %d" s)
    in
    let* hits = ask "/hits/async-r6-1" in
    line "stream_with, fails before the first item, retried"
      (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    let* r =
      try_ (fun () ->
          Openapi_async.run
            (Openapi_async.Client.with_ ~retry:quick
               ~verdict:(fun _ _ -> R.Retry.Fail)
               c)
            (R.make ~meth:`GET ~path:"/flaky503/async-r7-1" ~response:R.Text ())
          >>| fun _ -> "succeeded?!")
    in
    let* hits = ask "/hits/async-r7-1" in
    line "run, a 503 to a GET, a verdict that fails it"
      (Printf.sprintf "%s, requests: %s" r hits)
  in
  let closed name =
    let* gone = ask ("/gone/" ^ name) in
    let early =
      match String.split_on_char ' ' gone with
      | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 20
      | _ -> false
    in
    return (if early then "the connection closed" else gone)
  in
  let* () =
    let* pending, s =
      Openapi_async.with_stream c sse (stream_op "/slow/async-w4") (fun r ->
          let rec go () =
            r.next () >>= function Some _ -> go () | None -> return "None"
          in
          let pending = try_ go in
          sleep 0.35 >>| fun () -> (pending, "returned"))
    in
    let* () = sleep 0.5 in
    let* gone = closed "async-w4" in
    let waiting =
      match Deferred.peek pending with
      | Some v -> "the waiting next gave " ^ v
      | None -> "the waiting next still waits?!"
    in
    line "with_stream, f done while next waits"
      (String.concat ", " [ s; waiting; gone ])
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream (Openapi_async.Client.with_ ~timeout:0.3 c)
          sse (stream_op "/slow/async-p1") (fun r ->
            let* a = r.next () in
            let* () = sleep 0.6 in
            let* b = r.next () in
            return
              (Printf.sprintf "items %s"
                 (String.concat " "
                    (List.map
                       (function Some n -> string_of_int n | None -> "none")
                       [ a; b ])))))
    >>= line "with_stream ~timeout:0.3, 0.6 s between two items"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream ~count_pauses:true
          (Openapi_async.Client.with_ ~timeout:0.3 c) sse
          (stream_op "/slow/async-p2") (fun r ->
            r.next () >>= fun _ ->
            sleep 0.6 >>= fun () ->
            r.next () >>| function
            | Some n -> Printf.sprintf "item %d?!" n
            | None -> "none?!"))
    >>= line "  with ~count_pauses:true"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream ~count_pauses:true
          (Openapi_async.Client.with_ ~timeout:0.3 c)
          sse (stream_op "/stream/sse") all)
    >>= line "  with ~count_pauses:true, without pauses"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream ~count_pauses:true
          (Openapi_async.Client.with_ ~timeout:0.3 c) sse
          (stream_op "/slow/async-p3") (fun r ->
            let rec go acc k =
              if k = 0 then
                return
                  (Printf.sprintf "items %s" (String.concat " " (List.rev acc)))
              else
                r.next () >>= function
                | Some n -> go (string_of_int n :: acc) (k - 1)
                | None -> go acc 0
            in
            go [] 5))
    >>= line "  with ~count_pauses:true, 0.5 s of items read as they come"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.stream_with ~count_pauses:true
          ~on_item:(fun _ -> sleep 0.6)
          (Openapi_async.Client.with_ ~timeout:0.3 c)
          (summed sse) (stream_op "/stream/sse")
        >>| fun (s, _) -> Printf.sprintf "sum %d?!" s)
    >>= line "stream_with ~timeout:0.3 ~count_pauses:true, an on_item of 0.6 s"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.stream_with
          ~on_item:(fun _ -> sleep 0.6)
          (Openapi_async.Client.with_ ~timeout:0.3 c)
          (summed sse) (stream_op "/stream/sse")
        >>| fun (s, _) -> Printf.sprintf "sum %d" s)
    >>= line "stream_with ~timeout:0.3, an on_item of 0.6 s"
  in
  let* () =
    try_ (fun () ->
        Openapi_async.with_stream
          ~whole:(fun n -> n)
          (Openapi_async.Client.with_ ~timeout:0.3 c)
          (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
          (stream_op "/holdwhole/async")
          (fun r ->
            r.next () >>| fun _ -> Printf.sprintf "result %d?!" (r.result ())))
    >>= line "with_stream ~timeout:0.3 ~whole, a body held 1 s"
  in
  let stalled name path ?deadline ?timeout ?verdict () =
    let* r =
      try_ (fun () ->
          Openapi_async.with_stream ?deadline
            (Openapi_async.Client.with_ ~retry:quick ?timeout ?verdict c)
            sse (stream_op path) all)
    in
    let* hits = ask ("/hits/" ^ Filename.basename path) in
    line name (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    stalled "with_stream ~deadline, before the first item" "/stall/async-s1"
      ~deadline:0.35 ()
  in
  let* () =
    stalled "with_stream ~timeout, before the first item" "/stall/async-s2"
      ~timeout:0.3 ()
  in
  let* () =
    stalled "  with a verdict that retries it" "/stall/async-s3" ~timeout:0.3
      ~verdict:(fun e v ->
        match e with
        | R.Transport _ -> R.Retry.Retry { delay = None; safe = true }
        | _ -> v)
      ()
  in
  try_ (fun () ->
      Openapi_async.with_stream
        (Openapi_async.Client.with_ ~timeout:5. c)
        sse (stream_op "/stream/sse") all)
  >>= line "with_stream of a derived client"

let log_seen = ref []

(* The log's events carry the bodies: the request's, and the response's,
   decoded for [run], as received for [exchange]. *)
let log_body (e : R.Log.event) =
  let body = function Some b -> b | None -> "-" in
  match e with
  | Request { meth; body = b; _ } ->
      log_seen := Printf.sprintf "  request %s: %s" meth (body b) :: !log_seen
  | Response { status; body = b; _ } ->
      log_seen :=
        Printf.sprintf "  response %d: %s" status (body b) :: !log_seen
  | Retry _ | Failure _ | Redirect _ -> ()

let print_log_seen () =
  print_endline "bodies in the log:";
  List.iter print_endline (List.rev !log_seen)

let form_op =
  R.make ~meth:`POST ~path:"/pages/end"
    ~body:(R.Form_body [ ("name", "x y") ])
    ~response:R.Text ()

let log_cases () =
  let c = Openapi_async.Client.make ~base_url ~log:log_body auth in
  let* _ = Openapi_async.run c (pages "/pages/end") in
  let* _ = Openapi_async.exchange c form_op in
  print_log_seen ();
  return ()

let main () =
  let* () =
    case "GET" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `GET))
  in
  let* () =
    case "GET" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `GET))
  in
  let* () =
    case "GET, with_idempotent false" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (Openapi_runtime.with_idempotent false (op `GET)))
  in
  let* () =
    case "POST" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `POST))
  in
  let* () =
    case "PATCH" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `PATCH))
  in
  let* () =
    case "PUT" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `PUT))
  in
  let* () =
    case "DELETE" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `DELETE))
  in
  let* () =
    case "POST, with_idempotent true" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (Openapi_runtime.with_idempotent true (op `POST)))
  in
  let* () =
    case "POST, an idempotent operation" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op ~idempotent:true `POST))
  in
  let* () =
    case "POST, with_idempotent false (on an idempotent op)" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (Openapi_runtime.with_idempotent false (op ~idempotent:true `POST)))
  in
  let* () =
    case "POST, an idempotency key (Stripe's rules)" (fun () ->
        Stripe.exchange (Stripe.Client.make ~base_url auth) (op `POST))
  in
  let* () =
    case "POST, every method retried (Cloudflare's rules)" (fun () ->
        Cloudflare.exchange (Cloudflare.Client.make ~base_url auth) (op `POST))
  in
  let* () =
    case "PUT, streamed body" (fun () ->
        Deferred.map
          ~f:(fun body -> { R.status = 200; headers = []; body })
          (Openapi_async.upload ~length:3
             (Openapi_async.Client.make ~base_url auth)
             (Pipe.of_list [ "abc" ]) (op `PUT)))
  in
  let* () =
    no_base_url "run" (fun () ->
        Openapi_async.run (Openapi_async.Client.make auth) (op `GET))
  in
  let* () =
    no_base_url "upload" (fun () ->
        Openapi_async.upload
          (Openapi_async.Client.make auth)
          (Pipe.of_list [ "abc" ]) (op `PUT))
  in
  let* () =
    case "GET" (fun () ->
        Openapi_async.exchange
          (Openapi_async.Client.make ~base_url auth)
          (op `GET))
  in
  let* () = pages_cases () in
  let* () = log_cases () in
  let* () = poll_cases () in
  let* () = stream_cases () in
  with_stream_cases ()

let () = Async_unix.Thread_safe.block_on_async_exn main
