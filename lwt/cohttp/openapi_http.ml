(* cohttp-lwt-unix. TLS goes through conduit-lwt-unix and OpenSSL, which by
   default verifies the certificate chain and the host name.

   Each request has a connection of its own, as with cohttp's default
   client (Cohttp_lwt_unix.Client), but held here, so that a request can be
   aborted (a timeout, a body left unread) by closing it.

   Requests with a body go through [exchange], which writes the request
   itself and reads the response at the same time: a server may answer
   before reading the body (e.g. a 401 to a large upload) and close the
   connection, and cohttp-lwt's Connection would fail the request with the
   write error (EPIPE), losing the answer. *)

module C = Cohttp_lwt_unix.Connection

(* The headers framing a request body, set here: given only a Content-Range
   (a ranged upload), the http library takes it for the body's length and
   sends no Content-Length. [length]: [Some n] for a body of [n] bytes,
   [None] for a chunked one. *)
let framing headers length =
  let headers = Cohttp.Header.remove (Cohttp.Header.remove headers "content-length") "transfer-encoding" in
  match length with
  | Some n -> Cohttp.Header.add headers "Content-Length" (string_of_int n)
  | None -> Cohttp.Header.add headers "Transfer-Encoding" "chunked"

let ( let* ) = Lwt.bind

type response = { status : int; headers : (string * string) list; body : string }

(* [call ~headers ?body meth uri]: the response, and a function closing the
   connection (idempotent). Cancelling the promise closes it too. *)
let call ~headers ?body meth uri =
  (* Without a body, a Content-Range would also be taken for its length. *)
  let headers = if Cohttp.Header.mem headers "content-range" then framing headers (Some 0) else headers in
  let conn = ref None and closed = ref false in
  let close () =
    if not !closed then begin
      closed := true;
      Option.iter C.close !conn
    end
  in
  let p =
    let ctx = Lazy.force Cohttp_lwt_unix.Net.default_ctx in
    let* endp = Cohttp_lwt_unix.Net.resolve ~ctx uri in
    let* c = C.connect ~ctx ~persistent:true endp in
    conn := Some c;
    if !closed then C.close c;
    C.call c ~headers ?body meth uri
  in
  Lwt.on_cancel p close;
  (p, close)

let error_message = function Failure m -> m | e -> Printexc.to_string e

(* [exchange ~headers ~meth ~length uri next]: the request, its body from
   [next] ([None] at the end), on a connection of its own; the response,
   with its body as a stream (read as it arrives), and a function closing
   the connection (idempotent). The response head is read while the body is
   written: an answer stops the body and is the result, also when writing
   failed. Cancelling the promise closes the connection. *)
let exchange ~headers ~meth ~length uri next =
  let channels = ref None and closed = ref false in
  let close () =
    if not !closed then begin
      closed := true;
      Option.iter (fun (ic, oc) -> try Cohttp_lwt_unix.Net.close ic oc with _ -> ()) !channels
    end
  in
  let p =
    let ctx = Lazy.force Cohttp_lwt_unix.Net.default_ctx in
    let* endp = Cohttp_lwt_unix.Net.resolve ~ctx uri in
    let* _conn, ic, oc = Cohttp_lwt_unix.Net.connect_endp ~ctx endp in
    channels := Some (ic, oc);
    if !closed then Cohttp_lwt_unix.Net.close ic oc;
    let headers = framing (Cohttp.Header.replace headers "connection" "close") length in
    let req =
      match length with
      | Some n -> Cohttp.Request.make_for_client ~headers ~body_length:(Int64.of_int n) meth uri
      | None -> Cohttp.Request.make_for_client ~headers ~chunked:true meth uri
    in
    let head = Lwt.catch (fun () -> Lwt.map Result.ok (Cohttp_lwt_unix.Response.read ic)) (fun e -> Lwt.return (Error e)) in
    let written =
      Lwt.catch
        (fun () ->
          let* () =
            Cohttp_lwt_unix.Request.write ~flush:true
              (fun writer ->
                let rec loop () =
                  if Lwt.state head <> Lwt.Sleep then Lwt.return ()
                  else
                    let* c = next () in
                    match c with
                    | None -> Lwt.return ()
                    | Some c ->
                        let* () = Cohttp_lwt_unix.Request.write_body writer c in
                        loop ()
                in
                loop ())
              req oc
          in
          Lwt.return (Ok ()))
        (fun e -> Lwt.return (Error e))
    in
    (* The writing ends, or an answer comes first (the writing may then
       block, the server no longer reading). *)
    let* w = Lwt.choose [ Lwt.map (fun w -> `Written w) written; Lwt.map (fun _ -> `Answered) head ] in
    let* h = head in
    match (h, w) with
    | Ok (`Ok resp), _ ->
        let body =
          match Cohttp.Response.has_body resp with
          | `No -> Lwt_stream.of_list []
          | `Yes | `Unknown ->
              let reader = Cohttp_lwt_unix.Response.make_body_reader resp ic in
              let finished = ref false in
              Lwt_stream.from (fun () ->
                  if !finished then Lwt.return None
                  else
                    Lwt.map
                      (function
                        | Cohttp.Transfer.Chunk c -> Some c
                        | Final_chunk c ->
                            finished := true;
                            Some c
                        | Done ->
                            finished := true;
                            None)
                      (Cohttp_lwt_unix.Response.read_body_chunk reader))
        in
        Lwt.async (fun () -> Lwt.map close (Lwt_stream.closed body));
        Lwt.return (resp, body)
    | (Error _ | Ok (`Eof | `Invalid _)), `Written (Error e) -> Lwt.fail e
    | Error e, _ -> Lwt.fail e
    | Ok `Eof, _ -> Lwt.fail (Failure "connection closed by peer")
    | Ok (`Invalid reason), _ -> Lwt.fail (Failure reason)
  in
  Lwt.on_cancel p close;
  Lwt.on_failure p (fun _ -> close ());
  (p, close)

let send (r : Openapi_runtime.http_request) =
  let headers = Cohttp.Header.of_list r.headers in
  let meth = Cohttp.Code.method_of_string r.meth and uri = Uri.of_string r.url in
  let p, close =
    match r.body with
    | Some b ->
        let sent = ref false in
        let next () =
          if !sent then Lwt.return None
          else (
            sent := true;
            Lwt.return (Some b))
        in
        let p, close = exchange ~headers ~meth ~length:(Some (String.length b)) uri next in
        (Lwt.bind p (fun (resp, body) -> Lwt.map (fun l -> (resp, String.concat "" l)) (Lwt_stream.to_list body)), close)
    | None ->
        let p, close = call ~headers meth uri in
        (Lwt.bind p (fun (resp, body) -> Lwt.map (fun s -> (resp, s)) (Cohttp_lwt.Body.to_string body)), close)
  in
  let result =
    Lwt.catch
      (fun () ->
        let* resp, body = p in
        Lwt.return
          (Ok
             {
               status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
               headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
               body;
             }))
      (function Lwt.Canceled -> Lwt.fail Lwt.Canceled | e -> Lwt.return (Error (error_message e)))
  in
  Lwt.on_termination result close;
  Lwt.on_cancel result close;
  result

let sleep = Lwt_unix.sleep

type stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

let send_stream ?body (r : Openapi_runtime.http_request) =
  let headers = Cohttp.Header.of_list r.headers in
  let meth = Cohttp.Code.method_of_string r.meth and uri = Uri.of_string r.url in
  let once s =
    let sent = ref false in
    fun () ->
      if !sent then Lwt.return None
      else (
        sent := true;
        Lwt.return (Some s))
  in
  let p, close =
    match (body, r.body) with
    | Some (length, chunks), _ -> exchange ~headers ~meth ~length uri (fun () -> Lwt_stream.get chunks)
    | None, Some b -> exchange ~headers ~meth ~length:(Some (String.length b)) uri (once b)
    | None, None ->
        let p, close = call ~headers meth uri in
        ( Lwt.map
            (fun (resp, body) ->
              let chunks = Cohttp_lwt.Body.to_stream body in
              (* The connection is closed once the body has been read, or on
                 abort. *)
              Lwt.async (fun () -> Lwt.map close (Lwt_stream.closed chunks));
              (resp, chunks))
            p,
          close )
  in
  Lwt.catch
    (fun () ->
      let* resp, chunks = p in
      Lwt.return
        (Ok
           {
             s_status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
             s_headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
             chunks;
             abort = close;
           }))
    (function
      | Lwt.Canceled ->
          close ();
          Lwt.fail Lwt.Canceled
      | e ->
          close ();
          Lwt.return (Error (error_message e)))

let now = Unix.gettimeofday
