module R = struct
  include Openapi_runtime
  include Openapi_runner
end

(* Shared test suite written ONCE over ANY Httpc.Client.S driver! *)
module Suite (C : Httpc.Client.S) = struct
  module Nav = Openapi_navette.Make_driver (C)

  module Api : R.API = struct
    include R.Env_api (struct
      let name = "TEST"
      let base_url = None
      let credentials = []
      let headers = []
    end)

    let pacing = R.Pacing.make ~max_concurrent:2 ()
  end

  module Run = Nav.Make (Api)

  let ( let* ) = C.Io.bind
  let return = C.Io.return

  let string_op path =
    R.make ~meth:`GET ~path ~response:(R.Json Jsont.string) ()

  let run_suite ~label ~base_url http =
    Printf.printf "== %s\n%!" label;
    let client =
      Run.Client.make ~base_url ~timeout:5.
        ~retry:{ Run.default_retry with initial_delay = 0.01; max_delay = 0.05 }
        http (R.Token "tok-ok")
    in
    (* 1. run + 503 retry *)
    let* v1 = Run.run client (string_op "/flaky") in
    Printf.printf "  flaky: %s\n%!" v1;

    (* 2. 404 huge error body truncated to 64 KiB via Body.to_string_prefix *)
    let* err_len =
      C.Io.catch
        (fun () ->
          let* _ = Run.run client (string_op "/big-error") in
          return (-1))
        (function
          | Run.Error (R.Unexpected { status = 404; body; _ }) ->
              return (String.length body)
          | e -> C.Io.fail e)
    in
    Printf.printf "  big-error prefix len=%d (capped=%b)\n%!" err_len
      (err_len = R.max_error_body);

    (* 3. Credentials provider with 401 refresh *)
    let token = ref "expired" in
    let provider ?rejected () =
      (match rejected with Some _ -> token := "fresh" | None -> ());
      return [ ("Authorization", "Bearer " ^ !token) ]
    in
    let auth_client = Run.Client.with_credentials client provider in
    let* v3 = Run.run auth_client (string_op "/needs-fresh") in
    Printf.printf "  auth-refresh: %s\n%!" v3;

    (* 4. exchange *)
    let* raw = Run.exchange client (string_op "/status-308") in
    Printf.printf "  exchange: %d %s\n%!" raw.status raw.body;

    (* 5. poll *)
    let* polled =
      Run.poll
        ~backoff:{ initial = 0.01; multiplier = 1.0; max_delay = 0.01 }
        client
        (fun s -> if s = "ready" then Some s else None)
        (string_op "/poll")
    in
    Printf.printf "  poll: %s\n%!" polled;

    (* 6. download + early close *)
    let* dl = Run.download client (string_op "/download") in
    let* first = dl.next () in
    dl.close ();
    let* after_close =
      C.Io.catch
        (fun () ->
          let* _ = dl.next () in
          return "ok")
        (function
          | Run.Error (R.Transport _) -> return "closed-err" | e -> C.Io.fail e)
    in
    Printf.printf "  download: %d first=%s after_close=%s\n%!" dl.status
      (Option.value first ~default:"none")
      after_close;

    (* 7. upload *)
    let pieces = ref [ "hello "; "navette" ] in
    let next_chunk () =
      match !pieces with
      | [] -> return None
      | x :: xs ->
          pieces := xs;
          return (Some x)
    in
    let up_op =
      R.make ~meth:`POST ~path:"/upload" ~response:(R.Json Jsont.string) ()
    in
    let* up_res =
      Run.upload ~content_type:"text/plain" ~length:13 client next_chunk up_op
    in
    Printf.printf "  upload: %s\n%!" up_res;

    (* 8. stream_with SSE *)
    let decoder () =
      let acc = ref [] in
      let s =
        R.Stream.sse ~stop:"[DONE]" (fun (ev : R.Sse.event) ->
            acc := ev.data :: !acc;
            Some ev.data)
      in
      { s with result = (fun () -> List.rev !acc) }
    in
    let seen = ref [] in
    let* items =
      Run.stream_with
        ~on_item:(fun x ->
          seen := x :: !seen;
          return ())
        client decoder (string_op "/sse")
    in
    Printf.printf "  sse: items=%s\n%!" (String.concat "," items);

    (* 9. Runner.run returns result *)
    let* res = Run.Runner.run client (string_op "/ok") in
    Printf.printf "  Runner.run: %s\n%!"
      (match res with Ok s -> "ok:" ^ s | Error _ -> "err");

    (* 10. stream_with ~deadline interrupts slow on_item callback *)
    let t0 = Unix.gettimeofday () in
    let* dl_res =
      C.Io.catch
        (fun () ->
          let* _ =
            Run.stream_with ~deadline:0.15
              ~on_item:(fun _ -> C.Io.sleep http 5.)
              client decoder (string_op "/sse")
          in
          return "ok")
        (function
          | Run.Error (R.Deadline _) -> return "deadline"
          | Run.Error e -> return (Format.asprintf "other:%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    let dt = Unix.gettimeofday () -. t0 in
    Printf.printf "  stream_with deadline mid-on_item: %s fast=%b\n%!" dl_res
      (dt < 1.0);

    (* 11. with_stream ~count_pauses:false vs true *)
    let short_client =
      Run.Client.with_ ~timeout:0.2 ~retry:Run.no_retry client
    in
    let* no_pause_res =
      Run.with_stream ~count_pauses:false short_client decoder
        (string_op "/sse-paused") (fun r ->
          let* a = r.next () in
          let* () = C.Io.sleep http 0.25 in
          let* b = r.next () in
          let* c = r.next () in
          return (a, b, c, r.result ()))
    in
    let _, _, _, items_np = no_pause_res in
    Printf.printf "  with_stream count_pauses=false: %s\n%!"
      (String.concat "," items_np);

    let* pause_res =
      C.Io.catch
        (fun () ->
          Run.with_stream ~count_pauses:true short_client decoder
            (string_op "/sse-paused") (fun r ->
              let* _ = r.next () in
              let* () = C.Io.sleep http 0.25 in
              let* _ = r.next () in
              return "ok"))
        (function
          | Run.Error (R.Transport _) -> return "timeout"
          | Run.Error e -> return (Format.asprintf "other:%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    Printf.printf "  with_stream count_pauses=true: %s\n%!" pause_res;

    (* 12. download counts pauses between reads *)
    let* dl_pause_res =
      C.Io.catch
        (fun () ->
          let* dl2 = Run.download short_client (string_op "/download-paused") in
          let* _ = dl2.next () in
          let* () = C.Io.sleep http 0.25 in
          let* _ = dl2.next () in
          dl2.close ();
          return "ok")
        (function
          | Run.Error (R.Transport _) -> return "timeout"
          | Run.Error e -> return (Format.asprintf "other:%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    Printf.printf "  download pause timeout: %s\n%!" dl_pause_res;

    (* 13. Client.foreign: to the operation's own URL, without the
       credentials, and without following a redirect. *)
    let put url =
      R.make ~meth:`PUT ~base_url:url ~path:""
        ~body:(R.Raw_body { content_type = "text/plain"; data = "file" })
        ~idempotent:true ~response:(R.Json Jsont.string) ()
    in
    let foreign = Run.Client.foreign client in
    let* sent = Run.run foreign (put (base_url ^ "/foreign")) in
    Printf.printf "  foreign: %s\n%!" sent;
    let* redirected =
      C.Io.catch
        (fun () ->
          let* _ = Run.run foreign (put (base_url ^ "/foreign-redirect")) in
          return "followed")
        (function
          | Run.Error (R.Redirected { status; _ }) ->
              return (Printf.sprintf "not followed (%d)" status)
          | Run.Error e -> return (Format.asprintf "other:%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    Printf.printf "  foreign, a redirect: %s\n%!" redirected;
    return ()

  (* Code written once over Openapi_runner.RUNNER: a client derived with
     another base URL, a single attempt to a closed port, and [Io.protect]
     after a result and after a failure. *)
  module Generic (G : Openapi_runner.RUNNER) = struct
    let ( let* ) = G.Io.bind

    let check ~base_url client =
      let finally_runs = ref 0 in
      let finally () = incr finally_runs in
      let* moved =
        G.Io.protect ~finally (fun () ->
            G.run (G.with_ ~base_url client) (string_op "/ok"))
      in
      Printf.printf "  RUNNER.with_ ~base_url: %s\n%!"
        (match moved with
        | Ok s -> "ok:" ^ s
        | Error e -> Format.asprintf "%a" R.pp_error e);
      let* single =
        G.run (G.with_ ~retry:R.Retry.none client) (string_op "/ok")
      in
      Printf.printf "  RUNNER.with_ ~retry:none, a closed port: %s\n%!"
        (match single with
        | Error (R.Not_sent _) -> "Not_sent"
        | Error e -> Format.asprintf "%a" R.pp_error e
        | Ok _ -> "ok?!");
      let* failed =
        G.Io.catch
          (fun () -> G.Io.protect ~finally (fun () -> G.Io.fail Exit))
          (function Exit -> G.Io.return "failed" | e -> G.Io.fail e)
      in
      Printf.printf "  Io.protect: %s, finally ran %d times\n%!" failed
        !finally_runs;
      (* The runner's clock and sleep, and the statuses of responses. *)
      let t0 = G.now () in
      let* () = G.sleep client 0.05 in
      let slept = G.now () -. t0 in
      let statuses = ref [] in
      let watched =
        G.with_ ~base_url
          ~on_response:(fun ~status ~headers:_ ->
            statuses := status :: !statuses)
          client
      in
      let* _ = G.run watched (string_op "/ok") in
      Printf.printf "  RUNNER.sleep 0.05: %b; on_response: %s\n%!"
        (slept >= 0.045 && slept < 1.)
        (String.concat ", " (List.rev_map string_of_int !statuses));
      G.Io.return ()
  end

  module Gen = Generic (Run.Runner)

  (* [Gen.check] with a client whose base URL is a closed port, its
     attempts counted. *)
  let generic ~base_url http =
    let attempts = ref 0 in
    let log = function R.Log.Request _ -> incr attempts | _ -> () in
    let closed =
      let s = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
      Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
      let port =
        match Unix.getsockname s with
        | Unix.ADDR_INET (_, p) -> p
        | _ -> assert false
      in
      Unix.close s;
      Printf.sprintf "http://127.0.0.1:%d" port
    in
    let client =
      Run.Client.make ~base_url:closed ~timeout:5.
        ~retry:{ Run.default_retry with initial_delay = 0.01; max_delay = 0.05 }
        ~log http (R.Token "tok-ok")
    in
    let* () = Gen.check ~base_url client in
    Printf.printf "  attempts: %d\n%!" !attempts;
    return ()

  (* A connection that does not open: [http] speaks HTTP/2 from the first
     byte, with a connect_timeout of 0.3 s, to a server that never answers.
     Past the connection's limit, the attempt's is not what ran out; past
     the attempt's own, it is. *)
  let connect_timeouts ~base_url http =
    let attempt timeout =
      let client =
        Run.Client.make ~base_url ~timeout ~retry:R.Retry.none http
          (R.Token "tok-ok")
      in
      C.Io.catch
        (fun () ->
          let* _ = Run.run client (string_op "/ok") in
          return "ok")
        (function
          | Run.Error e -> return (Format.asprintf "%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    let* past_connection = attempt 5. in
    Printf.printf "  connect_timeout 0.3 s, timeout 5 s: %s\n%!" past_connection;
    let* past_attempt = attempt 0.1 in
    Printf.printf "  connect_timeout 0.3 s, timeout 0.1 s: %s\n%!" past_attempt;
    return ()

  (* A GET on a closed client: no other attempt could send it, so it is
     not retried, whatever the retry policy. *)
  let closed_client ~base_url http =
    let attempts = ref 0 in
    let log = function R.Log.Request _ -> incr attempts | _ -> () in
    let client =
      Run.Client.make ~base_url ~timeout:5.
        ~retry:{ Run.default_retry with initial_delay = 0.01; max_delay = 0.05 }
        ~log http (R.Token "tok-ok")
    in
    let* r =
      C.Io.catch
        (fun () ->
          let* _ = Run.run client (string_op "/ok") in
          return "ok")
        (function
          | Run.Error e -> return (Format.asprintf "%a" R.pp_error e)
          | e -> C.Io.fail e)
    in
    Printf.printf "  a closed client: %s; attempts: %d\n%!" r !attempts;
    return ()
end

(* A port that takes connections, which nobody reads. *)
let silent_socket () =
  let s = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen s 16;
  match Unix.getsockname s with
  | Unix.ADDR_INET (_, p) -> (s, Printf.sprintf "http://127.0.0.1:%d" p)
  | _ -> assert false

let silent_config =
  {
    Httpc.Client.default_config with
    connect_timeout = 0.3;
    fail_fast = 0.;
    protocols = [ `Http2_cleartext ];
  }

(* Shared server handler parameterized over any Httpd.Server.S *)
module Server_handler (S : Httpd.Server.S) = struct
  let return = S.Io.return
  let ( let* ) = S.Io.bind

  let make ~sleep () =
    let flaky = ref 0 in
    let polls = ref 0 in
    fun (req : S.request) ->
      match req.target with
      | "/ok" ->
          return
            (S.response
               ~headers:[ ("Content-Type", "application/json") ]
               200 (S.String {|"hello"|}))
      | "/flaky" ->
          incr flaky;
          if !flaky = 1 then
            return
              (S.response
                 ~headers:[ ("Retry-After", "0") ]
                 503 (S.String "busy"))
          else
            return
              (S.response
                 ~headers:[ ("Content-Type", "application/json") ]
                 200 (S.String {|"recovered"|}))
      | "/big-error" ->
          return
            (S.response
               ~headers:[ ("Content-Type", "text/plain") ]
               404
               (S.String (String.make 150_000 'E')))
      | "/needs-fresh" ->
          if
            Navette_kit.Headers.get req.headers "authorization"
            = Some "Bearer fresh"
          then
            return
              (S.response
                 ~headers:[ ("Content-Type", "application/json") ]
                 200 (S.String {|"refreshed"|}))
          else
            return
              (S.response
                 ~headers:[ ("Content-Type", "text/plain") ]
                 401 (S.String "expired"))
      | "/status-308" -> return (S.response 308 (S.String "resume"))
      | "/foreign" ->
          let* b = S.Body.to_string req.body in
          let auth =
            match Navette_kit.Headers.get req.headers "authorization" with
            | Some _ -> "with credentials"
            | None -> "without credentials"
          in
          return
            (S.response
               ~headers:[ ("Content-Type", "application/json") ]
               200
               (S.String
                  (Printf.sprintf "%S"
                     (Printf.sprintf "%s, %s"
                        (match b with Ok s -> s | Error _ -> "?")
                        auth))))
      | "/foreign-redirect" ->
          return (S.response ~headers:[ ("Location", "/foreign") ] 307 S.Empty)
      | "/poll" ->
          incr polls;
          let s = if !polls >= 2 then {|"ready"|} else {|"pending"|} in
          return
            (S.response
               ~headers:[ ("Content-Type", "application/json") ]
               200 (S.String s))
      | "/download" ->
          let n = ref 0 in
          let next () =
            incr n;
            if !n <= 5 then return (Some (Printf.sprintf "part-%d" !n))
            else return None
          in
          return
            (S.response
               ~headers:[ ("Content-Type", "application/octet-stream") ]
               200 (S.stream next))
      | "/upload" -> (
          let* b = S.Body.to_string req.body in
          match b with
          | Ok s ->
              return
                (S.response
                   ~headers:[ ("Content-Type", "application/json") ]
                   200
                   (S.String (Printf.sprintf "%S" ("got:" ^ s))))
          | Error _ -> return (S.response 500 (S.String "err")))
      | "/sse" ->
          let body =
            Navette_kit.Sse.encode "one"
            ^ Navette_kit.Sse.encode "two"
            ^ Navette_kit.Sse.encode "[DONE]"
          in
          return
            (S.response
               ~headers:[ ("Content-Type", "text/event-stream") ]
               200 (S.String body))
      | "/sse-paused" ->
          let step = ref 0 in
          let next () =
            incr step;
            match !step with
            | 1 -> return (Some (Navette_kit.Sse.encode "one"))
            | 2 ->
                let* () = sleep 0.30 in
                return
                  (Some
                     (Navette_kit.Sse.encode "two"
                     ^ Navette_kit.Sse.encode "[DONE]"))
            | _ -> return None
          in
          return
            (S.response
               ~headers:[ ("Content-Type", "text/event-stream") ]
               200 (S.stream next))
      | "/download-paused" ->
          let step = ref 0 in
          let next () =
            incr step;
            match !step with
            | 1 -> return (Some "part-1")
            | 2 ->
                let* () = sleep 0.30 in
                return (Some "part-2")
            | _ -> return None
          in
          return
            (S.response
               ~headers:[ ("Content-Type", "application/octet-stream") ]
               200 (S.stream next))
      | _ -> return (S.response 404 (S.String "nope"))
end

module Eio_suite = Suite (Httpc_eio)
module Eio_srv = Server_handler (Httpd_eio)
module Lwt_suite = Suite (Httpc_lwt)
module Lwt_srv = Server_handler (Httpd_lwt)
module Async_suite = Suite (Httpc_async)
module Async_srv = Server_handler (Httpd_async)

let run_eio () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let clock = Eio.Stdenv.clock env in
  let server =
    Httpd_eio.create ~sw ~clock (Eio_srv.make ~sleep:(Eio.Time.sleep clock) ())
  in
  let sock =
    Eio.Net.listen ~sw ~backlog:16 ~reuse_addr:true net
      (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0))
  in
  let port =
    match Eio.Net.listening_addr sock with
    | `Tcp (_, p) -> p
    | _ -> assert false
  in
  let done_, set_done = Eio.Promise.create () in
  Eio.Fiber.fork ~sw (fun () ->
      Httpd_eio.listen server sock;
      Eio.Promise.resolve set_done ());
  let http = Httpc_eio.create ~sw ~net ~clock () in
  Eio_suite.run_suite ~label:"navette-eio"
    ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
    http;
  Eio_suite.generic ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port) http;
  (* [Io.protect]'s [finally] when the fibre is cancelled. *)
  (let finished = ref false in
   Eio.Fiber.first
     (fun () ->
       Eio_suite.Run.Runner.Io.protect
         ~finally:(fun () -> finished := true)
         (fun () -> Eio.Fiber.await_cancel ()))
     (fun () -> Eio.Fiber.yield ());
   Printf.printf "  Io.protect, cancelled: finally ran %b\n%!" !finished);
  Httpc_eio.close http;
  Eio_suite.closed_client
    ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
    http;
  let silent, silent_url = silent_socket () in
  let http = Httpc_eio.create ~sw ~net ~clock ~config:silent_config () in
  Eio_suite.connect_timeouts ~base_url:silent_url http;
  Httpc_eio.close http;
  Unix.close silent;
  Httpd_eio.close server;
  Eio.Promise.await done_

let run_lwt () =
  Lwt_main.run
    (let ( let* ) = Lwt.bind in
     let server = Httpd_lwt.create (Lwt_srv.make ~sleep:Lwt_unix.sleep ()) in
     let sock = Lwt_unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
     Lwt_unix.setsockopt sock Unix.SO_REUSEADDR true;
     let* () =
       Lwt_unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0))
     in
     Lwt_unix.listen sock 16;
     let port =
       match Lwt_unix.getsockname sock with
       | Unix.ADDR_INET (_, p) -> p
       | _ -> assert false
     in
     let listening = Httpd_lwt.listen server sock in
     let http = Httpc_lwt.create () in
     let* () =
       Lwt_suite.run_suite ~label:"navette-lwt"
         ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
         http
     in
     let* () =
       Lwt_suite.generic
         ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
         http
     in
     (* [Io.protect]'s [finally] when the promise is cancelled. *)
     let finished = ref false in
     let p =
       Lwt_suite.Run.Runner.Io.protect
         ~finally:(fun () -> finished := true)
         (fun () -> fst (Lwt.task ()))
     in
     Lwt.cancel p;
     Printf.printf "  Io.protect, cancelled: finally ran %b\n%!" !finished;
     Httpc_lwt.close http;
     let* () =
       Lwt_suite.closed_client
         ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
         http
     in
     let silent, silent_url = silent_socket () in
     let http = Httpc_lwt.create ~config:silent_config () in
     let* () = Lwt_suite.connect_timeouts ~base_url:silent_url http in
     Httpc_lwt.close http;
     Unix.close silent;
     Httpd_lwt.close server;
     let* () = listening in
     Lwt_unix.close sock)

let run_async () =
  let module Deferred = Async_kernel.Deferred in
  let module Socket = Async_unix.Unix.Socket in
  let ( let* ) d f = Deferred.bind d ~f in
  let sleep d = Async_kernel.Clock_ns.after (Core.Time_ns.Span.of_sec d) in
  Async_unix.Thread_safe.block_on_async_exn (fun () ->
      let server = Httpd_async.create (Async_srv.make ~sleep ()) in
      let sock =
        Socket.create Socket.Type.tcp |> fun s ->
        Socket.bind_inet s
          (Socket.Address.Inet.create Async_unix.Unix.Inet_addr.localhost
             ~port:0)
        |> Socket.listen ~backlog:16
      in
      let port = Socket.Address.Inet.port (Socket.getsockname sock) in
      let listening = Httpd_async.listen server sock in
      let http = Httpc_async.create () in
      let* () =
        Async_suite.run_suite ~label:"navette-async"
          ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
          http
      in
      let* () =
        Async_suite.generic
          ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
          http
      in
      Httpc_async.close http;
      let* () =
        Async_suite.closed_client
          ~base_url:(Printf.sprintf "http://127.0.0.1:%d" port)
          http
      in
      let silent, silent_url = silent_socket () in
      let http = Httpc_async.create ~config:silent_config () in
      let* () = Async_suite.connect_timeouts ~base_url:silent_url http in
      Httpc_async.close http;
      Unix.close silent;
      Httpd_async.close server;
      let* () = listening in
      Async_unix.Fd.close (Socket.fd sock))

let () =
  run_eio ();
  run_lwt ();
  run_async ()
