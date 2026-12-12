(* The libcurl side of openapi-lwt-curl and openapi-async, copied into
   both libraries (copy_files). A source file rather than a library, so
   that neither package depends on another; each library gets its own copy,
   hence its own worker (an Lwt and an Async runner can live in one
   program).

   One multi handle per process (per library), owned by one worker thread,
   started at the first request: its connections, DNS cache and TLS
   sessions are shared by all the requests, which reuse connections
   (keep-alive) and share HTTP/2 connections (multiplexing). Per process
   rather than per client: the runners have no client object to hang a
   handle on, and a bigger pool reuses more.

   Threads: the worker alone calls libcurl on a transfer once it is
   started (add, remove, pause, getinfo, cleanup); libcurl calls the
   transfer's callbacks in the worker. Other threads (the event loop)
   queue commands and wake the worker through a pipe that [Multi.poll]
   watches (ocurl has no [curl_multi_wakeup]). The worker hands events back
   to the event loop with the backend's [post], which must not block: the
   worker never waits for the event loop, so that a busy loop cannot stall
   the transfers, and [at_exit] can join it.

   Backpressure: a response body is handed over in chunks, at most
   [window] of them not yet consumed (acknowledged) by the reader; past
   that, the write callback pauses the transfer
   ([CURL_WRITEFUNC_PAUSE]), and the acknowledgement that brings it back
   under the window resumes it. A request body is pulled from the event
   loop one chunk at a time; the read callback pauses the upload until the
   chunk comes ([CURL_READFUNC_PAUSE]).

   After [fork], the child starts a new worker at its first request: the
   inherited multi handle is left alone (its sockets are the parent's). *)

let () = Curl.global_init Curl.CURLINIT_GLOBALALL

(* The message of a failed transfer. *)
let error_message = function
  | Curl.CurlException (code, _, _) -> Curl.strerror code
  | Failure m -> m
  | e -> Printexc.to_string e

let parse_header line =
  match String.index_opt line ':' with
  | Some i ->
      Some
        ( String.trim (String.sub line 0 i),
          String.trim (String.sub line (i + 1) (String.length line - i - 1)) )
  | None -> None

let parse_status_code line =
  match List.filter (( <> ) "") (String.split_on_char ' ' line) with
  | _ :: code :: _ -> Option.value ~default:0 (int_of_string_opt code)
  | _ -> 0

let format_header (k, v) = if v = "" then k ^ ";" else k ^ ": " ^ v

let has_header name headers =
  List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

(* Methods that may be sent twice (RFC 9110, 9.2.2). *)
let idempotent_method = function
  | "GET" | "HEAD" | "PUT" | "DELETE" | "OPTIONS" -> true
  | _ -> false

(* What the event loop gives for the next chunk of a request body. *)
type chunk = Chunk of string | End | Failed

(* The chunks of a response body handed over and not yet acknowledged, at
   most. *)
let window = 16

(* Idle connections kept open for reuse. *)
let max_idle_connections = 32

module Make (Loop : sig
  val post : (unit -> unit) -> unit
  (** [post f] runs [f ()] in the event loop, soon; called from any thread,
      it must not block. Successive calls run in order. *)

  val error : exn -> unit
  (** An exception raised by a function run with [post]. *)
end) =
struct
  type state = New | Active | Done

  type upload = {
    length : int option;
    pull : (chunk -> unit) -> unit;
    mutable pending : string;
    mutable off : int;
    mutable taken : int;
    mutable eof : bool;
    mutable failed : bool;
    mutable requested : bool;  (** A [pull] is under way. *)
  }

  type transfer = {
    easy : Curl.t;
    worker : worker;
    cancelled : bool Atomic.t;
    upload : upload option;
    on_head : int * (string * string) list -> unit;
    on_done : (unit, string) result -> unit;
    (* The worker's. *)
    mutable state : state;
    mutable recv_paused : bool;
    mutable send_paused : bool;
    mutable failure : string option;  (** Why a callback aborted it. *)
    mutable status : int;
    mutable headers : (string * string) list;  (** Reversed. *)
    (* Shared with the event loop, under [lock]. *)
    lock : Mutex.t;
    mutable unacked : int;
    mutable blocked : bool;  (** Paused for want of acknowledgements. *)
  }

  and command =
    | Add of transfer
    | Cancel of transfer
    | Resume of transfer
    | Upload of transfer * chunk
    | Stop

  and worker = {
    pid : int;
    mt : Curl.Multi.mt;
    lock_w : Mutex.t;
    commands : command Queue.t;
    mutable signalled : bool;  (** A byte is in the pipe (under [lock_w]). *)
    wake_r : Unix.file_descr;
    wake_w : Unix.file_descr;
    (* The worker's. *)
    active : (Curl.t, transfer) Hashtbl.t;
    mutable outbox : (unit -> unit) list;  (** Reversed. *)
    mutable stopped : bool;
    mutable thread : Thread.t option;
  }

  (* From the event loop (or any thread). In a forked child, the parent's
     worker does not exist: its commands are dropped. *)
  let submit w c =
    if w.pid = Unix.getpid () then begin
      Mutex.lock w.lock_w;
      Queue.add c w.commands;
      let wake = not w.signalled in
      w.signalled <- true;
      Mutex.unlock w.lock_w;
      if wake then
        try ignore (Unix.single_write w.wake_w (Bytes.make 1 '!') 0 1)
        with
        | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _)
        ->
          ()
    end

  (* The rest runs in the worker, but [start] and [abort]. *)

  let emit w f = w.outbox <- f :: w.outbox

  let flush w =
    match w.outbox with
    | [] -> ()
    | jobs ->
        w.outbox <- [];
        let jobs = List.rev jobs in
        Loop.post (fun () ->
            List.iter (fun f -> try f () with e -> Loop.error e) jobs)

  let aborted_message = Curl.strerror Curl.CURLE_ABORTED_BY_CALLBACK

  let finish t result =
    t.state <- Done;
    (match result with
    | Ok () ->
        let code = try Curl.get_responsecode t.easy with _ -> t.status in
        let head = (code, List.rev t.headers) in
        emit t.worker (fun () -> t.on_head head)
    | Error _ -> ());
    (try Curl.cleanup t.easy with _ -> ());
    emit t.worker (fun () -> t.on_done result)

  (* Stop [t] now, failing with [msg]. *)
  let kill t msg =
    match t.state with
    | Active ->
        (try Curl.Multi.remove t.worker.mt t.easy with _ -> ());
        Hashtbl.remove t.worker.active t.easy;
        finish t (Error msg)
    | New -> finish t (Error msg)
    | Done -> ()

  (* Tell libcurl the pause state of [t] (both directions at once). *)
  let set_pause t =
    let dirs =
      (if t.send_paused then [ Curl.PAUSE_SEND ] else [])
      @ if t.recv_paused then [ Curl.PAUSE_RECV ] else []
    in
    try Curl.pause t.easy dirs with e -> kill t (error_message e)

  let resume_recv t =
    if t.state = Active && t.recv_paused then begin
      t.recv_paused <- false;
      set_pause t
    end

  let resume_send t =
    if t.state = Active && t.send_paused then begin
      t.send_paused <- false;
      set_pause t
    end

  let run_command w = function
    | Stop -> w.stopped <- true
    | Add t -> (
        if Atomic.get t.cancelled then kill t aborted_message
        else
          match Curl.Multi.add w.mt t.easy with
          | () ->
              t.state <- Active;
              Hashtbl.replace w.active t.easy t
          | exception e -> kill t (error_message e))
    | Cancel t -> kill t aborted_message
    | Resume t -> resume_recv t
    | Upload (t, c) -> (
        match (t.state, t.upload) with
        | Active, Some u ->
            u.requested <- false;
            (match c with
            | Chunk s -> (
                u.pending <- s;
                u.off <- 0;
                u.taken <- u.taken + String.length s;
                (* curl would send only the first [length] bytes: a longer
                   body fails, as with the other backends. *)
                match u.length with
                | Some l when u.taken > l ->
                    t.failure <-
                      Some
                        (Printf.sprintf
                           "upload body longer than its length (%d bytes)" l);
                    u.failed <- true
                | _ -> ())
            | End -> (
                (* A body shorter than its length fails at once too: libcurl
                   8.5, Ubuntu 24.04's, would wait for the rest until the
                   timeout. *)
                match u.length with
                | Some l when u.taken < l ->
                    t.failure <-
                      Some
                        (Printf.sprintf
                           "upload body shorter than its length (%d bytes)" l);
                    u.failed <- true
                | _ -> u.eof <- true)
            | Failed -> u.failed <- true);
            resume_send t
        | _ -> ())

  let take_commands w =
    (* Empty the pipe first: a command queued after the swap below writes
       a new byte. *)
    let buf = Bytes.create 64 in
    let rec drain () =
      match Unix.read w.wake_r buf 0 64 with
      | 64 -> drain ()
      | _ -> ()
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> drain ()
    in
    drain ();
    Mutex.lock w.lock_w;
    w.signalled <- false;
    let cs = Queue.create () in
    Queue.transfer w.commands cs;
    Mutex.unlock w.lock_w;
    cs

  let rec reap w =
    match Curl.Multi.remove_finished w.mt with
    | None -> ()
    | Some (easy, code) ->
        (match Hashtbl.find_opt w.active easy with
        | Some t ->
            Hashtbl.remove w.active easy;
            if code = Curl.CURLE_OK then finish t (Ok ())
            else
              finish t
                (Error
                   (match t.failure with
                   | Some m -> m
                   | None -> Curl.strerror code))
        | None -> ());
        reap w

  let run w =
    let wake = Curl.Multi.waitfd w.wake_r [ Curl.Multi.CURL_WAIT_POLLIN ] in
    while not w.stopped do
      (try
         Queue.iter (run_command w) (take_commands w);
         if not w.stopped then begin
           ignore (Curl.Multi.perform w.mt);
           reap w;
           flush w;
           (* libcurl shortens the wait to its own next timeout. *)
           ignore (Curl.Multi.poll ~timeout_ms:30_000 ~extra_fds:[ wake ] w.mt)
         end
       with e ->
         (* The multi handle failed: fail every transfer rather than leave
            them hanging. *)
         let msg = error_message e in
         List.iter
           (fun t -> kill t msg)
           (Hashtbl.fold (fun _ t l -> t :: l) w.active []);
         Thread.delay 0.05);
      flush w
    done

  (* The worker's wake-up channel: a pipe, except on Windows, where
     [Unix.set_nonblock] and libcurl's poll take sockets only. There, two
     connected sockets on 127.0.0.1, checked to be each other's peer, so
     that another program that connects first is not taken for ours. *)
  let wake_channel () =
    if not Sys.win32 then Unix.pipe ~cloexec:true ()
    else
      let l = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
      Fun.protect
        ~finally:(fun () -> Unix.close l)
        (fun () ->
          Unix.bind l (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
          Unix.listen l 1;
          let w = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
          Unix.connect w (Unix.getsockname l);
          let r, peer = Unix.accept ~cloexec:true l in
          if peer <> Unix.getsockname w then (
            Unix.close r;
            Unix.close w;
            failwith "Openapi_curl: another program connected to the worker")
          else (
            Unix.setsockopt w Unix.TCP_NODELAY true;
            (r, w)))

  let create_worker () =
    let mt = Curl.Multi.create () in
    Curl.Multi.setopt mt
      (Curl.Multi.CURLMOPT_PIPELINING [ Curl.Multi.PIPE_MULTIPLEX ]);
    Curl.Multi.setopt mt (Curl.Multi.CURLMOPT_MAXCONNECTS max_idle_connections);
    let wake_r, wake_w = wake_channel () in
    Unix.set_nonblock wake_r;
    Unix.set_nonblock wake_w;
    let w =
      {
        pid = Unix.getpid ();
        mt;
        lock_w = Mutex.create ();
        commands = Queue.create ();
        signalled = false;
        wake_r;
        wake_w;
        active = Hashtbl.create 16;
        outbox = [];
        stopped = false;
        thread = None;
      }
    in
    w.thread <- Some (Thread.create run w);
    w

  let current = ref None

  (* Stop the worker at exit, before the C runtime (OpenSSL's cleanup)
     goes away under it. It never waits for the event loop, so the join
     returns at once. *)
  let () =
    at_exit (fun () ->
        match !current with
        | Some w when w.pid = Unix.getpid () -> (
            current := None;
            submit w Stop;
            match w.thread with Some th -> Thread.join th | None -> ())
        | _ -> ())

  (* From the event loop. *)
  let worker () =
    match !current with
    | Some w when w.pid = Unix.getpid () -> w
    | _ ->
        let w = create_worker () in
        current := Some w;
        w

  type t = transfer

  (* [start r] starts the transfer of [r], from the event loop. In the
     event loop, in order: [on_head] gets the final status and headers
     (maybe twice: the second time at the end); [on_data] each chunk of the
     body, with a function to call once it is consumed; [on_done] the
     outcome, once. [upload]: the optional length of the request body, and
     a function that gets its next chunk and passes it on (once per
     call). [idempotent]: whether the request may be sent twice (the
     runner's notion, Openapi_runner.Retry.prepare: by its method, the
     caller's or operation's say, an idempotency key, or rules that retry
     every method); by default, whether its method is idempotent. *)
  let start ?upload ?idempotent ?(decode = false) ~on_head ~on_data ~on_done
      (r : Openapi_runner.http_request) =
    let w = worker () in
    let easy = Curl.init () in
    let t =
      {
        easy;
        worker = w;
        cancelled = Atomic.make false;
        upload =
          Option.map
            (fun (length, pull) ->
              {
                length;
                pull;
                pending = "";
                off = 0;
                taken = 0;
                eof = false;
                failed = false;
                requested = false;
              })
            upload;
        on_head;
        on_done;
        state = New;
        recv_paused = false;
        send_paused = false;
        failure = None;
        status = 0;
        headers = [];
        lock = Mutex.create ();
        unacked = 0;
        blocked = false;
      }
    in
    let ack () =
      Mutex.lock t.lock;
      t.unacked <- t.unacked - 1;
      (* Half the window, so that a slow reader does not pause and resume
         the transfer at each chunk. *)
      let resume = t.blocked && t.unacked <= window / 2 in
      if resume then t.blocked <- false;
      Mutex.unlock t.lock;
      if resume then submit w (Resume t)
    in
    match
      Curl.set_url easy r.url;
      Curl.set_nosignal easy true;
      Curl.set_followlocation easy false;
      (* HTTP and HTTPS only (not file://, ...), also if a redirect were
         ever followed by curl (the runners follow them, see
         Openapi_runner.Redirect). *)
      Curl.set_protocols easy [ Curl.CURLPROTO_HTTP; Curl.CURLPROTO_HTTPS ];
      Curl.set_redirprotocols easy [ Curl.CURLPROTO_HTTP; Curl.CURLPROTO_HTTPS ];
      (* Requests started together wait for the first connection to know
         whether it multiplexes (HTTP/2), rather than open one each. *)
      Curl.set_pipewait easy true;
      (* With [decode], compressed responses, in every encoding libcurl
         knows (Accept-Encoding), decoded: the body handed over is the
         decoded one, longer than the Content-Length, which nothing
         compares. Without, the body is the bytes as sent, as a download
         needs (a checksum, a Range). *)
      if decode then Curl.set_encoding easy Curl.CURL_ENCODING_ANY;
      (* When a reused connection turns out to be dead (closed by the
         server as the request went), libcurl sends the request again on
         another, unseen by the runners' retry rules. So a request that
         must not be sent twice goes on a new connection (which may be
         reused afterwards). So does a streamed body, which libcurl could
         not send again (no rewinding a stream: "Send failed since
         rewinding of the data stream failed"). *)
      let idempotent =
        match idempotent with Some b -> b | None -> idempotent_method r.meth
      in
      if upload <> None || not idempotent then Curl.set_freshconnect easy true;
      (* A GET with a body stays a GET (set_postfields would make it a POST). *)
      (match (r.meth, r.body) with
      | "GET", None -> ()
      | m, _ -> Curl.set_customrequest easy m);
      let headers = List.map format_header r.headers in
      (match (t.upload, r.body) with
      | Some u, _ ->
          Curl.set_upload easy true;
          Option.iter
            (fun n -> Curl.set_infilesizelarge easy (Int64.of_int n))
            u.length;
          Curl.set_readfunction2 easy (fun n ->
              if Atomic.get t.cancelled || u.failed then Curl.Abort
              else if u.off < String.length u.pending then begin
                let k = min n (String.length u.pending - u.off) in
                let s = String.sub u.pending u.off k in
                u.off <- u.off + k;
                Curl.Proceed s
              end
              else if u.eof then Curl.Proceed ""
              else begin
                if not u.requested then begin
                  u.requested <- true;
                  emit w (fun () -> u.pull (fun c -> submit w (Upload (t, c))))
                end;
                t.send_paused <- true;
                Curl.Pause
              end);
          Curl.set_httpheader easy
            (if u.length = None then "Transfer-Encoding: chunked" :: headers
             else headers)
      | None, Some b ->
          Curl.set_postfields easy b;
          Curl.set_postfieldsize easy (String.length b);
          Curl.set_httpheader easy headers
      | None, None ->
          let headers =
            if
              (r.meth = "POST" || r.meth = "PUT" || r.meth = "PATCH")
              && not (has_header "content-length" r.headers)
            then "Content-Length: 0" :: headers
            else headers
          in
          Curl.set_httpheader easy headers);
      (* Headers: a status line starts a new response (100 Continue, proxy
         CONNECT); the blank line ends it. Checking [get_responsecode] skips
         proxy [200 Connection established] headers where only
         [get_httpconnectcode] is set. *)
      Curl.set_headerfunction easy (fun line ->
          let l = String.trim line in
          if String.length l >= 5 && String.sub l 0 5 = "HTTP/" then begin
            t.headers <- [];
            t.status <- parse_status_code l
          end
          else if l = "" then
            begin if t.status >= 200 && Curl.get_responsecode easy >= 200 then begin
              let head = (t.status, List.rev t.headers) in
              emit w (fun () -> on_head head)
            end
            end
          else
            Option.iter (fun h -> t.headers <- h :: t.headers) (parse_header l);
          String.length line);
      (* A chunk handed back with [Pause] comes again on resuming. *)
      Curl.set_writefunction2 easy (fun data ->
          if Atomic.get t.cancelled then Curl.Abort
          else begin
            Mutex.lock t.lock;
            if t.unacked >= window then begin
              t.blocked <- true;
              Mutex.unlock t.lock;
              t.recv_paused <- true;
              Curl.Pause
            end
            else begin
              t.unacked <- t.unacked + 1;
              Mutex.unlock t.lock;
              emit w (fun () -> on_data data ack);
              Curl.proceed
            end
          end)
    with
    | () ->
        submit w (Add t);
        t
    | exception e ->
        (try Curl.cleanup easy with _ -> ());
        t.state <- Done;
        let msg = error_message e in
        Loop.post (fun () -> on_done (Error msg));
        t

  (* Stop [t] now (from the event loop); [on_done] then gets an error,
     unless it has already run. Idempotent. *)
  let abort t =
    if not (Atomic.exchange t.cancelled true) then submit t.worker (Cancel t)
end
