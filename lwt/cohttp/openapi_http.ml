(* cohttp-lwt-unix. TLS goes through conduit-lwt-unix and OpenSSL, which by
   default verifies the certificate chain and the host name. *)

type response = { status : int; headers : (string * string) list; body : string }

let send (r : Cloudflare_runtime.http_request) =
  let headers = Cohttp.Header.of_list r.headers in
  let body = Option.map Cohttp_lwt.Body.of_string r.body in
  Lwt.catch
    (fun () ->
      Lwt.bind
        (Cohttp_lwt_unix.Client.call ~headers ?body (Cohttp.Code.method_of_string r.meth) (Uri.of_string r.url))
        (fun (resp, body) ->
          let p = Cohttp_lwt.Body.to_string body in
          Lwt.on_cancel p (fun () -> Lwt.async (fun () -> Cohttp_lwt.Body.drain_body body));
          Lwt.map
            (fun body ->
              Ok
                {
                  status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
                  headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
                  body;
                })
            p))
    (function Lwt.Canceled -> Lwt.fail Lwt.Canceled | e -> Lwt.return (Error (Printexc.to_string e)))

let sleep = Lwt_unix.sleep

type stream_response = { s_status : int; s_headers : (string * string) list; chunks : string Lwt_stream.t }

let send_stream ?body (r : Cloudflare_runtime.http_request) =
  let chunked, headers, body =
    match body with
    | Some (length, chunks) ->
        let h = Cohttp.Header.of_list r.headers in
        let h = match length with Some n -> Cohttp.Header.replace h "content-length" (string_of_int n) | None -> h in
        (Some (Option.is_none length), h, Some (Cohttp_lwt.Body.of_stream chunks))
    | None -> (None, Cohttp.Header.of_list r.headers, Option.map Cohttp_lwt.Body.of_string r.body)
  in
  Lwt.catch
    (fun () ->
      Lwt.map
        (fun (resp, body) ->
          Ok
            {
              s_status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
              s_headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
              chunks = Cohttp_lwt.Body.to_stream body;
            })
        (Cohttp_lwt_unix.Client.call ?chunked ~headers ?body (Cohttp.Code.method_of_string r.meth) (Uri.of_string r.url)))
    (function Lwt.Canceled -> Lwt.fail Lwt.Canceled | e -> Lwt.return (Error (Printexc.to_string e)))

let now = Unix.gettimeofday
