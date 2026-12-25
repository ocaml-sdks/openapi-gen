module R = struct
  include Openapi_runtime
  include Openapi_runner
end

module Run = Openapi_lwt.Make (R.Default_api)

let ( let* ) = Lwt.bind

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
  Httpc_lwt.create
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
let case ?(upload = false) name http ~base_url ~timeout op =
  Openapi_lwt_navette.set_client http;
  let client =
    Run.Client.make ~base_url ~timeout ~retry:R.Retry.none (R.Token "t")
  in
  let* r =
    Lwt.catch
      (fun () ->
        let* _ =
          if upload then
            Run.upload ~content_type:"text/plain" client
              (Lwt_stream.of_list [ "hello" ])
              op
          else Run.run client op
        in
        Lwt.return "a response")
      (function
        | R.Error e -> Lwt.return (Format.asprintf "%a" R.pp_error e)
        | e -> Lwt.fail e)
  in
  Printf.printf "%-45s %s\n%!" name r;
  Httpc_lwt.close http;
  Lwt.return ()

let () =
  let silent, base_url = silent_socket () in
  Lwt_main.run
    (let* () =
       case "connect_timeout 0.3 s, timeout 5 s" (h2c 0.3) ~base_url ~timeout:5.
         get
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
       case ~upload:true "connect_timeout 10 s, timeout 0.2 s, upload" (h2c 10.)
         ~base_url ~timeout:0.2 post
     in
     case "HTTP/1.1, sent, timeout 0.2 s" (Httpc_lwt.create ()) ~base_url
       ~timeout:0.2 get);
  Unix.close silent
