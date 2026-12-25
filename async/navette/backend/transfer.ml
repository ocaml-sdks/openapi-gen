(* httpc (ocaml-sdks/navette), with its Async driver: one client for the
   program (Openapi_async_navette), whose pool keeps connections and
   shares HTTP/2 ones. ocaml-tls checks the certificate chain and the host
   name against the system's CA certificates.

   httpc's own time limits are off: the runner times the transfers, and
   stops them with [abort], which interrupts httpc's waits. *)
open Async_kernel

let ( let* ) d f = Deferred.bind d ~f

type t = { stop : unit Ivar.t }
type chunk = Chunk of string | End | Failed
type failure = [ `Transport of string | `Not_sent of string ]

let failure e : failure =
  if Httpc.Client.is_retryable_unsent e then
    (* The runner's error says that it was not sent. *)
    `Not_sent (Httpc.Client.error_to_string { e with sent = true })
  else `Transport (Httpc.Client.error_to_string e)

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

let exchange c ~stop ?upload ?idempotent ~decode ~on_head ~on_data r =
  Httpc_async.with_response c ~response_timeout:infinity ~read_timeout:infinity
    ?idempotent ~decompress:decode ~headers:(headers r) ~body:(body ?upload r)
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

let start ?upload ?idempotent ?(decode = false) ~on_head ~on_data ~on_done r =
  let stop = Ivar.create () in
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
           let c = Openapi_async_navette.client () in
           Httpc_async.with_interrupt ~interrupt:(Ivar.read stop) (fun () ->
               exchange c ~stop ?upload ?idempotent ~decode ~on_head ~on_data r))
     in
     on_done
       (match res with
       | Ok (`Ok (Ok ())) -> Ok ()
       | Ok (`Ok (Error e)) -> Error (failure e)
       | Ok `Interrupted -> Error (`Transport "aborted")
       | Error (Failure m) -> Error (`Transport m)
       | Error e -> Error (`Transport (Printexc.to_string e)));
     return ());
  { stop }

let abort t = Ivar.fill_if_empty t.stop ()
