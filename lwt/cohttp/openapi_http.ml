(* cohttp-lwt-unix. TLS goes through conduit-lwt-unix and OpenSSL, which by
   default verifies the certificate chain and the host name.

   Each request has a connection of its own, as with cohttp's default
   client (Cohttp_lwt_unix.Client), but held here, so that a request can be
   aborted (a timeout, a body left unread) by closing it.

   Limitation: when a server answers before reading the request body and
   closes the connection (e.g. a 401 to a large upload), cohttp-lwt fails
   the request with the write error (EPIPE), and the answer is lost; the
   curl backend reports it. *)

module C = Cohttp_lwt_unix.Connection

let ( let* ) = Lwt.bind

type response = { status : int; headers : (string * string) list; body : string }

(* [call ~headers ?body meth uri]: the response, and a function closing the
   connection (idempotent). Cancelling the promise closes it too. *)
let call ~headers ?body meth uri =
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

let send (r : Cloudflare_runtime.http_request) =
  let headers = Cohttp.Header.of_list r.headers in
  let body = Option.map Cohttp_lwt.Body.of_string r.body in
  let p, close = call ~headers ?body (Cohttp.Code.method_of_string r.meth) (Uri.of_string r.url) in
  let result =
    Lwt.catch
      (fun () ->
        let* resp, body = p in
        let* body = Cohttp_lwt.Body.to_string body in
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

let send_stream ?body (r : Cloudflare_runtime.http_request) =
  let headers, body =
    match body with
    | Some (length, chunks) ->
        let h = Cohttp.Header.of_list r.headers in
        let h =
          match length with
          | Some n -> Cohttp.Header.replace h "content-length" (string_of_int n)
          | None -> Cohttp.Header.add_transfer_encoding h Cohttp.Transfer.Chunked
        in
        (h, Some (Cohttp_lwt.Body.of_stream chunks))
    | None -> (Cohttp.Header.of_list r.headers, Option.map Cohttp_lwt.Body.of_string r.body)
  in
  let p, close = call ~headers ?body (Cohttp.Code.method_of_string r.meth) (Uri.of_string r.url) in
  Lwt.catch
    (fun () ->
      let* resp, body = p in
      let chunks = Cohttp_lwt.Body.to_stream body in
      (* The connection is closed once the body has been read, or on abort. *)
      Lwt.async (fun () -> Lwt.map close (Lwt_stream.closed chunks));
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
