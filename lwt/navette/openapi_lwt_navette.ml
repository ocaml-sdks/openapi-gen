(* The program's httpc client, and httpc as a transport of openapi-lwt
   (Openapi_lwt_transport), over that client or another one: the code of
   the default backend (backend/), which every client uses unless it has
   a transport of its own.

   httpc times each attempt, with the runner's timeout, so that its error
   says whether the request went out. Its limits on the time without
   progress are off: the runner's timeout is the only one, and the runner
   cancels the request's promise when it is over, which httpc takes for
   giving the request up. *)

open Openapi_lwt_transport

let current = ref None

let client () =
  match !current with
  | Some c -> c
  | None ->
      (* Plain http to any host: each client's [allow_http] decides. *)
      let c =
        Httpc_lwt.create
          ~config:
            {
              Httpc.Client.default_config with
              cleartext = Httpc.Client.Cleartext_anywhere;
            }
          ()
      in
      current := Some c;
      c

let set_client c = current := Some c
let ( let* ) = Lwt.bind

(* The runner sends [Connection] for the backends that need it; httpc
   manages connections itself, and refuses the header. *)
let headers (r : Openapi_runner.http_request) =
  Navette_kit.Headers.remove r.headers "connection"

let meth (r : Openapi_runner.http_request) = Httpc.Client.meth_of_string r.meth

let body (r : Openapi_runner.http_request) : Httpc_lwt.body =
  match r.body with None -> Empty | Some s -> String s

let times_attempts = true

(* The runner's timeout as httpc takes it: a duration under 1e9 seconds.
   A longer one, or [nan], is left to the runner. *)
let limit = function
  | Some t when t < 0. -> Some 0.
  | Some t when t < 1e9 -> Some t
  | _ -> None

(* The message of httpc's error: the runner's when a limit of the
   request's ran out, which is the attempt's [timeout], rather than the
   client's own [queue_timeout] or [connect_timeout]. httpc's "(the request
   was not sent)" goes, since the runner's error says so. *)
let message ?timeout (e : Httpc.Client.error) =
  match (e.reason, timeout) with
  | `Timeout { limit; _ }, Some t
    when limit <> `Queue_timeout && limit <> `Connect_timeout -> (
      match Openapi_runner.Retry.timed_out t with
      | Openapi_runner.Transport m -> m
      | _ -> Httpc.Client.error_to_string e)
  | _ when not e.sent -> Httpc.Client.error_to_string { e with sent = true }
  | _ -> Httpc.Client.error_to_string e

(* httpc's error as the backend's: [Not_sent] when the request was not
   performed, and may be sent again whatever its method. *)
(* A request that httpc did not send, and will not send if asked again
   (a closed client, an invalid URL or request, an abort), is [Unsendable]: no
   other attempt could do better. *)
let failed ?timeout (e : Httpc.Client.error) =
  let m = message ?timeout e in
  if Httpc.Client.is_retryable_unsent e then Lwt.fail (Not_sent m)
  else if not e.sent then Lwt.fail (Unsendable m)
  else Lwt.return (Error m)

(* The client: a failure to make it, such as to read the CA certificates
   of the program's at its first request, is that request's. *)
let with_client get f =
  match get () with c -> f c | exception Failure m -> Lwt.return (Error m)

let send get ?idempotent ?(decode = false) ?timeout r =
  let timeout = limit timeout in
  with_client get @@ fun c ->
  let* res =
    Httpc_lwt.request c ~response_timeout:infinity ~read_timeout:infinity
      ?total_timeout:timeout ?idempotent ~decompress:decode ~headers:(headers r)
      ~body:(body r) (meth r) r.url
  in
  match res with
  | Ok { status; headers; body } -> Lwt.return (Ok { status; headers; body })
  | Error e -> failed ?timeout e

(* The request body, from the runner's stream. *)
let upload (length, chunks) =
  let rec next () =
    let* c = Lwt_stream.get chunks in
    match c with Some "" -> next () | c -> Lwt.return c
  in
  Httpc_lwt.stream ?length:(Option.map Int64.of_int length) next

(* The response is handed over from within [with_response], which holds it
   until the body is over: read to its end, failed, or aborted. A
   cancelled request then never leaves a response that nobody reads, as
   [Httpc_lwt.send]'s may when it comes just as the request is
   cancelled. *)
let send_stream get ?idempotent ?timeout ?body:upload_body r =
  let timeout = limit timeout in
  with_client get @@ fun c ->
  let head, head_w = Lwt.task () in
  let over, over_w = Lwt.wait () in
  let finish () = if Lwt.is_sleeping over then Lwt.wakeup_later over_w () in
  let exchange =
    Httpc_lwt.with_response c ~response_timeout:infinity ~read_timeout:infinity
      ?headers_timeout:(if upload_body = None then timeout else None)
      ?start_timeout:(if upload_body = None then None else timeout)
      ?idempotent ~decompress:false ~headers:(headers r)
      ~body:(match upload_body with Some b -> upload b | None -> body r)
      (meth r) r.url
      (fun resp ->
        let chunks =
          Lwt_stream.from (fun () ->
              let* piece = Httpc_lwt.Body.next resp.body in
              match piece with
              | Ok (Some _ as s) -> Lwt.return s
              | Ok None ->
                  finish ();
                  Lwt.return None
              | Error e ->
                  finish ();
                  Lwt.fail (Failure (Httpc.Client.error_to_string e)))
        in
        let abort () =
          Httpc_lwt.Body.abort resp.body;
          finish ()
        in
        if Lwt.is_sleeping head then
          Lwt.wakeup_later head_w
            (Ok
               {
                 s_status = resp.status;
                 s_headers = resp.headers;
                 chunks;
                 abort;
               })
        else Httpc_lwt.Body.abort resp.body;
        Lwt.map (fun () -> Ok ()) over)
  in
  Lwt.on_cancel head (fun () -> Lwt.cancel exchange);
  Lwt.on_any exchange
    (function
      | Ok () -> ()
      | Error e ->
          if Lwt.is_sleeping head then
            let m = message ?timeout e in
            if Httpc.Client.is_retryable_unsent e then
              Lwt.wakeup_later_exn head_w (Not_sent m)
            else Lwt.wakeup_later head_w (Error m))
    (fun e -> if Lwt.is_sleeping head then Lwt.wakeup_later_exn head_w e);
  head

let make get =
  { send = send get; send_stream = send_stream get; times_attempts }

let transport c = make (fun () -> c)
let default = make client
