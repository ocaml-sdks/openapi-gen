(* libcurl (through ocurl): the transfers of the whole program share one
   multi handle, driven by a worker thread (Openapi_curl), so they reuse
   connections and multiplex HTTP/2 ones. libcurl verifies the certificate
   chain and the host name by default; only HTTP and HTTPS are allowed.

   An alternative is openapi-lwt-cohttp (cohttp-lwt-unix). With
   OpenSSL 4 it needs ssl >= 0.8.1: ssl 0.8.0 asks OpenSSL for SSLv3 as the
   minimum protocol of [SSLv23] contexts, which OpenSSL 4 rejects, so
   conduit fails at startup with [Invalid_argument "Failed to set protocol
   version"] (savonet/ocaml-ssl#188, fixed by #189). *)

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

(* The worker's events come back through Lwt_preemptive's queue (one
   notification per batch). *)
module Curl_transfer = Openapi_curl.Make (struct
  let post f =
    Lwt_preemptive.run_in_main_dont_wait
      (fun () ->
        f ();
        Lwt.return ())
      (fun e -> !Lwt.async_exception_hook e)

  let error e = !Lwt.async_exception_hook e
end)

let times_attempts = false

let send ?idempotent ?decode ?timeout:_ (r : Openapi_runner.http_request) =
  let p, w = Lwt.task () in
  let head = ref None and buf = Buffer.create 1024 in
  let t =
    Curl_transfer.start ?idempotent ?decode
      ~on_head:(fun h -> if !head = None then head := Some h)
      ~on_data:(fun d ack ->
        Buffer.add_string buf d;
        ack ())
      ~on_done:(fun res ->
        if Lwt.state p = Lwt.Sleep then
          Lwt.wakeup_later w
            (match res with
            | Ok () ->
                let status, headers = Option.value ~default:(0, []) !head in
                Ok { status; headers; body = Buffer.contents buf }
            | Error m -> Error m))
      r
  in
  Lwt.on_cancel p (fun () -> Curl_transfer.abort t);
  p

let sleep = Lwt_unix.sleep

let send_stream ?idempotent ?timeout:_ ?body (r : Openapi_runner.http_request) =
  let head, head_w = Lwt.task () in
  let head_sent = ref false and stopped = ref false in
  let aborted, abort_w = Lwt.wait () in
  let t = ref None in
  let cancel () =
    if not !stopped then begin
      stopped := true;
      if Lwt.is_sleeping aborted then Lwt.wakeup_later abort_w ();
      Option.iter Curl_transfer.abort !t
    end
  in
  Lwt.on_cancel head cancel;
  let send_head v =
    if (not !head_sent) && Lwt.state head = Lwt.Sleep then begin
      head_sent := true;
      Lwt.wakeup_later head_w v
    end
  in
  (* Made once: an [Lwt.map] of [aborted] per chunk would add a callback to
     it each time, never removed ([aborted] stays pending for the whole
     transfer): memory growing with the number of chunks. *)
  let aborted_item = Lwt.map (fun () -> `Aborted) aborted in
  (* Chunks with their acknowledgement, or the error that ended the
     transfer. The worker hands over at most Openapi_curl.window chunks
     not yet read: a slow consumer slows the transfer down. *)
  let items, push = Lwt_stream.create () in
  let upload =
    Option.map
      (fun (length, chunks) ->
        ( length,
          fun k ->
            let rec next () =
              Lwt.bind
                (Lwt.pick
                   [
                     Lwt.map (fun x -> `Item x) (Lwt_stream.get chunks);
                     aborted_item;
                   ])
                (function
                  | `Aborted -> Lwt.return ()
                  | `Item (Some "") -> next ()
                  | `Item (Some s) -> Lwt.return (k (Openapi_curl.Chunk s))
                  | `Item None -> Lwt.return (k Openapi_curl.End))
            in
            Lwt.async (fun () ->
                Lwt.catch next (function
                  | Lwt.Canceled -> Lwt.return ()
                  | _ -> Lwt.return (k Openapi_curl.Failed))) ))
      body
  in
  let on_data d ack = if !stopped then ack () else push (Some (Ok (d, ack))) in
  let on_done res =
    (* A pull still waiting on the body (the response came first) stops. *)
    if Lwt.is_sleeping aborted then Lwt.wakeup_later abort_w ();
    if !head_sent then begin
      (match res with
      | Error m when not !stopped -> push (Some (Error m))
      | _ -> ());
      push None
    end
    else begin
      (match res with Error m -> send_head (Error m) | Ok () -> ());
      push None
    end
  in
  t :=
    Some
      (Curl_transfer.start ?upload ?idempotent
         ~on_head:(fun h -> send_head (Ok h))
         ~on_data ~on_done r);
  if !stopped then Option.iter Curl_transfer.abort !t;
  Lwt.map
    (function
      | Error msg -> Error msg
      | Ok (s_status, s_headers) ->
          let chunks =
            Lwt_stream.map_s
              (function
                | Ok (d, ack) ->
                    ack ();
                    Lwt.return d
                | Error m -> Lwt.fail (Failure m))
              items
          in
          Ok { s_status; s_headers; chunks; abort = cancel })
    head

let now = Unix.gettimeofday
