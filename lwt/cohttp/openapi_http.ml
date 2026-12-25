(* cohttp-lwt-unix. TLS goes through conduit-lwt-unix and OpenSSL, which by
   default verifies the certificate chain and the host name.

   Each request has a connection of its own, as with cohttp's default
   client (Cohttp_lwt_unix.Client), but held here, so that a request can be
   aborted (a timeout, a body left unread) by closing it.

   Requests go through [exchange], which writes the request itself and
   reads the response at the same time: a server may answer before reading
   the body (e.g. a 401 to a large upload) and close the connection, and
   cohttp-lwt's Connection would fail the request with the write error
   (EPIPE), losing the answer. It also reads the response itself, to fail
   a body cut short (cohttp takes the end of the connection for the end of
   a chunked or sized body). *)

(* The headers framing a request body, set here: given only a Content-Range
   (a ranged upload), the http library takes it for the body's length and
   sends no Content-Length. [length]: [Some n] for a body of [n] bytes,
   [None] for a chunked one. *)
let framing headers length =
  let headers =
    Cohttp.Header.remove
      (Cohttp.Header.remove headers "content-length")
      "transfer-encoding"
  in
  match length with
  | Some n -> Cohttp.Header.add headers "Content-Length" (string_of_int n)
  | None -> Cohttp.Header.add headers "Transfer-Encoding" "chunked"

(* The request target of an absolute URL, exactly as built (its path and
   query): not Uri's re-serialisation, which decodes escapes ("%41",
   "%2B", "%3A", ...) and so names another resource. Without the
   fragment, which is not sent, even when it holds a '/'. *)
let target url =
  let after_scheme =
    match String.index_opt url ':' with
    | Some i when i + 2 < String.length url && String.sub url i 3 = "://" ->
        i + 3
    | _ -> 0
  in
  let n = String.length url in
  let rec first i =
    if i >= n || url.[i] = '/' || url.[i] = '?' || url.[i] = '#' then i
    else first (i + 1)
  in
  let start = first after_scheme in
  let rest = String.sub url start (n - start) in
  let rest =
    match String.index_opt rest '#' with
    | Some f -> String.sub rest 0 f
    | None -> rest
  in
  if rest = "" then "/" else if rest.[0] = '?' then "/" ^ rest else rest

let with_target url (req : Cohttp.Request.t) =
  { req with Http.Request.resource = target url }

let ( let* ) = Lwt.bind

exception Not_sent of string

type response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

(* cohttp-lwt-unix's IO, without its logging: [Cohttp_lwt_unix.Private.IO]
   logs every line written and read at [Logs] debug level (the source
   "cohttp.lwt.io"), credentials and bodies included, past the runner's
   redaction. A closed channel reads as its end, as there. *)
module Quiet_io = struct
  module Ic = Cohttp_lwt_unix.Private.Input_channel

  type 'a t = 'a Lwt.t

  let ( >>= ) = Lwt.bind
  let return = Lwt.return

  type ic = Ic.t
  type oc = Lwt_io.output_channel
  type conn = Conduit_lwt_unix.flow

  let wrap_read f ~if_closed =
    Lwt.catch f (function
      | Lwt_io.Channel_closed _ -> Lwt.return if_closed
      | e -> Lwt.fail e)

  let read_line ic = wrap_read ~if_closed:None (fun () -> Ic.read_line_opt ic)

  let read ic count =
    wrap_read ~if_closed:"" (fun () ->
        Ic.read ic (min count Sys.max_string_length))

  let refill ic = Ic.refill ic
  let with_input_buffer ic = Ic.with_input_buffer ic
  let write = Lwt_io.write
  let flush = Lwt_io.flush
end

module Request_io = Cohttp.Request.Private.Make (Quiet_io)

(* cohttp's IO, noting when the input ends: cohttp's body readers take the
   end of the connection in the middle of a chunked body, or before the
   Content-Length, for the end of the body. *)
module Eof_io = struct
  module IO = Quiet_io

  type 'a t = 'a IO.t

  let ( >>= ) = IO.( >>= )
  let return = IO.return

  type ic = { ic : IO.ic; mutable eof : bool }
  type oc = IO.oc
  type conn = IO.conn

  let refill t =
    IO.refill t.ic >>= function
    | `Eof ->
        t.eof <- true;
        return `Eof
    | `Ok -> return `Ok

  let with_input_buffer t ~f = IO.with_input_buffer t.ic ~f

  let read_line t =
    IO.read_line t.ic >>= function
    | None ->
        t.eof <- true;
        return None
    | l -> return l

  let read t n =
    IO.read t.ic n >>= function
    | "" when n > 0 ->
        t.eof <- true;
        return ""
    | s -> return s

  let write = IO.write
  let flush = IO.flush
end

module Response_io = Cohttp.Response.Private.Make (Eof_io)

let truncated = Failure "connection closed before the end of the response body"
let error_message = function Failure m -> m | e -> Printexc.to_string e

(* [exchange ~headers ~meth ?body uri]: the request, with its body (an
   optional length, and [next] giving the chunks, [None] at the end), on a
   connection of its own; the response, with its body as a stream (read as
   it arrives, failing if the connection ends before the body), and a
   function closing the connection (idempotent). The response head is read
   while the body is written: an answer stops the body and is the result,
   also when writing failed. Cancelling the promise closes the
   connection. *)
let exchange ~headers ~meth ?body ~url uri =
  let channels = ref None and closed = ref false in
  let close () =
    if not !closed then begin
      closed := true;
      Option.iter
        (fun (ic, oc) -> try Cohttp_lwt_unix.Net.close ic oc with _ -> ())
        !channels
    end
  in
  let p =
    let* () =
      match Uri.host uri with
      | Some h when h <> "" -> Lwt.return ()
      | _ -> Lwt.fail (Failure ("no host in URL " ^ Uri.to_string uri))
    in
    let ctx = Lazy.force Cohttp_lwt_unix.Net.default_ctx in
    let* endp = Cohttp_lwt_unix.Net.resolve ~ctx uri in
    let* _conn, ic, oc = Cohttp_lwt_unix.Net.connect_endp ~ctx endp in
    channels := Some (ic, oc);
    if !closed then Cohttp_lwt_unix.Net.close ic oc;
    let headers = Cohttp.Header.replace headers "connection" "close" in
    let req, next =
      match body with
      | Some (length, next) ->
          let headers = framing headers length in
          ( with_target url
              (match length with
              | Some n ->
                  Cohttp.Request.make_for_client ~headers
                    ~body_length:(Int64.of_int n) meth uri
              | None ->
                  Cohttp.Request.make_for_client ~headers ~chunked:true meth uri),
            next )
      | None ->
          (* Without a body, a Content-Range would also be taken for its
             length. *)
          let headers =
            if Cohttp.Header.mem headers "content-range" then
              framing headers (Some 0)
            else headers
          in
          ( with_target url
              (Cohttp.Request.make_for_client ~headers ~chunked:false
                 ~body_length:0L meth uri),
            fun () -> Lwt.return None )
    in
    let ic = { Eof_io.ic; eof = false } in
    let head =
      Lwt.catch
        (fun () -> Lwt.map Result.ok (Response_io.read ic))
        (fun e -> Lwt.return (Error e))
    in
    (* A failure of the body's source (or a body of another length than
       announced) ends the request at once: the server would wait for the
       rest of the body. *)
    let length = match body with Some (length, _) -> length | None -> None in
    let source_error = ref None and sent = ref 0 in
    let source_failed e =
      if !source_error = None then source_error := Some e;
      Lwt.fail e
    in
    let next () =
      Lwt.bind (Lwt.catch next source_failed) (fun c ->
          match (c, length) with
          | Some c, Some n when !sent + String.length c > n ->
              source_failed
                (Failure
                   (Printf.sprintf
                      "upload body longer than its length (%d bytes)" n))
          | Some c, _ ->
              sent := !sent + String.length c;
              Lwt.return (Some c)
          | None, Some n when !sent < n ->
              source_failed
                (Failure
                   (Printf.sprintf
                      "upload body shorter than its length (%d of %d bytes)"
                      !sent n))
          | None, _ -> Lwt.return None)
    in
    let written =
      Lwt.catch
        (fun () ->
          let* () =
            Request_io.write ~flush:true
              (fun writer ->
                let rec loop () =
                  if Lwt.state head <> Lwt.Sleep then Lwt.return ()
                  else
                    let* c = next () in
                    match c with
                    | None -> Lwt.return ()
                    | Some c ->
                        let* () = Request_io.write_body writer c in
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
    let* w =
      Lwt.choose
        [
          Lwt.map (fun w -> `Written w) written;
          Lwt.map (fun _ -> `Answered) head;
        ]
    in
    let* () =
      match (w, !source_error) with
      | `Written (Error _), Some e ->
          close ();
          Lwt.fail e
      | _ -> Lwt.return ()
    in
    let* h = head in
    match (h, w) with
    | Ok (`Ok resp), _ ->
        let framed =
          match
            Cohttp.Header.get_transfer_encoding (Cohttp.Response.headers resp)
          with
          | Cohttp.Transfer.Chunked | Fixed _ -> true
          | Unknown -> false
        in
        let body =
          match Cohttp.Response.has_body resp with
          | `No ->
              (* Nothing to read (a 204): the connection is done. *)
              close ();
              Lwt_stream.of_list []
          | `Yes | `Unknown ->
              ic.eof <- false;
              let reader = Response_io.make_body_reader resp ic in
              let finished = ref false in
              Lwt_stream.from (fun () ->
                  if !finished then Lwt.return None
                  else
                    Lwt.bind (Response_io.read_body_chunk reader) (function
                      | Cohttp.Transfer.Chunk c -> Lwt.return (Some c)
                      | Final_chunk c ->
                          finished := true;
                          Lwt.return (Some c)
                      | Done ->
                          finished := true;
                          (* A chunked or sized body ends before the
                             connection does. *)
                          if framed && ic.eof then (
                            close ();
                            Lwt.fail truncated)
                          else Lwt.return None))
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

let once s =
  let sent = ref false in
  fun () ->
    if !sent then Lwt.return None
    else (
      sent := true;
      Lwt.return (Some s))

let times_attempts = false

let send ?idempotent:_ ?decode:_ ?timeout:_ (r : Openapi_runner.http_request) =
  let headers = Cohttp.Header.of_list r.headers in
  let meth = Cohttp.Code.method_of_string r.meth
  and uri = Uri.of_string r.url in
  let body = Option.map (fun b -> (Some (String.length b), once b)) r.body in
  let p, close = exchange ~headers ~meth ?body ~url:r.url uri in
  let result =
    Lwt.catch
      (fun () ->
        let* resp, body = p in
        let* body = Lwt.map (String.concat "") (Lwt_stream.to_list body) in
        Lwt.return
          (Ok
             {
               status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
               headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
               body;
             }))
      (function
        | Lwt.Canceled -> Lwt.fail Lwt.Canceled
        | e -> Lwt.return (Error (error_message e)))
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

let send_stream ?idempotent:_ ?timeout:_ ?body (r : Openapi_runner.http_request)
    =
  let headers = Cohttp.Header.of_list r.headers in
  let meth = Cohttp.Code.method_of_string r.meth
  and uri = Uri.of_string r.url in
  let body =
    match (body, r.body) with
    | Some (length, chunks), _ -> Some (length, fun () -> Lwt_stream.get chunks)
    | None, Some b -> Some (Some (String.length b), once b)
    | None, None -> None
  in
  let p, close = exchange ~headers ~meth ?body ~url:r.url uri in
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
