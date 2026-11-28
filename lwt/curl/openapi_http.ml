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

(* Streaming, with ocurl directly: ezcurl's http_stream only gives the
   status and headers after the body. *)

type stream_response = { s_status : int; s_headers : (string * string) list; chunks : string Lwt_stream.t }

let parse_header line =
  match String.index_opt line ':' with
  | Some i -> Some (String.trim (String.sub line 0 i), String.trim (String.sub line (i + 1) (String.length line - i - 1)))
  | None -> None

let send_stream ?body (r : Cloudflare_runtime.http_request) =
  let head, head_w = Lwt.wait () in
  let head_sent = ref false in
  (* Resolve [head] once, from any thread. *)
  let resolve v =
    Lwt_preemptive.run_in_main_dont_wait
      (fun () ->
        if not !head_sent then begin
          head_sent := true;
          Lwt.wakeup_later head_w v
        end;
        Lwt.return ())
      (fun _ -> ())
  in
  (* Chunks, or the error that ended the transfer. Bounded: a slow consumer
     slows the transfer down. *)
  let items, push = Lwt_stream.create_bounded 16 in
  let worker () =
    let c = Curl.init () in
    Fun.protect
      ~finally:(fun () -> Curl.cleanup c)
      (fun () ->
        Curl.set_url c r.url;
        (match r.meth with "GET" -> () | m -> Curl.set_customrequest c m);
        let headers = List.map (fun (k, v) -> k ^ ": " ^ v) r.headers in
        (match (body, r.body) with
        | Some (length, chunks), _ ->
            Curl.set_upload c true;
            Option.iter (Curl.set_infilesize c) length;
            let pending = ref "" in
            (* The next chunk, [""] at the end: curl takes [""] as the end
               of the body, so empty chunks are skipped. *)
            let rec next () =
              Lwt.bind (Lwt_stream.get chunks) (function
                | Some "" -> next ()
                | Some s -> Lwt.return s
                | None -> Lwt.return "")
            in
            Curl.set_readfunction c (fun n ->
                if !pending = "" then pending := Lwt_preemptive.run_in_main next;
                let k = min n (String.length !pending) in
                let out = String.sub !pending 0 k in
                pending := String.sub !pending k (String.length !pending - k);
                out);
            Curl.set_httpheader c (if length = None then "Transfer-Encoding: chunked" :: headers else headers)
        | None, Some b ->
            Curl.set_postfields c b;
            Curl.set_postfieldsize c (String.length b);
            Curl.set_httpheader c headers
        | None, None -> Curl.set_httpheader c headers);
        (* Headers: a status line starts a new response (100 Continue,
           redirects); the blank line ends it. *)
        let status = ref 0 and hs = ref [] in
        Curl.set_headerfunction c (fun line ->
            let l = String.trim line in
            if String.length l >= 5 && String.sub l 0 5 = "HTTP/" then begin
              hs := [];
              status := (match String.split_on_char ' ' l with _ :: code :: _ -> int_of_string code | _ -> 0)
            end
            else if l = "" then (if !status >= 200 then resolve (Ok (!status, List.rev !hs)))
            else Option.iter (fun h -> hs := h :: !hs) (parse_header l);
            String.length line);
        Curl.set_writefunction c (fun data ->
            Lwt_preemptive.run_in_main (fun () -> push#push (Ok data));
            String.length data);
        Curl.perform c;
        resolve (Ok (Curl.get_responsecode c, List.rev !hs)))
  in
  Lwt.async (fun () ->
      Lwt.finalize
        (fun () ->
          Lwt.catch
            (fun () -> Lwt_preemptive.detach worker ())
            (fun e ->
              let msg = match e with Curl.CurlException (_, _, m) -> m | e -> Printexc.to_string e in
              if !head_sent then push#push (Error msg) else Lwt.return (resolve (Error msg))))
        (fun () ->
          push#close;
          Lwt.return ()));
  Lwt.map
    (function
      | Error msg -> Error msg
      | Ok (s_status, s_headers) ->
          let chunks =
            Lwt_stream.map_s (function Ok d -> Lwt.return d | Error m -> Lwt.fail (Failure m)) items
          in
          Ok { s_status; s_headers; chunks })
    head

let now = Unix.gettimeofday
