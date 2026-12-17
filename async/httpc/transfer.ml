(* httpc (ocaml-sdks/httpc), with Async: the requests of the whole program
   share one client, whose connections are kept and reused, and multiplex
   HTTP/2. TLS is ocaml-tls, which checks certificates against the system's
   CA certificates. A request that httpc did not send fails with
   [`Not_sent], so that the runner sends it again whatever its method.
   With [decode], httpc asks for gzip and decompresses the body, whose
   headers then lose Content-Encoding and Content-Length.

   Async cannot cancel a deferred: each transfer runs under
   [Httpc_async.with_interrupt], whose interrupt [abort] determines. It
   stops httpc's waits, for the response and for the body; the transfer's
   own waits, for the reader's acknowledgement and for the request body's
   next chunk, watch it too. *)

open Async_kernel

type chunk = Chunk of string | End | Failed
type failure = [ `Transport of string | `Not_sent of string ]

type t = {
  interrupt : unit Ivar.t;  (** Determined by [abort]. *)
  mutable body : Httpc_async.Body.t option;  (** Once the head is in. *)
}

let client = lazy (Httpc_async.create ())
let aborted_message = "transfer aborted"

(* The runner's headers, without what httpc frames itself. *)
let headers (r : Openapi_runner.http_request) =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "connection") r.headers

(* [d], or [`Aborted] once [t] is aborted. *)
let unless_aborted t d =
  Deferred.choose
    [
      Deferred.choice d (fun v -> `Ok v);
      Deferred.choice (Ivar.read t.interrupt) (fun () -> `Aborted);
    ]

(* A request body pulled from the runner, chunk by chunk. httpc fails the
   request with what [next] raises. *)
let request_body t (length, pull) : Httpc_async.body =
  let next () =
    Deferred.map
      (unless_aborted t
         (Deferred.create (fun chunk -> pull (Ivar.fill_if_empty chunk))))
      ~f:(function
        | `Ok (Chunk s) -> Some s
        | `Ok End -> None
        | `Ok Failed -> failwith "the request body failed"
        | `Aborted -> failwith aborted_message)
  in
  Stream { length = Option.map Int64.of_int length; next }

let error_message = Httpc.Client.error_to_string

(* The response's head, or the failure: [`Transport] when the request may
   have been performed, [`Not_sent] when it was not. *)
let exchange t ?idempotent ~decompress (r : Openapi_runner.http_request) body =
  Deferred.map
    (* The runner times each attempt itself. *)
    (Httpc_async.send (Lazy.force client) ?idempotent ~decompress
       ~response_timeout:infinity ~read_timeout:infinity
       {
         meth = Httpc.Client.meth_of_string r.meth;
         url = r.url;
         headers = headers r;
         body;
       })
    ~f:(function
      | Error ({ reason = `Url _ | `Invalid_request _; _ } as e) ->
          (* Sending it again would fail the same way. *)
          Error (`Transport (error_message e))
      | Error e when not e.sent -> Error (`Not_sent (error_message e))
      | Error e -> Error (`Transport (error_message e))
      | Ok (resp : Httpc_async.response) ->
          t.body <- Some resp.body;
          if Ivar.is_full t.interrupt then begin
            (* Aborted as the head came. *)
            Httpc_async.Body.abort resp.body;
            Error (`Transport aborted_message)
          end
          else Ok resp)

(* The body, handed over chunk by chunk, each once the one before has been
   acknowledged. *)
let rec pump t ~on_data body =
  Deferred.bind (Httpc_async.Body.next body) ~f:(function
    | Ok None -> return (Ok ())
    | Error e -> return (Error (`Transport (error_message e)))
    | Ok (Some chunk) ->
        Deferred.bind
          (unless_aborted t
             (Deferred.create (fun acked ->
                  on_data chunk (fun () -> Ivar.fill_if_empty acked ()))))
          ~f:(function
            | `Ok () -> pump t ~on_data body
            | `Aborted -> return (Error (`Transport aborted_message))))

let start ?upload ?idempotent ?(decode = false) ~on_head ~on_data ~on_done
    (r : Openapi_runner.http_request) =
  let t = { interrupt = Ivar.create (); body = None } in
  let body : Httpc_async.body =
    match (upload, r.body) with
    | Some upload, _ -> request_body t upload
    | None, None -> Empty
    | None, Some s -> String s
  in
  (* The client is made outside the transfer's interrupt. *)
  ignore (Lazy.force client : Httpc_async.t);
  let transfer () =
    Deferred.map
      (Monitor.try_with ~extract_exn:true (fun () ->
           Deferred.bind (exchange t ?idempotent ~decompress:decode r body)
             ~f:(function
             | Error f -> return (Error f)
             | Ok resp ->
                 on_head (resp.status, resp.headers);
                 pump t ~on_data resp.body)))
      ~f:(function
        | Ok res -> res | Error e -> Error (`Transport (Printexc.to_string e)))
  in
  upon
    (Httpc_async.with_interrupt ~interrupt:(Ivar.read t.interrupt) transfer)
    (function
      | `Ok (Ok ()) when Ivar.is_full t.interrupt ->
          (* An aborted body reads as ended. *)
          on_done (Error (`Transport aborted_message))
      | `Ok res -> on_done res
      | `Interrupted -> on_done (Error (`Transport aborted_message)));
  t

let abort t =
  if Ivar.is_empty t.interrupt then begin
    Ivar.fill_if_empty t.interrupt ();
    Option.iter Httpc_async.Body.abort t.body
  end
