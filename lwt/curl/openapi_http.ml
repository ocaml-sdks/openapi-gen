(* libcurl (through ezcurl), run in Lwt's thread pool. libcurl verifies the
   certificate chain and the host name by default.

   An alternative is cfgen.lwt.cohttp (cohttp-lwt-unix). With OpenSSL 4 it
   needs ssl >= 0.8.1: ssl 0.8.0 asks OpenSSL for SSLv3 as the minimum
   protocol of [SSLv23] contexts, which OpenSSL 4 rejects, so conduit fails
   at startup with [Invalid_argument "Failed to set protocol version"]
   (savonet/ocaml-ssl#188, fixed by #189). *)

type response = { status : int; headers : (string * string) list; body : string }

let send (r : Cloudflare_runtime.http_request) =
  let meth : Ezcurl.meth =
    match r.meth with
    | "GET" -> GET
    | "POST" -> POST []
    | "PUT" -> PUT
    | "PATCH" -> PATCH
    | "DELETE" -> DELETE
    | m -> HTTP_CUSTOM m
  in
  let content = Option.map (fun b -> `String b) r.body in
  Lwt_preemptive.detach
    (fun () ->
      (* One curl handle per request: handles must not be shared between
         threads. *)
      let client = Ezcurl.make () in
      Fun.protect
        ~finally:(fun () -> Ezcurl.delete client)
        (fun () ->
          match Ezcurl.http ~client ?content ~headers:r.headers ~url:r.url ~meth () with
          | Ok resp -> Ok { status = resp.code; headers = resp.headers; body = resp.body }
          | Error (_, msg) -> Error msg))
    ()

let sleep = Lwt_unix.sleep
