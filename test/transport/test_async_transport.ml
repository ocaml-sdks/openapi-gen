module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f
let sent = ref []

(* A transport that answers every request itself, and notes its URL. *)
let fake =
  {
    Openapi_async_transport.start =
      (fun ?upload:_
        ?idempotent:_
        ?decode:_
        ?timeout:_
        ~on_head
        ~on_data
        ~on_done
        (r : R.http_request)
      ->
        sent := r.url :: !sent;
        on_head (200, [ ("content-type", "text/plain") ]);
        on_data "from the fake" (fun () -> on_done (Ok ()));
        ignore);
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

let show ?(cut = Fun.id) name d =
  Deferred.map
    (Monitor.try_with ~extract_exn:true (fun () -> d ()))
    ~f:(fun r ->
      Printf.printf "%s: %s\n%!" name
        (cut
           (match r with
           | Ok s -> "ok, " ^ s
           | Error (R.Error e) -> "error: " ^ Format.asprintf "%a" R.pp_error e
           | Error e -> raise e)))

let main () =
  let base_url = "http://127.0.0.1:1" in
  let own =
    Openapi_async.Client.make ~base_url ~retry:Openapi_async.no_retry
      ~transport:fake (R.Headers [])
  in
  let* () = show "own transport" (fun () -> Openapi_async.run own (op "/a")) in
  let* () =
    show "made from it" (fun () ->
        Openapi_async.run (Openapi_async.Client.with_ ~timeout:5. own) (op "/b"))
  in
  let* () =
    show "foreign, from it" (fun () ->
        Openapi_async.run
          (Openapi_async.Client.with_ ~base_url:"http://127.0.0.1:1/c"
             (Openapi_async.Client.foreign own))
          (op ""))
  in
  Printf.printf "the fake sent: %s\n" (String.concat ", " (List.rev !sent));
  let other =
    Openapi_async.Client.make ~base_url ~retry:Openapi_async.no_retry
      (R.Headers [])
  in
  let* () =
    show ~cut:brief "another client (the backend)" (fun () ->
        Openapi_async.run other (op "/d"))
  in
  let http =
    Httpc_async.create
      ~config:{ Httpc.Client.default_config with cleartext = No_cleartext }
      ()
  in
  let strict =
    Openapi_async.Client.make ~base_url ~retry:Openapi_async.no_retry
      ~transport:(Openapi_async_navette.transport http)
      (R.Headers [])
  in
  let* () =
    show "an httpc client of its own" (fun () ->
        Openapi_async.run strict (op "/e"))
  in
  Printf.printf "the fake sent: %d\n" (List.length !sent);
  return ()

let () =
  don't_wait_for
    (Deferred.map (main ()) ~f:(fun () -> Async_unix.Shutdown.shutdown 0));
  Core.never_returns (Async_unix.Scheduler.go ())
