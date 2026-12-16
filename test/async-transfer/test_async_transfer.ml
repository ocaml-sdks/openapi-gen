(* openapi-async over a fake transfer, which fails as each case says: a
   request that was not sent ([`Not_sent]) is retried whatever its
   method; after another failure, only an idempotent request is. *)

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let client =
  Openapi_async.Client.with_
    ~retry:
      {
        Openapi_async.default_retry with
        initial_delay = 0.01;
        max_delay = 0.01;
      }
    (Openapi_async.Client.make ~base_url:"https://example.test"
       (R.Token "unused"))

let case name meth script =
  let op = R.make ~meth ~path:("/" ^ script) ~response:R.Text () in
  Deferred.map
    (Monitor.try_with ~extract_exn:true (fun () -> Openapi_async.run client op))
    ~f:(function
      | Ok body -> Printf.printf "%s: ok, %s\n%!" name body
      | Error (R.Error e) ->
          Printf.printf "%s: error: %s\n%!" name
            (Format.asprintf "%a" R.pp_error e)
      | Error e -> raise e)

let main () =
  Deferred.List.iter ~how:`Sequential
    [
      ("POST, not sent, then sent", `POST, "not_sent");
      ("POST, reset", `POST, "reset");
      ("GET, reset, then sent", `GET, "reset");
      ( "POST, never sent",
        `POST,
        String.concat "." (List.init 10 (fun _ -> "not_sent")) );
    ]
    ~f:(fun (name, meth, script) -> case name meth script)

let () =
  don't_wait_for
    (Deferred.map (main ()) ~f:(fun () -> Async_unix.Shutdown.shutdown 0));
  Core.never_returns (Async_unix.Scheduler.go ())
