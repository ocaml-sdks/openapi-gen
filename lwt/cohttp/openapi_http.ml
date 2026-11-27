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
          Lwt.map
            (fun body ->
              Ok
                {
                  status = Cohttp.Code.code_of_status (Cohttp.Response.status resp);
                  headers = Cohttp.Header.to_list (Cohttp.Response.headers resp);
                  body;
                })
            (Cohttp_lwt.Body.to_string body)))
    (fun e -> Lwt.return (Error (Printexc.to_string e)))

let sleep = Lwt_unix.sleep
