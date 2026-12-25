(* httpc (ocaml-sdks/navette), with its Lwt driver: one client for the
   program (Openapi_lwt_navette), whose pool keeps connections and shares
   HTTP/2 ones. ocaml-tls checks the certificate chain and the host name
   against the system's CA certificates.

   httpc's own time limits are off: the runner times each attempt, and
   cancels the request's promise when it is over, which httpc takes for
   giving the request up. *)

exception Not_sent of string

type response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

type stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

let ( let* ) = Lwt.bind

(* The runner sends [Connection] for the backends that need it; httpc
   manages connections itself, and refuses the header. *)
let headers (r : Openapi_runner.http_request) =
  Navette_kit.Headers.remove r.headers "connection"

let meth (r : Openapi_runner.http_request) = Httpc.Client.meth_of_string r.meth

let body (r : Openapi_runner.http_request) : Httpc_lwt.body =
  match r.body with None -> Empty | Some s -> String s

(* httpc's error as the backend's: [Not_sent] when the request was not
   performed, and may be sent again whatever its method. *)
let failed e =
  if Httpc.Client.is_retryable_unsent e then
    (* The runner's error says that it was not sent. *)
    Lwt.fail (Not_sent (Httpc.Client.error_to_string { e with sent = true }))
  else Lwt.return (Error (Httpc.Client.error_to_string e))

(* The client, made at the first request: a failure to read the CA
   certificates is that request's. *)
let with_client f =
  match Openapi_lwt_navette.client () with
  | c -> f c
  | exception Failure m -> Lwt.return (Error m)

let send ?idempotent ?(decode = false) r =
  with_client @@ fun c ->
  let* res =
    Httpc_lwt.request c ~response_timeout:infinity ~read_timeout:infinity
      ?idempotent ~decompress:decode ~headers:(headers r) ~body:(body r)
      (meth r) r.url
  in
  match res with
  | Ok { status; headers; body } -> Lwt.return (Ok { status; headers; body })
  | Error e -> failed e

let sleep = Lwt_unix.sleep
let now = Unix.gettimeofday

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
let send_stream ?idempotent ?body:upload_body r =
  with_client @@ fun c ->
  let head, head_w = Lwt.task () in
  let over, over_w = Lwt.wait () in
  let finish () = if Lwt.is_sleeping over then Lwt.wakeup_later over_w () in
  let exchange =
    Httpc_lwt.with_response c ~response_timeout:infinity ~read_timeout:infinity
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
            if Httpc.Client.is_retryable_unsent e then
              Lwt.wakeup_later_exn head_w
                (Not_sent (Httpc.Client.error_to_string { e with sent = true }))
            else
              Lwt.wakeup_later head_w (Error (Httpc.Client.error_to_string e)))
    (fun e -> if Lwt.is_sleeping head then Lwt.wakeup_later_exn head_w e);
  head
