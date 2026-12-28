(* The program's httpc client, and httpc as a transport of openapi-async
   (Openapi_async_transport), over that client or another one: the code of
   the default backend (backend/), which every client uses unless it has
   a transport of its own.

   httpc times each attempt, with the runner's timeout, so that its error
   says whether the request went out. Its limits on the time without
   progress are off: the runner's timeout is the only one, and the runner
   stops the transfers with their abort function, which interrupts
   httpc's waits. *)

let current = ref None

let client () =
  match !current with
  | Some c -> c
  | None ->
      (* Plain http to any host: each client's [allow_http] decides. *)
      let c =
        Httpc_async.create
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

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f

open Openapi_async_transport

let times_attempts = true

(* The runner's timeout as httpc takes it: a duration under 1e9 seconds.
   A longer one, or [nan], is left to the runner. *)
let limit t = if t < 0. then Some 0. else if t < 1e9 then Some t else None

(* httpc's error as the backend's: the runner's message when a limit of
   the request's ran out, which is the attempt's [timeout], rather than
   the client's own [queue_timeout] or [connect_timeout], and [`Not_sent]
   when the request was not performed, and may be sent again whatever its
   method. httpc's "(the request was not sent)" goes, since the runner's
   error says so. *)
let failure ?timeout (e : Httpc.Client.error) : failure =
  let unsent = Httpc.Client.is_retryable_unsent e in
  let m =
    match (e.reason, timeout) with
    | `Timeout { limit; _ }, Some t
      when limit <> `Queue_timeout && limit <> `Connect_timeout -> (
        match Openapi_runner.Retry.timed_out t with
        | Openapi_runner.Transport m -> m
        | _ -> Httpc.Client.error_to_string e)
    | _ when not e.sent -> Httpc.Client.error_to_string { e with sent = true }
    | _ -> Httpc.Client.error_to_string e
  in
  if unsent then `Not_sent m
  else if not e.sent then
    (* A closed client, an invalid URL or request, an abort: no other
       attempt could send it. *)
    `Unsendable m
  else `Transport m

(* The runner sends [Connection] for the backends that need it; httpc
   manages connections itself, and refuses the header. *)
let headers (r : Openapi_runner.http_request) =
  Navette_kit.Headers.remove r.headers "connection"

(* The request body: the runner's, pulled a chunk at a time, or its
   string. *)
let body ?upload (r : Openapi_runner.http_request) : Httpc_async.body =
  match upload with
  | Some (length, pull) ->
      let next () =
        let chunk = Ivar.create () in
        pull (fun c -> Ivar.fill_if_empty chunk c);
        Deferred.map (Ivar.read chunk) ~f:(function
          | Chunk s -> Some s
          | End -> None
          | Failed -> failwith "the request body could not be read")
      in
      Httpc_async.stream ?length:(Option.map Int64.of_int length) next
  | None -> ( match r.body with None -> Empty | Some s -> String s)

let exchange c ~stop ?upload ?idempotent ?start_timeout ?headers_timeout
    ?total_timeout ~decode ~on_head ~on_data r =
  Httpc_async.with_response c ~response_timeout:infinity ~read_timeout:infinity
    ?start_timeout ?headers_timeout ?total_timeout ?idempotent
    ~decompress:decode ~headers:(headers r) ~body:(body ?upload r)
    (Httpc.Client.meth_of_string r.meth) r.url (fun resp ->
      on_head (resp.status, resp.headers);
      let rec read () =
        let* piece = Httpc_async.Body.next resp.body in
        match piece with
        | Ok None -> return (Ok ())
        | Error e -> return (Error e)
        | Ok (Some d) ->
            (* The runner takes it, or the transfer is stopped. *)
            let taken = Ivar.create () in
            on_data d (fun () -> Ivar.fill_if_empty taken ());
            let* () = Deferred.any [ Ivar.read taken; Ivar.read stop ] in
            read ()
      in
      read ())

let start get ?upload ?idempotent ?(decode = false) ?timeout ~on_head ~on_data
    ~on_done r =
  let stop = Ivar.create () in
  let start_timeout, headers_timeout, total_timeout =
    match timeout with
    | Some (`Start t) -> (limit t, None, None)
    | Some (`Headers t) -> (None, limit t, None)
    | Some (`Total t) -> (None, None, limit t)
    | None -> (None, None, None)
  in
  let timeout =
    match (start_timeout, headers_timeout, total_timeout) with
    | Some t, _, _ | _, Some t, _ | _, _, Some t -> Some t
    | None, None, None -> None
  in
  let done_ = ref false in
  let on_done res =
    if not !done_ then begin
      done_ := true;
      on_done res
    end
  in
  don't_wait_for
    (let* res =
       Monitor.try_with ~extract_exn:true (fun () ->
           let c = get () in
           Httpc_async.with_interrupt ~interrupt:(Ivar.read stop) (fun () ->
               exchange c ~stop ?upload ?idempotent ?start_timeout
                 ?headers_timeout ?total_timeout ~decode ~on_head ~on_data r))
     in
     on_done
       (match res with
       | Ok (`Ok (Ok ())) -> Ok ()
       | Ok (`Ok (Error e)) -> Error (failure ?timeout e)
       | Ok `Interrupted -> Error (`Transport "aborted")
       | Error (Failure m) -> Error (`Transport m)
       | Error e -> Error (`Transport (Printexc.to_string e)));
     return ());
  fun () -> Ivar.fill_if_empty stop ()

let make get = { start = start get; times_attempts }
let transport c = make (fun () -> c)
let default = make client
