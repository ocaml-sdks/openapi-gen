(* openapi-eio's stream_with against the local server (see dune): streams,
   cancellation and deadlines. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let base_url = Reuse_server.start ~expected:Sys.argv.(1) ()

let n_codec =
  Jsont.Object.(map Fun.id |> mem "n" Jsont.int ~enc:Fun.id |> finish)

let stream_op path = R.make ~meth:`GET ~path ~response:(R.Json n_codec) ()
let summed d () = R.Stream.fold ( + ) 0 (d ())
let sse () = R.Stream.sse_json ~stop:"[DONE]" n_codec
let sum (s, stopped) = Printf.sprintf "sum %d, stopped %b" s stopped

let stream_case name f =
  let seen = ref [] in
  match f (fun n -> seen := n :: !seen) with
  | r ->
      let items =
        if !seen = [] then "none"
        else String.concat " " (List.rev_map string_of_int !seen)
      in
      Printf.printf "%-50s items %s, %s\n%!" name items r
  | exception R.Error (R.Unexpected { status; _ }) ->
      Printf.printf "%-50s Unexpected, status %d\n%!" name status
  | exception R.Error (R.Status { status; _ }) ->
      Printf.printf "%-50s Status %d\n%!" name status
  | exception Failure m -> Printf.printf "%-50s Failure %s\n%!" name m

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

let () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let clock = Eio.Stdenv.clock env in
  let conn = Openapi_eio.make ~sw ~net:(Eio.Stdenv.net env) ~clock () in
  let c = Openapi_eio.Client.make ~base_url (R.Token "unused") conn in
  (let c =
     Openapi_eio.Client.make ~base_url ~log:log_body (R.Token "unused") conn
   in
   ignore (Openapi_eio.run c (pages "/pages/end"));
   ignore (Openapi_eio.exchange c form_op);
   print_log_seen ());
  let sleep = Eio.Time.sleep clock in
  stream_case "stream, events up to [DONE]" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item c (summed sse)
           (stream_op "/stream/sse")));
  stream_case "stream, a whole answer (~whole)" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item
           ~whole:(fun n -> (n, false))
           c (summed sse)
           (stream_op "/stream/whole")));
  stream_case "stream, events, with ~whole" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item
           ~whole:(fun n -> (n, false))
           c (summed sse) (stream_op "/stream/sse")));
  stream_case "stream, JSON Lines" (fun on_item ->
      let s, () =
        Openapi_eio.stream_with ~on_item c
          (summed (fun () -> R.Stream.json_lines n_codec))
          (stream_op "/stream/lines")
      in
      Printf.sprintf "sum %d" s);
  stream_case "stream, data that does not decode" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item c (summed sse)
           (stream_op "/stream/bad")));
  stream_case "stream, a 404" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item c (summed sse)
           (stream_op "/stream/no")));
  stream_case "stream, on_item fails" (fun _ ->
      sum
        (Openapi_eio.stream_with
           ~on_item:(fun _ -> failwith "on_item")
           c (summed sse) (stream_op "/stream/sse")));
  stream_case "stream of a derived client" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~on_item
           (Openapi_eio.Client.with_ ~timeout:5. c)
           (summed sse) (stream_op "/stream/sse")));
  let ask path =
    (Openapi_eio.exchange c (R.make ~meth:`GET ~path ~response:R.Text ())).body
  in
  (* Whether the server saw the connection closed, within 1 s. *)
  let closed name =
    sleep 0.5;
    let gone = ask ("/gone/" ^ name) in
    match String.split_on_char ' ' gone with
    | [ "closed,"; "at"; "event"; i ] when int_of_string i <= 10 ->
        "the connection closed"
    | _ -> gone
  in
  (* Cancelling the fiber closes the connection, also while on_item waits. *)
  let cancelled name ~wait =
    let r =
      Eio.Fiber.first
        (fun () ->
          ignore
            (Openapi_eio.stream_with c
               ~on_item:(fun _ -> if wait then sleep 10.)
               (summed sse)
               (stream_op ("/slow/" ^ name)));
          "not cancelled?!")
        (fun () ->
          sleep 0.35;
          "cancelled")
    in
    Printf.printf "%-50s %s, %s\n%!"
      ("stream_with, cancelled" ^ if wait then ", on_item waiting" else "")
      r (closed name)
  in
  cancelled "eio-1" ~wait:false;
  cancelled "eio-2" ~wait:true;
  let outcome f =
    match f () with
    | _ -> "succeeded?!"
    | exception R.Error (R.Deadline _) -> "Deadline"
  in
  (* A deadline of 0.35 s: the call fails with Deadline, no item comes after
     it, and the server sees the connection closed. *)
  let deadline label name on_item =
    let over = ref false and late = ref 0 in
    let r =
      outcome (fun () ->
          Openapi_eio.stream_with ~deadline:0.35 c
            ~on_item:(fun i ->
              if !over then incr late;
              on_item i)
            (summed sse)
            (stream_op ("/slow/" ^ name)))
    in
    over := true;
    Printf.printf "%-50s %s, %s, %s\n%!"
      ("stream_with ~deadline, " ^ label)
      r
      (if !late = 0 then "no item after it" else "items after it?!")
      (closed name)
  in
  deadline "during the body" "eio-d1" ignore;
  deadline "on_item waiting" "eio-d2" (fun _ -> sleep 10.);
  let r =
    outcome (fun () ->
        Openapi_eio.stream_with ~deadline:0.35 c (summed sse)
          (stream_op "/late/eio-d4"))
  in
  Printf.printf "%-50s %s, requests: %s\n%!"
    "stream_with ~deadline, before the headers" r (ask "/hits/eio-d4");
  let r =
    outcome (fun () ->
        Openapi_eio.download ~deadline:0.35 c (stream_op "/slow/eio-d5")
          (fun d -> ignore (Eio.Flow.read_all d.body)))
  in
  Printf.printf "%-50s %s\n%!" "download ~deadline, its body" r;
  stream_case "stream_with ~deadline, ended in time" (fun on_item ->
      sum
        (Openapi_eio.stream_with ~deadline:5. ~on_item c (summed sse)
           (stream_op "/stream/sse")));
  (* with_stream and verdict, as in test_lwt_curl. *)
  let error_name = function
    | R.Error (R.Deadline _) -> "Deadline"
    | R.Error (R.Unexpected _) -> "Unexpected"
    | R.Error (R.Status { status; _ }) -> Printf.sprintf "Status %d" status
    | R.Error (R.Transport _) -> "Transport"
    | Invalid_argument _ -> "Invalid_argument"
    | e -> Printexc.to_string e
  in
  let quick = R.Retry.make ~initial_delay:0.01 ~max_delay:0.01 () in
  let line name s = Printf.printf "%-50s %s\n%!" name s in
  let try_ f =
    try f () with Eio.Cancel.Cancelled _ as e -> raise e | e -> error_name e
  in
  let all (r : _ Openapi_eio.reader) =
    let rec go acc =
      match r.next () with
      | Some n -> go (n :: acc)
      | None ->
          let again = r.next () in
          Printf.sprintf "items %s, then %s, stopped %b"
            (String.concat " " (List.rev_map string_of_int acc))
            (if again = None then "None again" else "an item?!")
            (r.result ())
    in
    go []
  in
  line "with_stream, read to the end"
    (try_ (fun () ->
         Openapi_eio.with_stream c sse (stream_op "/stream/sse") all));
  line "with_stream, a whole answer (~whole)"
    (try_ (fun () ->
         Openapi_eio.with_stream
           ~whole:(fun n -> n)
           c
           (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
           (stream_op "/stream/whole")
           (fun r ->
             let i = r.next () in
             Printf.sprintf "%s, result %d"
               (if i = None then "no item" else "an item?!")
               (r.result ()))));
  line "with_stream, result before the end"
    (try_ (fun () ->
         Openapi_eio.with_stream c sse (stream_op "/stream/sse") (fun r ->
             ignore (r.result ());
             "a result?!")));
  let s =
    try_ (fun () ->
        Openapi_eio.with_stream c sse (stream_op "/slow/eio-w1") (fun r ->
            ignore (r.next ());
            ignore (r.next ());
            "stopped after two items"))
  in
  line "with_stream, stopping early" (s ^ ", " ^ closed "eio-w1");
  line "with_stream, a failure after the first item"
    (try_ (fun () ->
         Openapi_eio.with_stream c sse (stream_op "/flakylate/eio-w2") (fun r ->
             let first = r.next () in
             let e1 =
               try_ (fun () ->
                   ignore (r.next ());
                   "an item?!")
             in
             let e2 =
               try_ (fun () ->
                   ignore (r.next ());
                   "an item?!")
             in
             Printf.sprintf "item %s, then %s, then %s"
               (match first with Some n -> string_of_int n | None -> "none")
               e1 e2)));
  line "with_stream ~deadline, during the body"
    (try_ (fun () ->
         Openapi_eio.with_stream ~deadline:0.35 c sse (stream_op "/slow/eio-w3")
           (fun r ->
             let rec go () =
               match r.next () with Some _ -> go () | None -> "ended?!"
             in
             go ())));
  let unexpected e v =
    match e with
    | R.Unexpected _ -> R.Retry.Retry { delay = None; safe = true }
    | _ -> v
  in
  let retried name path ?verdict ?(meth = `GET) () =
    let op = R.make ~meth ~path ~response:(R.Json n_codec) () in
    let r =
      try_ (fun () ->
          Openapi_eio.with_stream
            (Openapi_eio.Client.with_ ~retry:quick ?verdict c)
            sse op all)
    in
    line name
      (Printf.sprintf "%s, requests: %s" r
         (ask ("/hits/" ^ Filename.basename path)))
  in
  retried "with_stream, fails before the first item" "/flaky/eio-r1-2" ();
  retried "  with a verdict that retries it" "/flaky/eio-r2-2"
    ~verdict:unexpected ();
  retried "with_stream, a 503 to a POST" "/flaky503/eio-r3-1" ~meth:`POST ();
  retried "  with a verdict that retries it" "/flaky503/eio-r4-1" ~meth:`POST
    ~verdict:(fun e v ->
      match (e, v) with
      | R.Status { status = 503; _ }, R.Retry.Retry r ->
          R.Retry.Retry { r with safe = true }
      | _ -> v)
    ();
  retried "with_stream, fails after the first item" "/flakylate/eio-r5"
    ~verdict:unexpected ();
  let r =
    try_ (fun () ->
        let s, _ =
          Openapi_eio.stream_with
            (Openapi_eio.Client.with_ ~retry:quick ~verdict:unexpected c)
            (summed sse)
            (stream_op "/flaky/eio-r6-1")
        in
        Printf.sprintf "sum %d" s)
  in
  line "stream_with, fails before the first item, retried"
    (Printf.sprintf "%s, requests: %s" r (ask "/hits/eio-r6-1"));
  let r =
    try_ (fun () ->
        ignore
          (Openapi_eio.run
             (Openapi_eio.Client.with_ ~retry:quick
                ~verdict:(fun _ _ -> R.Retry.Fail)
                c)
             (R.make ~meth:`GET ~path:"/flaky503/eio-r7-1" ~response:R.Text ()));
        "succeeded?!")
  in
  line "run, a 503 to a GET, a verdict that fails it"
    (Printf.sprintf "%s, requests: %s" r (ask "/hits/eio-r7-1"));
  (* [f] done while a [next] waits, in a fiber that [Fiber.first]
     cancels: the connection is closed. *)
  let s =
    Openapi_eio.with_stream c sse (stream_op "/slow/eio-w4") (fun r ->
        Eio.Fiber.first
          (fun () ->
            let rec go () =
              match r.next () with Some _ -> go () | None -> "ended?!"
            in
            go ())
          (fun () ->
            sleep 0.35;
            "returned"))
  in
  line "with_stream, f done while next waits" (s ^ ", " ^ closed "eio-w4");
  (* [f] done while a [next] waits in a fiber outside it, which it does
     not cancel: that [next] gives None, and the connection is closed. *)
  let started = Unix.gettimeofday () in
  let late =
    Eio.Switch.run (fun sw ->
        let late, set = Eio.Promise.create () in
        let s =
          Openapi_eio.with_stream c sse (stream_op "/pause/eio-w5") (fun r ->
              ignore (r.next ());
              Eio.Fiber.fork ~sw (fun () ->
                  Eio.Promise.resolve set
                    (match r.next () with
                    | Some _ -> "an item?!"
                    | None -> "None"
                    | exception e -> Printexc.to_string e));
              sleep 0.1;
              "returned")
        in
        s ^ ", the waiting next: " ^ Eio.Promise.await late)
  in
  let took = Unix.gettimeofday () -. started in
  (* The server sees the connection closed at its first write after the pause. *)
  sleep 1.5;
  line "with_stream, f done while next waits outside it"
    (Printf.sprintf "%s%s, %s" late
       (if took < 1. then "" else " after the pause?!")
       (closed "eio-w5"));
  line "with_stream ~timeout:0.3, 0.6 s between two items"
    (try_ (fun () ->
         Openapi_eio.with_stream (Openapi_eio.Client.with_ ~timeout:0.3 c)
           sse (stream_op "/slow/eio-p1") (fun r ->
             let a = r.next () in
             sleep 0.6;
             let b = r.next () in
             Printf.sprintf "items %s"
               (String.concat " "
                  (List.map
                     (function Some n -> string_of_int n | None -> "none")
                     [ a; b ])))));
  line "  with ~count_pauses:true"
    (try_ (fun () ->
         Openapi_eio.with_stream ~count_pauses:true
           (Openapi_eio.Client.with_ ~timeout:0.3 c)
           sse (stream_op "/slow/eio-p2") (fun r ->
             ignore (r.next ());
             sleep 0.6;
             match r.next () with
             | Some n -> Printf.sprintf "item %d?!" n
             | None -> "none?!")));
  line "  with ~count_pauses:true, without pauses"
    (try_ (fun () ->
         Openapi_eio.with_stream ~count_pauses:true
           (Openapi_eio.Client.with_ ~timeout:0.3 c)
           sse (stream_op "/stream/sse") all));
  line "  with ~count_pauses:true, 0.5 s of items read as they come"
    (try_ (fun () ->
         Openapi_eio.with_stream ~count_pauses:true
           (Openapi_eio.Client.with_ ~timeout:0.3 c)
           sse (stream_op "/slow/eio-p3") (fun r ->
             let rec go acc k =
               if k = 0 then
                 Printf.sprintf "items %s" (String.concat " " (List.rev acc))
               else
                 match r.next () with
                 | Some n -> go (string_of_int n :: acc) (k - 1)
                 | None -> go acc 0
             in
             go [] 5)));
  line "stream_with ~timeout:0.3 ~count_pauses:true, an on_item of 0.6 s"
    (try_ (fun () ->
         let s, _ =
           Openapi_eio.stream_with ~count_pauses:true
             ~on_item:(fun _ -> sleep 0.6)
             (Openapi_eio.Client.with_ ~timeout:0.3 c)
             (summed sse) (stream_op "/stream/sse")
         in
         Printf.sprintf "sum %d?!" s));
  line "stream_with ~timeout:0.3, an on_item of 0.6 s"
    (try_ (fun () ->
         let s, _ =
           Openapi_eio.stream_with
             ~on_item:(fun _ -> sleep 0.6)
             (Openapi_eio.Client.with_ ~timeout:0.3 c)
             (summed sse) (stream_op "/stream/sse")
         in
         Printf.sprintf "sum %d" s));
  line "with_stream ~timeout:0.3 ~whole, a body held 1 s"
    (try_ (fun () ->
         Openapi_eio.with_stream
           ~whole:(fun n -> n)
           (Openapi_eio.Client.with_ ~timeout:0.3 c)
           (fun () -> R.Stream.map (fun _ -> 0) (sse ()))
           (stream_op "/holdwhole/eio")
           (fun r ->
             ignore (r.next ());
             Printf.sprintf "result %d?!" (r.result ()))));
  let stalled name path ?deadline ?timeout ?verdict () =
    let r =
      try_ (fun () ->
          Openapi_eio.with_stream ?deadline
            (Openapi_eio.Client.with_ ~retry:quick ?timeout ?verdict c)
            sse (stream_op path) all)
    in
    line name
      (Printf.sprintf "%s, requests: %s" r
         (ask ("/hits/" ^ Filename.basename path)))
  in
  stalled "with_stream ~deadline, before the first item" "/stall/eio-s1"
    ~deadline:0.35 ();
  stalled "with_stream ~timeout, before the first item" "/stall/eio-s2"
    ~timeout:0.3 ();
  stalled "  with a verdict that retries it" "/stall/eio-s3" ~timeout:0.3
    ~verdict:(fun e v ->
      match e with
      | R.Transport _ -> R.Retry.Retry { delay = None; safe = true }
      | _ -> v)
    ();
  let r =
    Eio.Fiber.first
      (fun () ->
        ignore (Openapi_eio.with_stream c sse (stream_op "/stall/eio-s4") all);
        "not cancelled?!")
      (fun () ->
        sleep 0.35;
        "cancelled")
  in
  sleep 1.;
  line "with_stream, cancelled before the first item"
    (r ^ ", " ^ closed "eio-s4");
  line "with_stream of a derived client"
    (try_ (fun () ->
         Openapi_eio.with_stream
           (Openapi_eio.Client.with_ ~timeout:5. c)
           sse (stream_op "/stream/sse") all));
  (* [Io.protect]'s [finally] runs when the fibre is cancelled. *)
  let finished = ref false in
  let r =
    Eio.Fiber.first
      (fun () ->
        Openapi_eio.Runner.Io.protect
          ~finally:(fun () -> finished := true)
          (fun () -> Eio.Fiber.await_cancel ()))
      (fun () ->
        Eio.Fiber.yield ();
        "cancelled")
  in
  line "Io.protect, cancelled"
    (Printf.sprintf "%s, finally done %b" r !finished)
