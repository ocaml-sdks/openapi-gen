(* openapi-lwt-curl: which requests reuse a connection (see dune). *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let ( let* ) = Lwt.bind
let base_url = Reuse_server.start ~expected:Sys.argv.(1) ()
let auth = R.Token "unused"

module Api (Rules : sig
  val rules : R.Retry.rules
end) =
struct
  include R.Default_api

  let retry_rules = Rules.rules
end

module Stripe = Openapi_lwt.Make (Api (struct
  let rules =
    { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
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
           map (fun n d -> (n, d))
           |> mem "requests" Jsont.int ~enc:fst
           |> mem "done" Jsont.bool ~enc:snd
           |> finish))
    ()

let quick = { R.Poll.initial = 0.01; multiplier = 1.; max_delay = 0.01 }
let ready (n, d) = if d then Some n else None

(* Streams: events up to [DONE], a whole answer with ~whole, JSON Lines,
   data that does not decode, a 404, an on_item that fails, a derived
   client. *)
let n_codec =
  Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)

let stream_op path = R.make ~meth:`GET ~path ~response:(R.Json n_codec) ()
let summed d () = R.Stream.fold ( + ) 0 (d ())

let stream_case name f =
  Lwt.catch
    (fun () ->
      let seen = ref [] in
      let* r =
        f (fun n ->
            seen := n :: !seen;
            Lwt.return ())
      in
      let items =
        if !seen = [] then "none"
        else String.concat " " (List.rev_map string_of_int !seen)
      in
      Printf.printf "%-50s items %s, %s\n%!" name items r;
      Lwt.return ())
    (function
      | R.Error (R.Unexpected { status; _ }) ->
          Lwt.return
            (Printf.printf "%-50s Unexpected, status %d\n%!" name status)
      | R.Error (R.Status { status; _ }) ->
          Lwt.return (Printf.printf "%-50s Status %d\n%!" name status)
      | Failure m -> Lwt.return (Printf.printf "%-50s Failure %s\n%!" name m)
      | e -> Lwt.fail e)

let stream_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let* () =
    stream_case "stream, events up to [DONE]" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~on_item c (summed sse)
             (stream_op "/stream/sse")))
  in
  let* () =
    stream_case "stream, a whole answer (~whole)" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~on_item
             ~whole:(fun n -> (n, false))
             c (summed sse)
             (stream_op "/stream/whole")))
  in
  let* () =
    stream_case "stream, events, with ~whole" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~on_item
             ~whole:(fun n -> (n, false))
             c (summed sse) (stream_op "/stream/sse")))
  in
  let* () =
    stream_case "stream, JSON Lines" (fun on_item ->
        Lwt.map
          (fun (s, ()) -> Printf.sprintf "sum %d" s)
          (Openapi_lwt.stream_with ~on_item c
             (summed (fun () -> R.Stream.json_lines n_codec))
             (stream_op "/stream/lines")))
  in
  let* () =
    stream_case "stream, data that does not decode" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~on_item c (summed sse)
             (stream_op "/stream/bad")))
  in
  let* () =
    stream_case "stream, a 404" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~on_item c (summed sse)
             (stream_op "/stream/no")))
  in
  let* () =
    stream_case "stream, on_item fails" (fun _ ->
        Lwt.map sum
          (Openapi_lwt.stream_with
             ~on_item:(fun _ -> failwith "on_item")
             c (summed sse) (stream_op "/stream/sse")))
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
    let* (r : R.raw) =
      Openapi_lwt.exchange c
        (R.make ~meth:`GET ~path:("/gone/" ^ name) ~response:R.Text ())
    in
    let early =
      match String.split_on_char ' ' r.body with
      | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10
      | _ -> false
    in
    Printf.printf "%-50s %s, %s\n%!"
      ("stream_with, cancelled" ^ if wait then ", on_item waiting" else "")
      (match Lwt.state p with
      | Lwt.Fail Lwt.Canceled -> "Canceled"
      | _ -> "not Canceled?!")
      (if early then "the connection closed" else r.body);
    Lwt.return ()
  in
  let* () = cancelled "lwt-1" ~wait:false in
  let* () = cancelled "lwt-2" ~wait:true in
  let ask path =
    let* (r : R.raw) =
      Openapi_lwt.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())
    in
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
              ~on_item:(fun i ->
                if !over then incr late;
                on_item i)
              (summed sse)
              (stream_op ("/slow/" ^ name))
          in
          Lwt.return "succeeded?!")
        (function
          | R.Error (R.Deadline _) -> Lwt.return "Deadline"
          | e -> Lwt.return (Printexc.to_string e))
    in
    over := true;
    let* () = Lwt_unix.sleep 0.5 in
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
    Lwt.return ()
  in
  let* () = deadline "during the body" "lwt-d1" (fun _ -> Lwt.return ()) in
  let* () = deadline "on_item waiting" "lwt-d2" (fun _ -> Lwt_unix.sleep 10.) in
  let* () =
    deadline "on_item not cancelable" "lwt-d3" (fun _ ->
        Lwt.protected (Lwt_unix.sleep 0.6))
  in
  let* () =
    let* r =
      Lwt.catch
        (fun () ->
          Lwt.map
            (fun _ -> "succeeded?!")
            (Openapi_lwt.stream_with ~deadline:0.35 c (summed sse)
               (stream_op "/late/lwt-d4")))
        (function
          | R.Error (R.Deadline _) -> Lwt.return "Deadline"
          | e -> Lwt.return (Printexc.to_string e))
    in
    let* hits = ask "/hits/lwt-d4" in
    Lwt.return
      (Printf.printf "%-50s %s, requests: %s\n%!"
         "stream_with ~deadline, before the headers" r hits)
  in
  let* () =
    let* r =
      Lwt.catch
        (fun () ->
          let* d =
            Openapi_lwt.download ~deadline:0.35 c (stream_op "/slow/lwt-d5")
          in
          Lwt.map (fun () -> "succeeded?!") (Lwt_stream.iter ignore d.body))
        (function
          | R.Error (R.Deadline _) -> Lwt.return "Deadline"
          | e -> Lwt.return (Printexc.to_string e))
    in
    Lwt.return (Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r)
  in
  (* Without stream_with's own timer: the retry budget cut to the deadline
     and the timeout read as a Deadline. *)
  let* () =
    let* r =
      Lwt.catch
        (fun () ->
          Lwt.map
            (fun _ -> "succeeded?!")
            (Openapi_lwt.download ~deadline:0.35 c (stream_op "/late/lwt-d6")))
        (function
          | R.Error (R.Deadline _) -> Lwt.return "Deadline"
          | e -> Lwt.return (Printexc.to_string e))
    in
    let* hits = ask "/hits/lwt-d6" in
    Lwt.return
      (Printf.printf "%-50s %s, requests: %s\n%!"
         "download ~deadline, before the headers" r hits)
  in
  let* () =
    stream_case "stream_with ~deadline, ended in time" (fun on_item ->
        Lwt.map sum
          (Openapi_lwt.stream_with ~deadline:5. ~on_item c (summed sse)
             (stream_op "/stream/sse")))
  in
  stream_case "stream of a derived client" (fun on_item ->
      Lwt.map sum
        (Openapi_lwt.stream_with ~on_item
           (Openapi_lwt.Client.with_ ~timeout:5. c)
           (summed sse) (stream_op "/stream/sse")))

(* with_stream: the items read as wanted, to the end or stopping early (the
   server sees the connection closed), [None] then [None] again, [result]
   before the end, a failure given again, a deadline. Retries until the
   first item, as [verdict] says: a stream that fails before it, a 503 to
   a POST, a stream that fails after it (not retried). *)
let error_name = function
  | R.Error (R.Deadline _) -> "Deadline"
  | R.Error (R.Unexpected _) -> "Unexpected"
  | R.Error (R.Status { status; _ }) -> Printf.sprintf "Status %d" status
  | R.Error (R.Transport _) -> "Transport"
  | Invalid_argument _ -> "Invalid_argument"
  | e -> Printexc.to_string e

let with_stream_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec in
  let quick = R.Retry.make ~initial_delay:0.01 ~max_delay:0.01 () in
  let ask path =
    let* (r : R.raw) =
      Openapi_lwt.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())
    in
    Lwt.return r.body
  in
  let line name s = Lwt.return (Printf.printf "%-50s %s\n%!" name s) in
  let try_ f = Lwt.catch f (fun e -> Lwt.return (error_name e)) in
  (* Every item, then [None] twice, and the result. *)
  let all (r : _ Openapi_lwt.reader) =
    let rec go acc =
      Lwt.bind (r.next ()) (function
        | Some n -> go (n :: acc)
        | None ->
            Lwt.map
              (fun again ->
                Printf.sprintf "items %s, then %s, stopped %b"
                  (String.concat " " (List.rev_map string_of_int acc))
                  (if again = None then "None again" else "an item?!")
                  (r.result ()))
              (r.next ()))
    in
    go []
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream c sse (stream_op "/stream/sse") all))
      (line "with_stream, read to the end")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream
             ~whole:(fun n -> n)
             c
             (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
             (stream_op "/stream/whole")
             (fun r ->
               Lwt.map
                 (fun i ->
                   Printf.sprintf "%s, result %d"
                     (if i = None then "no item" else "an item?!")
                     (r.result ()))
                 (r.next ()))))
      (line "with_stream, a whole answer (~whole)")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream c sse (stream_op "/stream/sse") (fun r ->
               Lwt.return
                 (ignore (r.result ());
                  "a result?!"))))
      (line "with_stream, result before the end")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream c sse (stream_op "/slow/lwt-w1") (fun r ->
               Lwt.bind (r.next ()) (fun _ ->
                   Lwt.map (fun _ -> "stopped after two items") (r.next ())))))
      (fun s ->
        let* () = Lwt_unix.sleep 0.5 in
        let* gone = ask "/gone/lwt-w1" in
        let early =
          match String.split_on_char ' ' gone with
          | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 10
          | _ -> false
        in
        line "with_stream, stopping early"
          (s ^ ", " ^ if early then "the connection closed" else gone))
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream c sse (stream_op "/flakylate/lwt-w2")
             (fun r ->
               let* first = r.next () in
               let* e1 =
                 try_ (fun () -> Lwt.map (fun _ -> "an item?!") (r.next ()))
               in
               let* e2 =
                 try_ (fun () -> Lwt.map (fun _ -> "an item?!") (r.next ()))
               in
               Lwt.return
                 (Printf.sprintf "item %s, then %s, then %s"
                    (match first with
                    | Some n -> string_of_int n
                    | None -> "none")
                    e1 e2))))
      (line "with_stream, a failure after the first item")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream ~deadline:0.35 c sse
             (stream_op "/slow/lwt-w3") (fun r ->
               let rec go n =
                 Lwt.bind (r.next ()) (function
                   | Some _ -> go (n + 1)
                   | None -> Lwt.return "ended?!")
               in
               go 0)))
      (line "with_stream ~deadline, during the body")
  in
  (* Retries until the first item. *)
  let unexpected e v =
    match e with
    | R.Unexpected _ -> R.Retry.Retry { delay = None; safe = true }
    | _ -> v
  in
  let retried name path ?verdict ?(meth = `GET) () =
    let op = R.make ~meth ~path ~response:(R.Json n_codec) () in
    let* r =
      try_ (fun () ->
          Openapi_lwt.with_stream
            (Openapi_lwt.Client.with_ ~retry:quick ?verdict c)
            sse op all)
    in
    let* hits = ask ("/hits/" ^ Filename.basename path) in
    line name (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    retried "with_stream, fails before the first item" "/flaky/lwt-r1-2" ()
  in
  let* () =
    retried "  with a verdict that retries it" "/flaky/lwt-r2-2"
      ~verdict:unexpected ()
  in
  let* () =
    retried "with_stream, a 503 to a POST" "/flaky503/lwt-r3-1" ~meth:`POST ()
  in
  let* () =
    retried "  with a verdict that retries it" "/flaky503/lwt-r4-1" ~meth:`POST
      ~verdict:(fun e v ->
        match (e, v) with
        | R.Status { status = 503; _ }, R.Retry.Retry r ->
            R.Retry.Retry { r with safe = true }
        | _ -> v)
      ()
  in
  let* () =
    retried "with_stream, fails after the first item" "/flakylate/lwt-r5"
      ~verdict:unexpected ()
  in
  let* () =
    let* r =
      try_ (fun () ->
          Lwt.map
            (fun (s, _) -> Printf.sprintf "sum %d" s)
            (Openapi_lwt.stream_with
               (Openapi_lwt.Client.with_ ~retry:quick ~verdict:unexpected c)
               (summed sse)
               (stream_op "/flaky/lwt-r6-1")))
    in
    let* hits = ask "/hits/lwt-r6-1" in
    line "stream_with, fails before the first item, retried"
      (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    let* r =
      try_ (fun () ->
          Lwt.map
            (fun _ -> "succeeded?!")
            (Openapi_lwt.run
               (Openapi_lwt.Client.with_ ~retry:quick
                  ~verdict:(fun _ _ -> R.Retry.Fail)
                  c)
               (R.make ~meth:`GET ~path:"/flaky503/lwt-r7-1" ~response:R.Text ())))
    in
    let* hits = ask "/hits/lwt-r7-1" in
    line "run, a 503 to a GET, a verdict that fails it"
      (Printf.sprintf "%s, requests: %s" r hits)
  in
  (* [f] done while a [next] waits: that [next] gives [None], and the
     connection is closed. *)
  let closed name =
    let* gone = ask ("/gone/" ^ name) in
    let early =
      match String.split_on_char ' ' gone with
      | [ "closed,"; "at"; "event"; i ] -> int_of_string i <= 20
      | _ -> false
    in
    Lwt.return (if early then "the connection closed" else gone)
  in
  let* () =
    let* pending, s =
      Openapi_lwt.with_stream c sse (stream_op "/slow/lwt-w4") (fun r ->
          let rec go () =
            Lwt.bind (r.next ()) (function
              | Some _ -> go ()
              | None -> Lwt.return "None")
          in
          let pending = Lwt.catch go (fun e -> Lwt.return (error_name e)) in
          Lwt.map (fun () -> (pending, "returned")) (Lwt_unix.sleep 0.35))
    in
    let* () = Lwt_unix.sleep 0.5 in
    let* gone = closed "lwt-w4" in
    let waiting =
      match Lwt.state pending with
      | Lwt.Return v -> "the waiting next gave " ^ v
      | _ -> "the waiting next still waits?!"
    in
    line "with_stream, f done while next waits"
      (String.concat ", " [ s; waiting; gone ])
  in
  (* The timeout counts only the waits for the body: a reader, or an
     on_item, may take longer between two items. *)
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream (Openapi_lwt.Client.with_ ~timeout:0.3 c)
             sse (stream_op "/slow/lwt-p1") (fun r ->
               let* a = r.next () in
               let* () = Lwt_unix.sleep 0.6 in
               let* b = r.next () in
               Lwt.return
                 (Printf.sprintf "items %s"
                    (String.concat " "
                       (List.map
                          (function
                            | Some n -> string_of_int n | None -> "none")
                          [ a; b ]))))))
      (line "with_stream ~timeout:0.3, 0.6 s between two items")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream ~count_pauses:true
             (Openapi_lwt.Client.with_ ~timeout:0.3 c)
             sse (stream_op "/slow/lwt-p2") (fun r ->
               let* _ = r.next () in
               let* () = Lwt_unix.sleep 0.6 in
               let* b = r.next () in
               Lwt.return
                 (match b with
                 | Some n -> Printf.sprintf "item %d?!" n
                 | None -> "none?!"))))
      (line "  with ~count_pauses:true")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream ~count_pauses:true
             (Openapi_lwt.Client.with_ ~timeout:0.3 c)
             sse (stream_op "/stream/sse") all))
      (line "  with ~count_pauses:true, without pauses")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream ~count_pauses:true
             (Openapi_lwt.Client.with_ ~timeout:0.3 c)
             sse (stream_op "/slow/lwt-p3") (fun r ->
               let rec go acc k =
                 if k = 0 then
                   Lwt.return
                     (Printf.sprintf "items %s"
                        (String.concat " " (List.rev acc)))
                 else
                   Lwt.bind (r.next ()) (function
                     | Some n -> go (string_of_int n :: acc) (k - 1)
                     | None -> go acc 0)
               in
               go [] 5)))
      (line "  with ~count_pauses:true, 0.5 s of items read as they come")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Lwt.map
             (fun (s, _) -> Printf.sprintf "sum %d?!" s)
             (Openapi_lwt.stream_with ~count_pauses:true
                ~on_item:(fun _ -> Lwt_unix.sleep 0.6)
                (Openapi_lwt.Client.with_ ~timeout:0.3 c)
                (summed sse) (stream_op "/stream/sse"))))
      (line "stream_with ~timeout:0.3 ~count_pauses:true, an on_item of 0.6 s")
  in
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Lwt.map
             (fun (s, _) -> Printf.sprintf "sum %d" s)
             (Openapi_lwt.stream_with
                ~on_item:(fun _ -> Lwt_unix.sleep 0.6)
                (Openapi_lwt.Client.with_ ~timeout:0.3 c)
                (summed sse) (stream_op "/stream/sse"))))
      (line "stream_with ~timeout:0.3, an on_item of 0.6 s")
  in
  (* A whole answer's body, held after its headers, is a wait for the body. *)
  let* () =
    Lwt.bind
      (try_ (fun () ->
           Openapi_lwt.with_stream
             ~whole:(fun n -> n)
             (Openapi_lwt.Client.with_ ~timeout:0.3 c)
             (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
             (stream_op "/holdwhole/lwt")
             (fun r ->
               Lwt.map
                 (fun _ -> Printf.sprintf "result %d?!" (r.result ()))
                 (r.next ()))))
      (line "with_stream ~timeout:0.3 ~whole, a body held 1 s")
  in
  (* Between the headers and the first item. *)
  let stalled name path ?deadline ?timeout ?verdict () =
    let* r =
      try_ (fun () ->
          Openapi_lwt.with_stream ?deadline
            (Openapi_lwt.Client.with_ ~retry:quick ?timeout ?verdict c)
            sse (stream_op path) all)
    in
    let* hits = ask ("/hits/" ^ Filename.basename path) in
    line name (Printf.sprintf "%s, requests: %s" r hits)
  in
  let* () =
    stalled "with_stream ~deadline, before the first item" "/stall/lwt-s1"
      ~deadline:0.35 ()
  in
  let* () =
    stalled "with_stream ~timeout, before the first item" "/stall/lwt-s2"
      ~timeout:0.3 ()
  in
  let* () =
    stalled "  with a verdict that retries it" "/stall/lwt-s3" ~timeout:0.3
      ~verdict:(fun e v ->
        match e with
        | R.Transport _ -> R.Retry.Retry { delay = None; safe = true }
        | _ -> v)
      ()
  in
  let* () =
    let p = Openapi_lwt.with_stream c sse (stream_op "/stall/lwt-s4") all in
    let* () = Lwt_unix.sleep 0.35 in
    Lwt.cancel p;
    let* () = Lwt_unix.sleep 1.5 in
    let* gone = closed "lwt-s4" in
    line "with_stream, cancelled before the first item"
      ((match Lwt.state p with
         | Lwt.Fail Lwt.Canceled -> "Canceled"
         | _ -> "not Canceled?!")
      ^ ", " ^ gone)
  in
  Lwt.bind
    (try_ (fun () ->
         Openapi_lwt.with_stream
           (Openapi_lwt.Client.with_ ~timeout:5. c)
           sse (stream_op "/stream/sse") all))
    (line "with_stream of a derived client")

let poll_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let* n = Openapi_lwt.poll ~backoff:quick c ready (job "/jobs/lwt/done-3") in
  Printf.printf "%-50s done at request %d\n%!" "poll, done at the third request"
    n;
  let* () =
    Lwt.catch
      (fun () ->
        let* n =
          Openapi_lwt.poll ~deadline:0.2
            ~backoff:{ quick with initial = 10.; max_delay = 10. }
            c ready (job "/jobs/lwt/never")
        in
        Printf.printf "%-50s done?! %d\n%!" "poll, a deadline" n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout { path; waited }) ->
            Printf.printf "%-50s Poll_timeout %s, after the deadline: %b\n%!"
              "poll, a deadline (0.2 s, delays of 10 s)" path
              (waited >= 0.2 && waited < 5.);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let* n =
    Openapi_lwt.poll ~backoff:quick
      (Openapi_lwt.Client.with_ ~timeout:5. c)
      ready
      (job "/jobs/lwt/derived/done-2")
  in
  Printf.printf "%-50s done at request %d\n%!"
    "poll of a derived client, done-2" n;
  let* n = Openapi_lwt.poll ~first:(0, true) c ready (job "/jobs/lwt/unused") in
  Printf.printf "%-50s %d requests\n%!" "poll, an answer in hand, done" n;
  let* n =
    Openapi_lwt.poll ~backoff:quick ~first:(0, false) c ready
      (job "/jobs/lwt/first/done-2")
  in
  Printf.printf "%-50s done at request %d\n%!"
    "poll, an answer in hand, then done-2" n;
  let* () =
    Lwt.catch
      (fun () ->
        let* n =
          Openapi_lwt.poll ~deadline:0.3 ~min_timeout:0.1
            (Openapi_lwt.Client.with_ ~retry:Openapi_lwt.no_retry c)
            ready (job "/jobs/lwt/slow")
        in
        Printf.printf "%-50s done?! %d\n%!" "poll, a request past the deadline"
          n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout { path; _ }) ->
            Printf.printf "%-50s Poll_timeout %s\n%!"
              "poll, a request past the deadline (2 s, 0.3 s)" path;
            Lwt.return ()
        | R.Error e ->
            Printf.printf "%-50s %s\n%!" "poll, a request past the deadline"
              (Format.asprintf "%a" R.pp_error e);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let* () =
    let started = Unix.gettimeofday () in
    Lwt.catch
      (fun () ->
        let* n =
          Openapi_lwt.poll ~deadline:0.3 ~min_timeout:0.1 c ready
            (job "/jobs/lwt/retried/slow")
        in
        Printf.printf "%-50s done?! %d\n%!" "poll, retries and a deadline" n;
        Lwt.return ())
      (function
        | R.Error (R.Poll_timeout _) ->
            Printf.printf "%-50s Poll_timeout, no retry after it: %b\n%!"
              "poll, retries and a deadline (2 s, 0.3 s)"
              (Unix.gettimeofday () -. started < 1.);
            Lwt.return ()
        | R.Error e ->
            Printf.printf "%-50s %s\n%!" "poll, retries and a deadline"
              (Format.asprintf "%a" R.pp_error e);
            Lwt.return ()
        | e -> Lwt.fail e)
  in
  let started = Unix.gettimeofday () in
  let p =
    Openapi_lwt.poll
      ~backoff:{ quick with initial = 10.; max_delay = 10. }
      c ready
      (job "/jobs/lwt/cancelled")
  in
  let* () = Lwt_unix.sleep 0.2 in
  Lwt.cancel p;
  Lwt.catch
    (fun () -> Lwt.map (fun _ -> print_endline "poll, cancelled: done?!") p)
    (function
      | Lwt.Canceled ->
          Printf.printf "%-50s Canceled, at once: %b\n%!"
            "poll, cancelled while it sleeps"
            (Unix.gettimeofday () -. started < 5.);
          Lwt.return ()
      | e -> Lwt.fail e)

let pages_cases () =
  let c = Openapi_lwt.Client.make ~base_url auth in
  let items op = Lwt_seq.to_list (Openapi_lwt.items c op) in
  let* () =
    pages_case "all, A, B, end" (fun () ->
        Openapi_lwt.all c (pages "/pages/end"))
  in
  let* () =
    pages_case "all, A, B, A" (fun () ->
        Openapi_lwt.all c (pages "/pages/cycle"))
  in
  let* () =
    pages_case "items, A, B, end" (fun () -> items (pages "/pages/end"))
  in
  let* () =
    pages_case "items, A, B, A" (fun () -> items (pages "/pages/cycle"))
  in
  (* Three pages, then a stop: the request that comes back to A is not sent. *)
  let two_pages acc (p : _ R.page) =
    let acc = acc @ p.items in
    Lwt.return (if List.length acc >= 3 then `Stop acc else `Continue acc)
  in
  let* () =
    pages_case "fold_pages_until, -, A, B, stop before A" (fun () ->
        Openapi_lwt.fold_pages_until c two_pages [] (pages "/pages/cycle"))
  in
  pages_case "fold_pages_until, stop after -" (fun () ->
      Openapi_lwt.fold_pages_until c
        (fun acc (p : _ R.page) -> Lwt.return (`Stop (acc @ p.items)))
        [] (pages "/pages/end"))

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
  let c = Openapi_lwt.Client.make ~base_url ~log:log_body auth in
  let* _ = Openapi_lwt.run c (pages "/pages/end") in
  let* _ = Openapi_lwt.exchange c form_op in
  print_log_seen ();
  Lwt.return ()

let () =
  Lwt_main.run
    (let* () =
       case "GET" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `GET))
     in
     let* () =
       case "GET" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `GET))
     in
     let* () =
       case "GET, with_idempotent false" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (Openapi_runtime.with_idempotent false (op `GET)))
     in
     let* () =
       case "POST" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `POST))
     in
     let* () =
       case "PATCH" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `PATCH))
     in
     let* () =
       case "PUT" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `PUT))
     in
     let* () =
       case "DELETE" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `DELETE))
     in
     let* () =
       case "POST, with_idempotent true" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (Openapi_runtime.with_idempotent true (op `POST)))
     in
     let* () =
       case "POST, an idempotent operation" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op ~idempotent:true `POST))
     in
     let* () =
       case "POST, with_idempotent false (on an idempotent op)" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (Openapi_runtime.with_idempotent false (op ~idempotent:true `POST)))
     in
     let* () =
       case "POST, an idempotency key (Stripe's rules)" (fun () ->
           Stripe.exchange (Stripe.Client.make ~base_url auth) (op `POST))
     in
     let* () =
       case "POST, every method retried (Cloudflare's rules)" (fun () ->
           Cloudflare.exchange
             (Cloudflare.Client.make ~base_url auth)
             (op `POST))
     in
     let* () =
       case "PUT, streamed body" (fun () ->
           Lwt.map
             (fun body -> { R.status = 200; headers = []; body })
             (Openapi_lwt.upload ~length:3
                (Openapi_lwt.Client.make ~base_url auth)
                (Lwt_stream.of_list [ "abc" ])
                (op `PUT)))
     in
     let* () =
       case "GET" (fun () ->
           Openapi_lwt.exchange
             (Openapi_lwt.Client.make ~base_url auth)
             (op `GET))
     in
     (* A credentials provider that raises rather than failing its promise:
        the call returns a failed promise, for run, exchange and upload. *)
     let client =
       Cloudflare.Client.make ~base_url
         ~credentials:(fun ?rejected:_ () -> failwith "no token")
         auth
     in
     let check name f =
       match f () with
       | exception e ->
           Lwt.return
             (Printf.printf "%-50s raised at the call: %s\n%!" name
                (Printexc.to_string e))
       | p ->
           Lwt.catch
             (fun () ->
               Lwt.map (fun _ -> Printf.printf "%-50s succeeded\n%!" name) p)
             (fun e ->
               Lwt.return
                 (Printf.printf "%-50s a failed promise: %s\n%!" name
                    (Printexc.to_string e)))
     in
     (* A client's copy with another base URL, or none: the same headers
        and credentials; with none, the operation's own base URL. *)
     let unreachable =
       Cloudflare.Client.make ~base_url:"http://127.0.0.1:9"
         ~headers:[ ("X-Client", "1") ]
         auth
     in
     let* () =
       case "with_base_url (Some _)" (fun () ->
           Cloudflare.exchange
             (Cloudflare.Client.with_base_url unreachable (Some base_url))
             (op `GET))
     in
     let* () =
       case "with_base_url None, the operation's" (fun () ->
           Cloudflare.exchange
             (Cloudflare.Client.with_base_url unreachable None)
             (R.make ~base_url ~meth:`GET ~path:"/" ~response:R.Text ()))
     in
     Printf.printf "headers of the copy: %s\n%!"
       (String.concat ", "
          (List.map
             (fun (k, v) -> k ^ ": " ^ v)
             (Cloudflare.Client.headers
                (Cloudflare.Client.with_base_url unreachable None))));
     let* () =
       check "provider raises: run" (fun () ->
           Lwt.map ignore (Cloudflare.run client (op `GET)))
     in
     let* () =
       check "provider raises: exchange" (fun () ->
           Lwt.map ignore (Cloudflare.exchange client (op `GET)))
     in
     let* () =
       check "provider raises: upload" (fun () ->
           Lwt.map ignore
             (Cloudflare.upload ~length:3 client
                (Lwt_stream.of_list [ "abc" ])
                (op `PUT)))
     in
     let* () = pages_cases () in
     let* () = log_cases () in
     let* () = poll_cases () in
     let* () = stream_cases () in
     with_stream_cases ())
