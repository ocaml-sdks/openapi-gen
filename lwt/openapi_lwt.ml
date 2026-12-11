module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let ( let* ) = Lwt.bind

type retry = R.Retry.t = {
  max_retries : int;
  initial_delay : float;
  max_delay : float;
  max_retry_after : float;
  rate_limit_delay : float option;
  max_elapsed : float option;
}

let default_retry = R.Retry.default
let no_retry = R.Retry.none

let with_timeout timeout p =
  Lwt.pick
    [
      p;
      Lwt.map
        (fun () -> Stdlib.Error `Timeout)
        (Openapi_http.sleep (Float.max 0. timeout));
    ]

(* Reporting to the log function (Openapi_runner.Log). *)
let report log event = match log with Some f -> f (event ()) | None -> ()
let error_msg = function Failure m -> m | e -> Printexc.to_string e

(* The base URL: given, or the API's (see Make). *)
let need_base_url base_url op =
  match R.request_base_url ?override:base_url ~default:None op with
  | Some u -> u
  | None -> invalid_arg "Openapi_lwt: no base URL (pass ~base_url)"

let no_on_retry ~attempt:_ ~delay:_ _ = ()

(* A client's credentials provider. *)
type credentials =
  ?rejected:(string * string) list -> unit -> (string * string) list Lwt.t

(* An operation's request, as sent at every attempt (with its idempotency
   key), and whether it is idempotent. *)
let prepare ?(headers = []) ~rules ?idempotent ~base_url ~agent ?user_agent
    ~auth op =
  Lwt.wrap (fun () ->
      let op = R.add_headers headers op in
      R.Retry.prepare ~rules ?idempotent op
        (R.to_http
           ~base_url:(need_base_url base_url op)
           ~agent ?user_agent ~auth op))

module L = R.Loop (struct
  type 'a t = 'a Lwt.t

  let return = Lwt.return
  let bind = Lwt.bind
  let fail = Lwt.fail
end)

(* Pacing (Openapi_runner.Pacing): pools of nothing as semaphores. *)
type limiter = {
  pacing : R.Pacing.t;
  all : unit Lwt_pool.t option;
  mutations : unit Lwt_pool.t option;
  schedule : R.Pacing.schedule;
}

let make_limiter (pacing : R.Pacing.t) =
  let pool n = Lwt_pool.create n (fun () -> Lwt.return ()) in
  {
    pacing;
    all = Option.map pool pacing.max_concurrent;
    mutations = Option.map pool pacing.max_concurrent_mutations;
    schedule = R.Pacing.schedule ();
  }

(* [pace lim ~mutation f]: [f ()] once [lim] allows a request: a mutation
   waits for its own slot and its start, then any request for a slot. *)
let pace lim ~mutation f =
  let use pool f =
    match pool with None -> f () | Some p -> Lwt_pool.use p f
  in
  if mutation then
    use lim.mutations (fun () ->
        let d =
          R.Pacing.reserve lim.pacing lim.schedule ~now:(Openapi_http.now ())
        in
        if d > 0. then Lwt.bind (Openapi_http.sleep d) (fun () -> use lim.all f)
        else use lim.all f)
  else use lim.all f

(* Whether an upload is a mutation, for pacing: as its operation says,
   else by its method. *)
let upload_mutation (op : _ R.op) meth =
  match op.mutation with Some m -> m | None -> R.Pacing.mutating meth

(* The names of a call's headers, which a credentials provider's do not
   replace. *)
let keep headers = List.map fst (Option.value headers ~default:[])

(* The retry and redirect loop (Openapi_runner.Loop). *)
let loop ?mutation ?cache ?on_response ?provider ?headers ~log ~retry ~rules
    ~idempotent ~on_retry ?verdict ~follow ~auth ~limiter request once =
  L.run ?cache ?on_response ?provider ~keep:(keep headers) ?mutation ~log ~retry
    ~rules ~idempotent ~on_retry ?verdict ~follow
    ~credentials:(R.Redirect.credentials auth)
    ~now:Openapi_http.now ~sleep:Openapi_http.sleep ~pace:(pace limiter) request
    once

(* One attempt's exchange: [`Response] or [`Failed] (transport). *)
let send_once ?decode ~idempotent ~timeout request =
  let* result =
    with_timeout timeout
      (Lwt.map
         (Result.map_error (fun m -> `Transport m))
         (Openapi_http.send ?decode ~idempotent request))
  in
  match result with
  | Stdlib.Error `Timeout ->
      Lwt.return (Stdlib.Error (R.Retry.timed_out timeout))
  | Stdlib.Error (`Transport msg) -> Lwt.return (Stdlib.Error (R.Transport msg))
  | Ok r -> Lwt.return (Ok r)

let run_with_log ?provider ?base_url ?(timeout = 60.) ?(retry = default_retry)
    ?idempotent ?follow_redirects ?headers ?on_response ?cache
    ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent ?user_agent
    ~auth op =
  let* request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  let follow = Option.value follow_redirects ~default:(R.Redirect.follows op) in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?cache ?on_response
    ~log ~retry ~rules ~idempotent ~on_retry ?verdict ~follow ~auth ~limiter
    request
    (fun ~attempt:_ ~time_left ~response:_ ~received ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      let* r =
        (* Decoded (JSON): compressed if the backend can. *)
        send_once ~decode:true ~idempotent ~timeout request
      in
      match r with
      | Stdlib.Error e -> Lwt.return (L.Failed (e, R.Retry.transport))
      | Ok { Openapi_http.status; headers; body } -> (
          (* The response to decode: the cache's on a 304 it answers. *)
          let effective_status, effective_headers, body =
            received ~status ~headers body
          in
          match redirect ~status ~headers with
          | Some next -> Lwt.return (L.Redirect (status, next))
          | None -> (
              let status = effective_status and headers = effective_headers in
              match
                R.Retry.decode ~rules ~now:(Openapi_http.now ()) ~headers op
                  ~status body
              with
              | `Ok v -> Lwt.return (L.Done v)
              | `Error (e, verdict) -> Lwt.return (L.Failed (e, verdict)))))

let lowercase_headers = List.map (fun (k, v) -> (String.lowercase_ascii k, v))

let exchange_with_log ?provider ?base_url ?(timeout = 60.)
    ?(retry = default_retry) ?idempotent ?(follow_redirects = false) ?headers
    ?on_response ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent
    ?user_agent ~auth op =
  let* request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?on_response ~log
    ~retry ~rules ~idempotent ~on_retry ?verdict ~follow:follow_redirects ~auth
    ~limiter request
    (fun ~attempt:_ ~time_left ~response ~received:_ ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      let* r = send_once ~idempotent ~timeout request in
      match r with
      | Stdlib.Error e -> Lwt.return (L.Failed (e, R.Retry.transport))
      | Ok { Openapi_http.status; headers; body } -> (
          response ~status ~headers ~body:(Some body);
          match redirect ~status ~headers with
          | Some next -> Lwt.return (L.Redirect (status, next))
          | None ->
              Lwt.return
                (L.Done { R.status; headers = lowercase_headers headers; body })
          ))

let fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth f acc op =
  let rec loop sent acc op =
    Lwt.bind
      (run_with_log ?provider ?base_url ?timeout ?retry ?idempotent
         ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
         ~limiter ~rules ~log ~agent ?user_agent ~auth op) (fun page ->
        Lwt.bind (f acc page) (fun acc ->
            match R.follow_page sent op page with
            | Some (op, sent) -> loop sent acc op
            | None -> Lwt.return acc))
  in
  loop (R.first_page op) acc op

let all_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth op =
  Lwt.map
    (fun l -> List.concat (List.rev l))
    (fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
       ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
       ~limiter ~rules ~log ~agent ?user_agent ~auth
       (fun acc (p : _ R.page) -> Lwt.return (p.items :: acc))
       [] op)

(* Streaming *)

type download = {
  status : int;
  headers : (string * string) list;
  body : string Lwt_stream.t;
  close : unit -> unit;
}

type ('i, 'r) reader = { next : unit -> 'i option Lwt.t; result : unit -> 'r }

let transport_errors s =
  Lwt_stream.from (fun () ->
      Lwt.catch
        (fun () -> Lwt_stream.get s)
        (function
          | Lwt.Canceled -> Lwt.fail Lwt.Canceled
          | R.Error _ as e -> Lwt.fail e
          | e -> Lwt.fail (R.Error (R.Transport (error_msg e)))))

(* A watchdog: [fired] is resolved, and [on_fire] called, once [touch] has
   not been called for [idle] seconds, or at [until] at the latest; [stop]
   disarms it. While [active ()] is false, the idle time does not count. *)
type watchdog = {
  touch : unit -> unit;
  stop : unit -> unit;
  fired : unit Lwt.t;
}

let watchdog ~idle ?(until = infinity) ?(active = fun () -> true) ~on_fire () =
  let last = ref (Openapi_http.now ()) and stopped = ref false in
  let fired, fire = Lwt.wait () and stop_p, stop_w = Lwt.wait () in
  let stop () =
    if not !stopped then begin
      stopped := true;
      Lwt.wakeup_later stop_w ()
    end
  in
  let rec loop () =
    if !stopped then Lwt.return ()
    else
      let now = Openapi_http.now () in
      if not (active ()) then last := now;
      let remaining = Float.min (idle -. (now -. !last)) (until -. now) in
      if remaining <= 0. then begin
        stop ();
        on_fire ();
        Lwt.wakeup_later fire ();
        Lwt.return ()
      end
      else Lwt.bind (Lwt.pick [ Openapi_http.sleep remaining; stop_p ]) loop
  in
  Lwt.async loop;
  { touch = (fun () -> last := Openapi_http.now ()); stop; fired }

(* [chunks], read under a watchdog: when nothing happens for [idle] seconds
   (no data arrives while a read waits, or no read is made), the transfer is
   aborted and reads fail with a timeout, never end; so too once [deadline]
   passes, with its error. [close] aborts it at once; reads then fail. With
   [~only_reads:true], the time when no read is made does not count: a
   stream's reader may take its time between two items. *)
let watched ~idle ?deadline ?(only_reads = false) ~abort chunks =
  let waiting = ref false in
  let failure = ref None in
  let fail_with e =
    if !failure = None then failure := Some e;
    abort ()
  in
  let w =
    watchdog ~idle
      ?until:(Option.map R.Deadline.at deadline)
      ~active:(fun () -> (not only_reads) || !waiting)
      ~on_fire:(fun () ->
        let now = Openapi_http.now () in
        fail_with
          (R.Error
             (match deadline with
             | Some d when R.Deadline.passed deadline ~now ->
                 R.Deadline.error d ~now
             | _ -> R.Retry.timed_out idle)))
      ()
  in
  let closed, close_w = Lwt.wait () in
  let close () =
    if !failure = None then begin
      fail_with (R.Error (R.Transport "download closed"));
      Lwt.wakeup_later close_w ()
    end;
    w.stop ()
  in
  let fail () =
    match !failure with Some e -> Lwt.fail e | None -> assert false
  in
  (* Made once: an [Lwt.map] of [w.fired] or [closed] per read would add a
     callback to them each time, never removed (they stay pending for the
     whole transfer): memory growing with the number of chunks. *)
  let stop = Lwt.map (fun () -> `Stop) (Lwt.choose [ w.fired; closed ]) in
  let body =
    Lwt_stream.from (fun () ->
        if !failure <> None then fail ()
        else begin
          w.touch ();
          waiting := true;
          Lwt.bind
            (Lwt.pick
               [ Lwt.map (fun c -> `Chunk c) (Lwt_stream.get chunks); stop ])
            (fun r ->
              waiting := false;
              match r with
              (* An abort can end or break the backend's stream before
                 [fired] or [closed] is seen: what follows an abort is
                 never data, nor the end. *)
              | `Stop -> fail ()
              | `Chunk _ when !failure <> None -> fail ()
              | `Chunk None ->
                  w.stop ();
                  Lwt.return None
              | `Chunk (Some c) ->
                  w.touch ();
                  Lwt.return (Some c))
        end)
  in
  let body =
    Lwt_stream.from (fun () ->
        Lwt.catch
          (fun () -> Lwt_stream.get body)
          (fun e ->
            w.stop ();
            (* After an abort, the backend's own error (a closed
               connection) gives way to the reason for the abort. *)
            match !failure with
            | Some f -> Lwt.fail f
            | None -> Lwt.fail e))
  in
  (body, close)

let read_all s = Lwt.map (String.concat "") (Lwt_stream.to_list s)

(* The first [max] bytes of [s]; [close ()] once they are read. *)
let read_prefix ~max ~close s =
  let buf = Buffer.create 1024 in
  let rec loop () =
    if Buffer.length buf >= max then begin
      close ();
      Lwt.return (Buffer.sub buf 0 max)
    end
    else
      Lwt.bind (Lwt_stream.get s) (function
        | None -> Lwt.return (Buffer.contents buf)
        | Some c ->
            Buffer.add_string buf c;
            loop ())
  in
  loop ()

(* The body of a response, under the timeout as an idle timeout; with
   [max], its first [max] bytes, the rest left unread (the transfer is
   aborted). *)
let read_error_body ?max ~timeout ~abort chunks =
  let body, close = watched ~idle:timeout ~abort (transport_errors chunks) in
  Lwt.catch
    (fun () ->
      Lwt.map Result.ok
        (match max with
        | None -> read_all body
        | Some max -> read_prefix ~max ~close body))
    (function
      | Lwt.Canceled -> Lwt.fail Lwt.Canceled
      | R.Error (R.Transport m) -> Lwt.return (Stdlib.Error (`Transport m))
      | R.Error e -> Lwt.return (Stdlib.Error (`Error e))
      | e -> Lwt.return (Stdlib.Error (`Transport (error_msg e))))

(* [download], whose 2xx response is given to [ready] within the attempt:
   its outcome, such as a failure to retry before a stream's first
   item. *)
let download_ready ?provider ?base_url ?(timeout = 60.) ?(retry = default_retry)
    ?idempotent ?(follow_redirects = true) ?headers ?on_response
    ?(on_retry = no_on_retry) ?verdict ?deadline ?only_reads ~limiter ~rules
    ~log ~agent ?user_agent ~auth ~ready op =
  let retry = R.Deadline.retry deadline retry in
  Lwt.catch
    (fun () ->
      let* request, idempotent =
        prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth
          op
      in
      loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?on_response ~log
        ~retry ~rules ~idempotent ~on_retry ?verdict ~follow:follow_redirects
        ~auth ~limiter request
        (fun ~attempt:_ ~time_left ~response ~received:_ ~redirect request ->
          let timeout = R.Retry.cut timeout time_left in
          let* result =
            with_timeout timeout
              (Lwt.map
                 (Result.map_error (fun m -> `Transport m))
                 (Openapi_http.send_stream ~idempotent request))
          in
          match result with
          | Stdlib.Error `Timeout ->
              Lwt.return
                (L.Failed (R.Retry.timed_out timeout, R.Retry.transport))
          | Stdlib.Error (`Transport msg) ->
              Lwt.return (L.Failed (R.Transport msg, R.Retry.transport))
          | Ok { Openapi_http.s_status; s_headers; chunks; abort }
            when s_status >= 200 && s_status < 300 ->
              response ~status:s_status ~headers:s_headers ~body:None;
              let body, close =
                watched ~idle:timeout ?deadline ?only_reads ~abort
                  (transport_errors chunks)
              in
              (* Out of the pacing, which the response's headers end. *)
              Lwt.return
                (L.Continue
                   (fun () ->
                     ready
                       { status = s_status; headers = s_headers; body; close }))
          | Ok { Openapi_http.s_status; s_headers; chunks; abort } -> (
              match redirect ~status:s_status ~headers:s_headers with
              | Some next ->
                  (* A redirect's body is not needed. *)
                  abort ();
                  response ~status:s_status ~headers:s_headers ~body:None;
                  Lwt.return (L.Redirect (s_status, next))
              | None -> (
                  (* An error's body, up to what the error keeps. *)
                  let* body_res =
                    read_error_body ~max:R.max_error_body ~timeout ~abort chunks
                  in
                  match body_res with
                  | Stdlib.Error (`Transport msg) ->
                      Lwt.return (L.Failed (R.Transport msg, R.Retry.transport))
                  | Stdlib.Error (`Error e) ->
                      Lwt.return (L.Failed (e, R.Retry.transport))
                  | Ok body ->
                      response ~status:s_status ~headers:s_headers
                        ~body:(Some body);
                      let e, verdict =
                        R.Retry.failure ~rules ~now:(Openapi_http.now ())
                          ~headers:s_headers ~status:s_status body
                      in
                      Lwt.return (L.Failed (e, verdict))))))
    (function
      | R.Error e ->
          Lwt.fail
            (R.Error (R.Deadline.failed deadline ~now:(Openapi_http.now ()) e))
      | e -> Lwt.fail e)

(* A stream being read, as every runner reads it. *)
module Reader = R.Stream_reader (struct
  type 'a t = 'a Lwt.t

  let return = Lwt.return
  let bind = Lwt.bind
  let map = Lwt.map
  let fail = Lwt.fail
  let catch = Lwt.catch
end)

(* [stream_with]'s and [with_stream]'s [ready]: an event stream (or any
   response, without [whole]) read up to its first item within the
   attempt, so that a failure before it is retried as the call's
   [verdict] says ([Fail] by default); another response given whole. *)
let stream_ready ~event_stream ?whole ~on_fail ~before make d =
  match whole with
  | Some _ when not (event_stream d.headers) -> Lwt.return (L.Done (d, None))
  | _ ->
      Lwt.catch
        (fun () ->
          let st =
            Reader.make ~on_fail:(on_fail d) ~before
              ~read:(fun () -> Lwt_stream.get d.body)
              (make ())
          in
          Lwt.map (fun () -> L.Done (d, Some st)) (Reader.first st))
        (fun e ->
          d.close ();
          match e with
          | R.Error e -> Lwt.return (L.Failed (e, R.Retry.Fail))
          | e -> Lwt.fail e)

let with_content_type headers content_type =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "content-type") headers
  @ [ ("Content-Type", content_type) ]

let upload_with_log ?provider ?base_url ?(timeout = 60.) ?content_type ?length
    ?(headers = []) ?(on_response = fun ~status:_ ~headers:_ -> ()) ~limiter
    ~rules ~log ~agent ?user_agent ~auth chunks op =
  let* request =
    Lwt.wrap (fun () ->
        (* The call's headers, but its [content_type] wins. *)
        let op = R.add_headers headers op in
        let content_type = R.upload_content_type ?content_type op in
        R.check_upload_length length;
        let request =
          R.to_http
            ~base_url:(need_base_url base_url op)
            ~agent ?user_agent ~auth
            { (op : _ R.op) with body = None }
        in
        {
          request with
          headers = with_content_type request.headers content_type;
        })
  in
  let meth = request.meth and url = request.url in
  (* Paced as any request; redirects are not followed (the body is a
     stream). *)
  pace limiter ~mutation:(upload_mutation op meth) @@ fun () ->
  (* The provider's headers, asked for once the pacing allows the request.
     A 401 is not retried: the body, a stream, cannot be sent again. *)
  let* request =
    match (provider : credentials option) with
    | None -> Lwt.return request
    | Some f ->
        let* provided = f () in
        Lwt.wrap (fun () ->
            R.add_credentials ~keep:(List.map fst headers) provided request)
  in
  report log (fun () -> R.Log.Request { meth; url; attempt = 1; body = None });
  let started = Openapi_http.now () in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    Lwt.fail (R.Error error)
  in
  (* The timeout is an idle timeout: the body is sent for as long as it
     progresses (the backend takes chunks), then the response must come
     within [timeout]. *)
  let w = watchdog ~idle:timeout ~on_fire:ignore () in
  let chunks =
    Lwt_stream.from (fun () ->
        Lwt.map
          (fun c ->
            w.touch ();
            c)
          (Lwt_stream.get chunks))
  in
  (* The watchdog is stopped however this ends (also if cancelled). *)
  let* result =
    Lwt.finalize
      (fun () ->
        Lwt.pick
          [
            Lwt.map
              (Result.map_error (fun m -> `Transport m))
              (Openapi_http.send_stream ~body:(length, chunks) request);
            Lwt.map (fun () -> Stdlib.Error `Timeout) w.fired;
          ])
      (fun () ->
        w.stop ();
        Lwt.return ())
  in
  match result with
  | Stdlib.Error `Timeout -> fail (R.Retry.timed_out timeout)
  | Stdlib.Error (`Transport msg) -> fail (R.Transport msg)
  | Ok { Openapi_http.s_status; s_headers; chunks; abort } -> (
      let* body_res = read_error_body ~timeout ~abort chunks in
      match body_res with
      | Stdlib.Error (`Transport msg) -> fail (R.Transport msg)
      | Stdlib.Error (`Error e) -> fail e
      | Ok body -> (
          report log (fun () ->
              R.Log.Response
                {
                  meth;
                  url;
                  attempt = 1;
                  status = s_status;
                  duration = Openapi_http.now () -. started;
                  headers = R.rate_limit_headers s_headers;
                  cached = false;
                  body = Some body;
                });
          on_response ~status:s_status ~headers:s_headers;
          match
            R.Retry.decode ~rules ~now:(Openapi_http.now ()) ~headers:s_headers
              op ~status:s_status body
          with
          | `Ok v -> Lwt.return v
          | `Error (e, _) -> fail e))

module type CALLS = sig
  type client

  val run :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    'a Openapi_runtime.op ->
    'a Lwt.t

  val poll :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?min_timeout:float ->
    ?backoff:Openapi_runner.Poll.backoff ->
    ?first:'a ->
    client ->
    ('a -> 'b option) ->
    'a Openapi_runtime.op ->
    'b Lwt.t

  val stream_with :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?count_pauses:bool ->
    ?on_item:('i -> unit Lwt.t) ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    'r Lwt.t

  val with_stream :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?count_pauses:bool ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    (('i, 'r) reader -> 'b Lwt.t) ->
    'b Lwt.t
end

module type PAGES = sig
  type client
  type ('r, 'i) page

  val fold_pages :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('acc -> ('r, 'i) page -> 'acc Lwt.t) ->
    'acc ->
    ('r, 'i) page Openapi_runtime.op ->
    'acc Lwt.t

  val all :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('r, 'i) page Openapi_runtime.op ->
    'i list Lwt.t

  val items :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('r, 'i) page Openapi_runtime.op ->
    'i Lwt_seq.t
end

module type S = sig
  exception Error of Openapi_runner.error

  type retry = Openapi_runner.Retry.t = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
    max_elapsed : float option;
  }

  val default_retry : retry
  val no_retry : retry
  val sleep : float -> unit Lwt.t
  val now : unit -> float

  module Client : sig
    type t

    type credentials =
      ?rejected:(string * string) list -> unit -> (string * string) list Lwt.t

    val make :
      ?base_url:string ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.auth ->
      t

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      unit ->
      t

    val of_config :
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.Config.t ->
      t

    val config : t -> Openapi_runner.Config.t
    val with_auth : t -> Openapi_runner.auth -> t
    val with_credentials : t -> credentials -> t
    val with_base_url : t -> string option -> t
    val headers : t -> (string * string) list
  end

  include CALLS with type client := Client.t

  val exchange :
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    Client.t ->
    'a Openapi_runtime.op ->
    Openapi_runtime.raw Lwt.t

  include
    PAGES
      with type client := Client.t
       and type ('r, 'i) page := 'i Openapi_runtime.page

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }

  val download :
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    Client.t ->
    'a Openapi_runtime.op ->
    download Lwt.t

  val upload :
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?credentials:bool ->
    Client.t ->
    string Lwt_stream.t ->
    'a Openapi_runtime.op ->
    'a Lwt.t

  type bound = {
    client : Client.t;
    run :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.op ->
      'a Lwt.t;
    exchange :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.op ->
      Openapi_runtime.raw Lwt.t;
    fold_pages :
      'a 'acc.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ('acc -> 'a Openapi_runtime.page -> 'acc Lwt.t) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc Lwt.t;
    all :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a list Lwt.t;
    items :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a Lwt_seq.t;
    download :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      'a Openapi_runtime.op ->
      download Lwt.t;
    poll :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b Lwt.t;
    stream_with :
      'a 'i 'r.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit Lwt.t) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r Lwt.t;
    with_stream :
      'a 'i 'r 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b Lwt.t) ->
      'b Lwt.t;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      string Lwt_stream.t ->
      'a Openapi_runtime.op ->
      'a Lwt.t;
  }

  val bound : Client.t -> bound

  module Io : Openapi_runner.IO with type 'a t = 'a Lwt.t

  module Runner :
    Openapi_runner.RUNNER with module Io = Io and type client = Client.t
end

(* An API's instance: its default base URL, logger, User-Agent and
   environment. *)
module Make (A : R.API) = struct
  exception Error = R.Error

  type nonrec retry = retry = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
    max_elapsed : float option;
  }

  let default_retry = default_retry
  let no_retry = no_retry
  let sleep = Openapi_http.sleep
  let now = Openapi_http.now
  let agent = A.user_agent
  let rules = A.retry_rules

  (* Log events with the API's secrets out of their URLs. *)
  let redact log = R.Log.redacting A.log_redact log

  (* An operation without a base URL of its own has the API's. *)
  let api_op (op : _ R.op) =
    match op.base_url with
    | Some _ -> op
    | None -> { op with base_url = A.base_url }

  let auth_of auth = R.with_headers A.headers auth

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }

  (* For code written once for every runner. *)

  module Io = struct
    type 'a t = 'a Lwt.t

    let return = Lwt.return
    let bind = Lwt.bind
    let map = Lwt.map
    let fail = Lwt.fail
    let catch = Lwt.catch
  end

  module Client = struct
    (* Its settings, its own pacing, its cache (conditional requests), its
       headers, and its credentials provider. *)
    type t = {
      config : R.Config.t;
      limiter : limiter;
      cache : R.Cache.t option;
      headers : (string * string) list;
      provider : credentials option;
    }

    type nonrec credentials = credentials

    (* A Content-Type or User-Agent would replace the body's or the
       computed one. *)
    let client_headers =
      List.filter (fun (k, _) ->
          not
            (List.mem (String.lowercase_ascii k)
               [ "content-type"; "user-agent" ]))

    (* A provider that raises rather than failing its promise fails the
       call's promise too. *)
    let guard (f : credentials) : credentials =
     fun ?rejected () -> Lwt.apply (fun () -> f ?rejected ()) ()

    let of_config ?cache ?(headers = []) ?credentials config =
      {
        config;
        limiter = make_limiter A.pacing;
        cache;
        headers = client_headers headers;
        provider = Option.map guard credentials;
      }

    let make ?base_url ?timeout ?retry ?log ?user_agent ?cache ?headers
        ?credentials auth =
      of_config ?cache ?headers ?credentials
        (R.Config.make ?base_url
           ~timeout:(Option.value timeout ~default:A.timeout)
           ?retry ?log:(A.log log) ?user_agent auth)

    let from_env ?getenv ?timeout ?retry ?log ?user_agent ?cache ?headers () =
      of_config ?cache ?headers
        (A.config_from_env ?getenv
           ~timeout:(Option.value timeout ~default:A.timeout)
           ?retry ?log ?user_agent ())

    let config c = c.config

    let with_auth c auth =
      { c with config = { c.config with auth }; provider = None }

    let with_credentials c f = { c with provider = Some (guard f) }

    let with_base_url c base_url =
      { c with config = { c.config with base_url } }

    let headers c = c.headers

    (* The operation with the client's headers, which replace its own
       (and a call's replace them). *)
    let client_op c op = api_op (R.add_headers c.headers op)
    let timeout c t = Option.value t ~default:c.config.timeout
    let retry c r = Option.value r ~default:c.config.retry

    (* The credentials of a call: none at all with [~credentials:false]. *)
    let auth c credentials =
      auth_of (if credentials then c.config.auth else R.Headers [])

    let provider c credentials = if credentials then c.provider else None
  end

  let run ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    run_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      (Client.client_op c op)

  let exchange ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    exchange_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      (Client.client_op c op)

  let fold_pages ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) f acc
      op =
    fold_pages_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      f acc (Client.client_op c op)

  let all ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    all_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      (Client.client_op c op)

  module P = R.Poll.Make (struct
    type 'a t = 'a Lwt.t

    let return = Lwt.return
    let bind = Lwt.bind
    let fail = Lwt.fail
    let catch = Lwt.catch
  end)

  let poll ?timeout:t ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials ?deadline ?min_timeout ?backoff ?first
      (c : Client.t) ready op =
    P.poll ~sleep:Openapi_http.sleep ~now:Openapi_http.now ?deadline
      ?min_timeout ?backoff ?first ~path:op.R.path ready
      ~send:(fun ~timeout ~retry:cut ->
        run
          ~timeout:(timeout (Client.timeout c t))
          ~retry:(cut (Client.retry c retry))
          ?idempotent ?follow_redirects ?headers ?on_response ?on_retry ?verdict
          ?credentials c op)

  (* A page is requested when the sequence reaches it. *)
  let items ?timeout ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials c op =
    let rec from sent op () =
      Lwt.bind
        (run ?timeout ?retry ?idempotent ?follow_redirects ?headers ?on_response
           ?on_retry ?verdict ?credentials c op) (fun (p : _ R.page) ->
          let rest =
            match R.follow_page sent op p with
            | Some (op, sent) -> from sent op
            | None -> Lwt_seq.empty
          in
          Lwt_seq.append (Lwt_seq.of_list p.items) rest ())
    in
    from (R.first_page op) op

  (* [download], with its deadline made. *)
  let download_until ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) ?deadline
      ?only_reads ~ready (c : Client.t) op =
    download_ready ~ready ?only_reads
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?deadline ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      (Client.client_op c op)

  let download ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline c op =
    download_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials
      ?deadline:
        (R.Deadline.make ~now:(Openapi_http.now ()) ~path:op.R.path deadline)
      ~ready:(fun d -> Lwt.return (L.Done d))
      c op

  (* Whether a response is server-sent events, for [stream_with]'s [whole]. *)
  let event_stream headers =
    List.exists
      (fun (k, v) ->
        String.lowercase_ascii k = "content-type"
        && String.starts_with ~prefix:"text/event-stream"
             (String.lowercase_ascii (String.trim v)))
      headers

  (* [with_stream], with its deadline made. *)
  let with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline
      ?(count_pauses = false) ?whole c make op f =
    let now = Openapi_http.now in
    let deadline_failed e =
      match e with
      | R.Error e -> R.Error (R.Deadline.failed deadline ~now:(now ()) e)
      | e -> e
    in
    (* A failure of [next]: with the deadline's context, the body closed. *)
    let on_fail (d : download) e =
      let e = deadline_failed e in
      d.close ();
      e
    in
    let before () =
      let t = now () in
      match deadline with
      | Some dl when R.Deadline.passed deadline ~now:t ->
          Some (Error (R.Deadline.error dl ~now:t))
      | _ -> None
    in
    Lwt.bind
      (download_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
         ?on_response ?on_retry ?verdict ?credentials ?deadline
         ~only_reads:(not count_pauses)
         ~ready:(stream_ready ~event_stream ?whole ~on_fail ~before make)
         c op)
      (fun (d, st) ->
        (* Once [f] is done: a [next] still waiting, or called then, gives
           [None]. *)
        let reader = ref None in
        Lwt.finalize
          (fun () ->
            let* st =
              match (st, whole) with
              | Some st, _ -> Lwt.return st
              | None, None -> assert false
              | None, Some whole ->
                  let b = Buffer.create 4096 in
                  Lwt.catch
                    (fun () ->
                      Lwt.bind
                        (Lwt_stream.iter (Buffer.add_string b) d.body)
                        (fun () ->
                          match
                            R.of_http ~headers:d.headers op ~status:d.status
                              (Buffer.contents b)
                          with
                          | Ok v ->
                              Lwt.return
                                (Reader.of_result ~on_fail:(on_fail d) ~before
                                   (whole v))
                          | Error e -> Lwt.fail (Error e)))
                    (fun e -> Lwt.fail (deadline_failed e))
            in
            reader := Some st;
            let next () = Reader.next st in
            let result () =
              match Reader.result st with
              | Some r -> r
              | None ->
                  invalid_arg
                    "Openapi_lwt.with_stream: the result of a stream not read \
                     to its end"
            in
            f { next; result })
          (fun () ->
            Option.iter Reader.close !reader;
            d.close ();
            Lwt.return_unit))

  let with_stream ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?whole c make op f =
    with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials
      ?deadline:
        (R.Deadline.make ~now:(Openapi_http.now ()) ~path:op.R.path deadline)
      ?count_pauses ?whole c make op f

  let stream_with ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?(on_item = fun _ -> Lwt.return_unit) ?whole c make op =
    let deadline =
      R.Deadline.make ~now:(Openapi_http.now ()) ~path:op.R.path deadline
    in
    (* No item once the deadline has passed, even one of the chunk being
       given, or after an [on_item] that could not be cancelled. *)
    let on_item i =
      let now = Openapi_http.now () in
      match deadline with
      | Some d when R.Deadline.passed deadline ~now ->
          Lwt.fail (Error (R.Deadline.error d ~now))
      | _ -> on_item i
    in
    let streamed =
      with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
        ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
        ?whole c make op (fun r ->
          let rec loop () =
            Lwt.bind (r.next ()) (function
              | Some i -> Lwt.bind (on_item i) loop
              | None -> Lwt.return (r.result ()))
          in
          loop ())
    in
    (* At the deadline, [streamed] is cancelled, with the [on_item] it waits
       for. *)
    match deadline with
    | None -> streamed
    | Some d ->
        Lwt.pick
          [
            streamed;
            Lwt.bind
              (Openapi_http.sleep (R.Deadline.at d -. Openapi_http.now ()))
              (fun () ->
                Lwt.fail (Error (R.Deadline.error d ~now:(Openapi_http.now ()))));
          ]

  let upload ?timeout:t ?content_type ?length ?headers ?on_response
      ?(credentials = true) (c : Client.t) chunks op =
    upload_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t) ?content_type
      ?length ?headers ?on_response ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      chunks (Client.client_op c op)

  type bound = {
    client : Client.t;
    run :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.op ->
      'a Lwt.t;
    exchange :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.op ->
      R.raw Lwt.t;
    fold_pages :
      'a 'acc.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      ('acc -> 'a R.page -> 'acc Lwt.t) ->
      'acc ->
      'a R.page R.op ->
      'acc Lwt.t;
    all :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.page R.op ->
      'a list Lwt.t;
    items :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.page R.op ->
      'a Lwt_seq.t;
    download :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      'a R.op ->
      download Lwt.t;
    poll :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b Lwt.t;
    stream_with :
      'a 'i 'r.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit Lwt.t) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r Lwt.t;
    with_stream :
      'a 'i 'r 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b Lwt.t) ->
      'b Lwt.t;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      string Lwt_stream.t ->
      'a R.op ->
      'a Lwt.t;
  }

  let bound c =
    {
      client = c;
      run =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          run ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      exchange =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          exchange ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      fold_pages =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          f
          acc
          op
        ->
          fold_pages ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c f acc op);
      all =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          all ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      items =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          items ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      download =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          op
        ->
          download ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline c op);
      poll =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?min_timeout
          ?backoff
          ?first
          ready
          op
        ->
          poll ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?min_timeout
            ?backoff ?first c ready op);
      stream_with =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?count_pauses
          ?on_item
          ?whole
          make
          op
        ->
          stream_with ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
            ?on_item ?whole c make op);
      with_stream =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?count_pauses
          ?whole
          make
          op
          f
        ->
          with_stream ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
            ?whole c make op f);
      upload =
        (fun ?timeout
          ?content_type
          ?length
          ?headers
          ?on_response
          ?credentials
          chunks
          op
        ->
          upload ?timeout ?content_type ?length ?headers ?on_response
            ?credentials c chunks op);
    }

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      Lwt.catch
        (fun () -> Lwt.map Result.ok (run client op))
        (function Error e -> Lwt.return (Stdlib.Error e) | e -> Lwt.fail e)
  end
end

include (
  Make
    (R.Default_api) :
      S with type download := download and type retry := retry)
