(* httpc (ocaml-sdks/httpc), with Lwt: the requests of the whole program
   share one client, whose connections are kept and reused, and multiplex
   HTTP/2. TLS is ocaml-tls, which checks certificates against the system's
   CA certificates. A request that httpc did not send raises Not_sent, so
   that the runner sends it again whatever its method. With [decode], httpc
   asks for gzip and decompresses the body, whose headers then lose
   Content-Encoding and Content-Length. *)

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

let client = lazy (Httpc_lwt.create ())
let ( let* ) = Lwt.bind

(* The runner's headers, without what httpc frames itself. *)
let headers (r : Openapi_runner.http_request) =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "connection") r.headers

(* The response's head, or the failure: [Error] when the request may have
   been performed, [Not_sent] when it was not. *)
let exchange ?idempotent ?(decompress = false) (r : Openapi_runner.http_request)
    body =
  let* result =
    (* The runner times each attempt itself. *)
    Httpc_lwt.send (Lazy.force client) ?idempotent ~decompress
      ~response_timeout:infinity ~read_timeout:infinity
      {
        meth = Httpc.Client.meth_of_string r.meth;
        url = r.url;
        headers = headers r;
        body;
      }
  in
  match result with
  | Error ({ reason = `Url _ | `Invalid_request _; _ } as e) ->
      (* Sending it again would fail the same way. *)
      Lwt.return (Error (Httpc.Client.error_to_string e))
  | Error e when not e.sent ->
      Lwt.fail (Not_sent (Httpc.Client.error_to_string e))
  | Error e -> Lwt.return (Error (Httpc.Client.error_to_string e))
  | Ok resp -> Lwt.return (Ok resp)

let request_body (r : Openapi_runner.http_request) : Httpc_lwt.body =
  match r.body with None -> Empty | Some s -> String s

let send ?idempotent ?(decode = false) (r : Openapi_runner.http_request) =
  let* head = exchange ?idempotent ~decompress:decode r (request_body r) in
  match head with
  | Error m -> Lwt.return (Error m)
  | Ok resp -> (
      let* body = Httpc_lwt.Body.to_string resp.body in
      match body with
      | Ok body ->
          Lwt.return (Ok { status = resp.status; headers = resp.headers; body })
      | Error e -> Lwt.return (Error (Httpc.Client.error_to_string e)))

let sleep = Lwt_unix.sleep

let send_stream ?idempotent ?body (r : Openapi_runner.http_request) =
  let request_body : Httpc_lwt.body =
    match body with
    | None -> request_body r
    | Some (length, chunks) ->
        Stream
          {
            length = Option.map Int64.of_int length;
            next = (fun () -> Lwt_stream.get chunks);
          }
  in
  let* head = exchange ?idempotent r request_body in
  match head with
  | Error m -> Lwt.return (Error m)
  | Ok resp ->
      let chunks =
        Lwt_stream.from (fun () ->
            let* chunk = Httpc_lwt.Body.next resp.body in
            match chunk with
            | Ok c -> Lwt.return c
            | Error e -> Lwt.fail (Failure (Httpc.Client.error_to_string e)))
      in
      Lwt.return
        (Ok
           {
             s_status = resp.status;
             s_headers = resp.headers;
             chunks;
             abort = (fun () -> Httpc_lwt.Body.abort resp.body);
           })

let now = Unix.gettimeofday
