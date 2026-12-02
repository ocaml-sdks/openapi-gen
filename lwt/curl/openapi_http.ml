(* libcurl (through ocurl), run in Lwt's thread pool. libcurl verifies the
   certificate chain and the host name by default.

   An alternative is openapi-lwt-cohttp (cohttp-lwt-unix). With
   OpenSSL 4 it needs ssl >= 0.8.1: ssl 0.8.0 asks OpenSSL for SSLv3 as the
   minimum protocol of [SSLv23] contexts, which OpenSSL 4 rejects, so
   conduit fails at startup with [Invalid_argument "Failed to set protocol
   version"] (savonet/ocaml-ssl#188, fixed by #189). *)

let () = Curl.global_init Curl.CURLINIT_GLOBALALL

exception Aborted

type response = { status : int; headers : (string * string) list; body : string }
type stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

(* [in_thread f]: [f ()] in a thread of its own. Not Lwt's preemptive pool:
   a transfer occupies its thread for as long as it lasts, and the pool's
   few threads (4 by default) would make other requests wait, with their
   timeouts running. Results come back through [Lwt_preemptive.run_in_main]. *)
let in_thread f =
  let p, w = Lwt.wait () in
  let deliver r =
    Lwt_preemptive.run_in_main (fun () ->
        (match r with Ok v -> Lwt.wakeup_later w v | Stdlib.Error e -> Lwt.wakeup_later_exn w e);
        Lwt.return ())
  in
  ignore (Thread.create (fun () -> deliver (match f () with v -> Ok v | exception e -> Stdlib.Error e)) ());
  p

let parse_header line =
  match String.index_opt line ':' with
  | Some i -> Some (String.trim (String.sub line 0 i), String.trim (String.sub line (i + 1) (String.length line - i - 1)))
  | None -> None

let parse_status_code line =
  match List.filter (( <> ) "") (String.split_on_char ' ' line) with
  | _ :: code :: _ -> Option.value ~default:0 (int_of_string_opt code)
  | _ -> 0

let format_header (k, v) = if v = "" then k ^ ";" else k ^ ": " ^ v

let has_header name headers =
  List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

let perform ?upload ~abort ~on_head ~on_data (r : Openapi_runtime.http_request) =
  let c = Curl.init () in
  Fun.protect
    ~finally:(fun () -> Curl.cleanup c)
    (fun () ->
      Curl.set_url c r.url;
      Curl.set_nosignal c true;
      Curl.set_followlocation c false;
      (* A GET with a body stays a GET (set_postfields would make it a POST). *)
      (match (r.meth, r.body) with "GET", None -> () | m, _ -> Curl.set_customrequest c m);
      let headers = List.map format_header r.headers in
      (match (upload, r.body) with
      | Some (length, next), _ ->
          Curl.set_upload c true;
          Option.iter (fun n -> Curl.set_infilesizelarge c (Int64.of_int n)) length;
          let pending = ref "" in
          Curl.set_readfunction c (fun n ->
              if Atomic.get abort then raise Aborted;
              if !pending = "" then pending := next ();
              let k = min n (String.length !pending) in
              let out = String.sub !pending 0 k in
              pending := String.sub !pending k (String.length !pending - k);
              out);
          Curl.set_httpheader c (if length = None then "Transfer-Encoding: chunked" :: headers else headers)
      | None, Some b ->
          Curl.set_postfields c b;
          Curl.set_postfieldsize c (String.length b);
          Curl.set_httpheader c headers
      | None, None ->
          let headers =
            if (r.meth = "POST" || r.meth = "PUT" || r.meth = "PATCH") && not (has_header "content-length" r.headers)
            then "Content-Length: 0" :: headers
            else headers
          in
          Curl.set_httpheader c headers);
      (* Headers: a status line starts a new response (100 Continue, proxy
         CONNECT); the blank line ends it. Checking [get_responsecode] skips
         proxy [200 Connection established] headers where only
         [get_httpconnectcode] is set. *)
      let status = ref 0 and hs = ref [] in
      Curl.set_headerfunction c (fun line ->
          let l = String.trim line in
          if String.length l >= 5 && String.sub l 0 5 = "HTTP/" then begin
            hs := [];
            status := parse_status_code l
          end
          else if l = "" then (if !status >= 200 && Curl.get_responsecode c >= 200 then on_head (!status, List.rev !hs))
          else Option.iter (fun h -> hs := h :: !hs) (parse_header l);
          String.length line);
      Curl.set_writefunction c (fun data -> if on_data data then String.length data else 0);
      Curl.set_noprogress c false;
      Curl.set_xferinfofunction c (fun _ _ _ _ -> Atomic.get abort);
      Curl.perform c;
      on_head (Curl.get_responsecode c, List.rev !hs))

let send (r : Openapi_runtime.http_request) =
  let p, w = Lwt.task () in
  let abort = Atomic.make false in
  Lwt.on_cancel p (fun () -> Atomic.set abort true);
  Lwt.async (fun () ->
      Lwt.bind
        (in_thread
           (fun () ->
             let head = ref None in
             let buf = Buffer.create 1024 in
             let on_head h = if !head = None then head := Some h in
             let on_data d =
               if Atomic.get abort then false
               else (
                 Buffer.add_string buf d;
                 true)
             in
             match perform ~abort ~on_head ~on_data r with
             | () ->
                 let status, headers = Option.value ~default:(0, []) !head in
                 Ok { status; headers; body = Buffer.contents buf }
             | exception Curl.CurlException (code, _, _) -> Error (Curl.strerror code)
             | exception e -> Error (Printexc.to_string e)))
        (fun res ->
          if Lwt.state p = Lwt.Sleep then Lwt.wakeup_later w res;
          Lwt.return ()));
  p

let sleep = Lwt_unix.sleep

let send_stream ?body (r : Openapi_runtime.http_request) =
  let head, head_w = Lwt.task () in
  let abort = Atomic.make false in
  let aborted, abort_w = Lwt.wait () in
  let cancel () = if not (Atomic.exchange abort true) then Lwt.wakeup_later abort_w () in
  Lwt.on_cancel head cancel;
  let head_sent = ref false in
  let resolve v =
    Lwt_preemptive.run_in_main (fun () ->
        if (not !head_sent) && Lwt.state head = Lwt.Sleep then begin
          head_sent := true;
          Lwt.wakeup_later head_w v
        end;
        Lwt.return ())
  in
  (* Made once: an [Lwt.map] of [aborted] per chunk would add a callback to
     it each time, never removed ([aborted] stays pending for the whole
     transfer): memory growing with the number of chunks. *)
  let aborted_item = Lwt.map (fun () -> `Aborted) aborted in
  let aborted_false = Lwt.map (fun () -> false) aborted in
  (* Chunks, or the error that ended the transfer. Bounded: a slow consumer
     slows the transfer down. *)
  let items, push = Lwt_stream.create_bounded 16 in
  let upload =
    Option.map
      (fun (length, chunks) ->
        ( length,
          fun () ->
            if Atomic.get abort then raise Aborted;
            match
              Lwt_preemptive.run_in_main (fun () ->
                  if Atomic.get abort then Lwt.return `Aborted
                  else
                    let rec next () =
                      Lwt.bind
                        (Lwt.pick
                           [
                             Lwt.map (fun x -> `Item x) (Lwt_stream.get chunks);
                             aborted_item;
                           ])
                        (function
                          | `Aborted -> Lwt.return `Aborted
                          | `Item (Some "") -> next ()
                          | `Item (Some s) -> Lwt.return (`Chunk s)
                          | `Item None -> Lwt.return `Eof)
                    in
                    next ())
            with
            | `Aborted -> raise Aborted
            | `Eof -> ""
            | `Chunk s -> s ))
      body
  in
  let on_data data =
    if Atomic.get abort then false
    else
      Lwt_preemptive.run_in_main (fun () ->
          if Atomic.get abort then Lwt.return false
          else Lwt.pick [ Lwt.map (fun () -> true) (push#push (Ok data)); aborted_false ])
  in
  let worker () = perform ?upload ~abort ~on_head:(fun h -> resolve (Ok h)) ~on_data r in
  Lwt.async (fun () ->
      Lwt.finalize
        (fun () ->
          Lwt.catch
            (fun () -> in_thread worker)
            (fun e ->
              let msg = match e with Curl.CurlException (code, _, _) -> Curl.strerror code | e -> Printexc.to_string e in
              if !head_sent then
                if Atomic.get abort then Lwt.return ()
                else Lwt.pick [ push#push (Error msg); aborted ]
              else (
                if Lwt.state head = Lwt.Sleep then begin
                  head_sent := true;
                  Lwt.wakeup_later head_w (Error msg)
                end;
                Lwt.return ())))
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
          Ok { s_status; s_headers; chunks; abort = cancel })
    head

let now = Unix.gettimeofday
