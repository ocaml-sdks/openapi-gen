module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let ( let* ) = Lwt.bind
let sent = ref []

(* A transport that answers every request itself, and notes its URL. *)
let fake =
  {
    Openapi_lwt_transport.send =
      (fun ?idempotent:_ ?decode:_ ?timeout:_ (r : R.http_request) ->
        sent := r.url :: !sent;
        Lwt.return
          (Ok
             {
               Openapi_lwt_transport.status = 200;
               headers = [ ("content-type", "text/plain") ];
               body = "from the fake";
             }));
    send_stream =
      (fun ?idempotent:_ ?timeout:_ ?body:_ _ ->
        Lwt.return (Error "no streams"));
    times_attempts = false;
  }

let op path = R.make ~meth:`GET ~path ~response:R.Text ()

(* The error up to "not sent": what follows is the system's, which differs
   (refused, or a timeout on Windows). *)
let brief s =
  let key = "not sent" in
  let n = String.length key in
  let rec find i =
    if i + n > String.length s then s
    else if String.sub s i n = key then String.sub s 0 (i + n)
    else find (i + 1)
  in
  find 0

let show ?(cut = Fun.id) name p =
  let* r =
    Lwt.catch
      (fun () -> Lwt.map (fun s -> "ok, " ^ s) p)
      (function
        | R.Error e -> Lwt.return ("error: " ^ Format.asprintf "%a" R.pp_error e)
        | e -> Lwt.fail e)
  in
  Printf.printf "%s: %s\n%!" name (cut r);
  Lwt.return ()

let main () =
  let base_url = "http://127.0.0.1:1" in
  let own =
    Openapi_lwt.Client.make ~base_url ~retry:Openapi_lwt.no_retry
      ~transport:fake (R.Headers [])
  in
  let* () = show "own transport" (Openapi_lwt.run own (op "/a")) in
  let* () =
    show "made from it"
      (Openapi_lwt.run (Openapi_lwt.Client.with_ ~timeout:5. own) (op "/b"))
  in
  let* () =
    show "foreign, from it"
      (Openapi_lwt.run
         (Openapi_lwt.Client.with_ ~base_url:"http://127.0.0.1:1/c"
            (Openapi_lwt.Client.foreign own))
         (op ""))
  in
  Printf.printf "the fake sent: %s\n" (String.concat ", " (List.rev !sent));
  let other =
    Openapi_lwt.Client.make ~base_url ~retry:Openapi_lwt.no_retry (R.Headers [])
  in
  let* () =
    show ~cut:brief "another client (the backend)"
      (Openapi_lwt.run other (op "/d"))
  in
  (* An httpc client of its own: no plain http at all. *)
  let http =
    Httpc_lwt.create
      ~config:{ Httpc.Client.default_config with cleartext = No_cleartext }
      ()
  in
  let strict =
    Openapi_lwt.Client.make ~base_url ~retry:Openapi_lwt.no_retry
      ~transport:(Openapi_lwt_navette.transport http)
      (R.Headers [])
  in
  let* () =
    show "an httpc client of its own" (Openapi_lwt.run strict (op "/e"))
  in
  Printf.printf "the fake sent: %d\n" (List.length !sent);
  Lwt.return ()

let () = Lwt_main.run (main ())
