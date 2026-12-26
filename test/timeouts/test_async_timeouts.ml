module R = struct
  include Openapi_runtime
  include Openapi_runner
end

module Run = Openapi_async.Make (R.Default_api)
open Async_kernel

let ( let* ) d f = Deferred.bind d ~f

(* A port that takes connections, which nobody reads. *)
let silent_socket () =
  let s = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen s 16;
  match Unix.getsockname s with
  | Unix.ADDR_INET (_, p) -> (s, Printf.sprintf "http://127.0.0.1:%d" p)
  | _ -> assert false

(* HTTP/2 without TLS: the connection is ready once the server's SETTINGS
   come, which they never do, so no request goes out. *)
let h2c connect_timeout =
  Httpc_async.create
    ~config:
      {
        Httpc.Client.default_config with
        connect_timeout;
        fail_fast = 0.;
        protocols = [ `Http2_cleartext ];
      }
    ()

let get = R.make ~meth:`GET ~path:"/" ~response:R.Text ()
let post = R.make ~meth:`POST ~path:"/" ~response:R.Text ()

(* [upload]: the body is streamed, and the runner times it while it
   progresses, but the wait for a connection is the attempt's [timeout]. *)
let case ?(upload = false) ?(retry = R.Retry.none) ?(attempts = ref 0) name http
    ~base_url ~timeout op =
  Openapi_async_navette.set_client http;
  let client =
    Run.Client.make ~base_url ~timeout ~retry
      ~log:(function R.Log.Request _ -> incr attempts | _ -> ())
      (R.Token "t")
  in
  let* r =
    Deferred.map
      (Monitor.try_with ~extract_exn:true (fun () ->
           if upload then
             Run.upload ~content_type:"text/plain" client
               (Pipe.of_list [ "hello" ]) op
           else Run.run client op))
      ~f:(function
        | Ok _ -> "a response"
        | Error (R.Error e) -> Format.asprintf "%a" R.pp_error e
        | Error e -> raise e)
  in
  Printf.printf "%-45s %s\n%!" name r;
  Httpc_async.close http;
  return ()

let () =
  let silent, base_url = silent_socket () in
  Async_unix.Thread_safe.block_on_async_exn (fun () ->
      let* () =
        case "connect_timeout 0.3 s, timeout 5 s" (h2c 0.3) ~base_url
          ~timeout:5. get
      in
      let* () =
        case "connect_timeout 10 s, timeout 0.2 s" (h2c 10.) ~base_url
          ~timeout:0.2 get
      in
      let* () =
        case "connect_timeout 10 s, timeout 0.2 s, POST" (h2c 10.) ~base_url
          ~timeout:0.2 post
      in
      let* () =
        case ~upload:true "connect_timeout 10 s, timeout 0.2 s, upload"
          (h2c 10.) ~base_url ~timeout:0.2 post
      in
      let* () =
        case "HTTP/1.1, sent, timeout 0.2 s" (Httpc_async.create ()) ~base_url
          ~timeout:0.2 get
      in
      (* A closed client: no retry, whatever the policy. *)
      let closed = Httpc_async.create () in
      Httpc_async.close closed;
      let attempts = ref 0 in
      let* () =
        case ~attempts
          ~retry:{ R.Retry.default with initial_delay = 0.01; max_delay = 0.05 }
          "a closed client, GET" closed ~base_url ~timeout:5. get
      in
      Printf.printf "  attempts: %d\n%!" !attempts;
      return ());
  Unix.close silent
