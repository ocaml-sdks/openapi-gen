module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f
let return = Deferred.return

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
let sleep s = Clock_ns.after (Core.Time_ns.Span.of_sec s)
let now = Unix.gettimeofday

(* The curl side: the transfers share one multi handle, driven by a
   worker thread (Openapi_curl). Its events come back as external jobs of
   the scheduler: thread-safe, and they never wait for the Async lock, so
   the worker never waits for Async. (Thread_safe.run_in_async would take
   the lock: the worker would stall while a cycle runs, and could deadlock
   with an [exit] made while holding it, which joins the worker.) The
   scheduler is the one current when this module is initialised. *)
module Curl_transfer = Openapi_curl.Make (struct
  let scheduler = Async_kernel_scheduler.Private.t ()

  let post f =
    Async_kernel_scheduler.Private.thread_safe_enqueue_external_job scheduler
      Execution_context.main f ()

  let error e = Monitor.send_exn Monitor.main e
end)

type transfer = {
  head : (int * (string * string) list, string) result Ivar.t;
  chunks : string Pipe.Reader.t;
  finished : (unit, string) result Deferred.t;
  curl : Curl_transfer.t;
  aborted : unit Ivar.t;
  mutable last : float;  (** The last progress (see [start]). *)
  mutable failure : R.error option;  (** Why the transfer was aborted. *)
  mutable over : bool;  (** Set before the pipe is closed at the end. *)
  mutable watched : bool;  (** Under the idle timeout already (see [watch]). *)
  mutable only_reads : bool;
      (** The idle timeout counts only while [reading]: a stream's reader
          may take its time between two items. *)
  mutable reading : bool;
}

(* Progress, for the idle timeout: data arriving, the reader taking it
   (a write into the pipe completing), and upload chunks being taken. *)
let start ?upload ?idempotent ?decode (r : R.http_request) =
  (* Async's scheduler, made now (in Async) if need be, so that the
     worker's jobs wake it up. *)
  ignore (Async_unix.Thread_safe.am_holding_async_lock () : bool);
  let head = Ivar.create () in
  let chunks, writer = Pipe.create () in
  Pipe.set_size_budget writer 16;
  let aborted = Ivar.create () in
  let finished = Ivar.create () in
  let t_ref = ref None in
  let touch () = Option.iter (fun t -> t.last <- now ()) !t_ref in
  let on_head h = Ivar.fill_if_empty head (Ok h) in
  let on_data d ack =
    touch ();
    if Ivar.is_full aborted || Pipe.is_closed writer then ack ()
    else
      upon (Pipe.write writer d) (fun () ->
          touch ();
          ack ())
  in
  let upload =
    Option.map
      (fun (length, body) ->
        ( length,
          fun k ->
            (* Skip empty chunks; stop waiting if cancelled while waiting
               on a stalled pipe. *)
            let rec next () =
              Deferred.bind
                (Deferred.choose
                   [
                     Deferred.choice (Pipe.read body) (fun x -> `Read x);
                     Deferred.choice (Ivar.read aborted) (fun () -> `Aborted);
                   ])
                ~f:(function
                  | `Aborted -> return ()
                  | `Read `Eof ->
                      touch ();
                      return (k Openapi_curl.End)
                  | `Read (`Ok "") -> next ()
                  | `Read (`Ok s) ->
                      touch ();
                      return (k (Openapi_curl.Chunk s)))
            in
            don't_wait_for
              (Deferred.map (Monitor.try_with ~extract_exn:true next)
                 ~f:(function
                | Ok () -> ()
                | Error _ -> k Openapi_curl.Failed)) ))
      upload
  in
  let on_done res = Ivar.fill_if_empty finished res in
  let curl =
    Curl_transfer.start ?upload ?idempotent ?decode ~on_head ~on_data ~on_done r
  in
  let finished =
    Deferred.map (Ivar.read finished) ~f:(fun res ->
        (match res with
        | Error m -> Ivar.fill_if_empty head (Error m)
        | Ok () -> ());
        Option.iter (fun t -> t.over <- true) !t_ref;
        Pipe.close writer;
        res)
  in
  let t =
    {
      head;
      chunks;
      finished;
      curl;
      aborted;
      last = now ();
      failure = None;
      over = false;
      watched = false;
      only_reads = false;
      reading = false;
    }
  in
  t_ref := Some t;
  (* A pull still waiting on the body (the response came first) stops. *)
  upon finished (fun _ -> Ivar.fill_if_empty aborted ());
  t

(* Abort [t], with [error] as the reason (the first one stays). *)
let abort_with t error =
  if t.failure = None then t.failure <- Some error;
  Ivar.fill_if_empty t.aborted ();
  Curl_transfer.abort t.curl;
  Pipe.close_read t.chunks

(* The outcome of the transfer: an abort's reason wins over what curl
   reports, and over a body that looks complete. *)
let outcome t =
  Deferred.map t.finished ~f:(fun res ->
      match (t.failure, res) with
      | Some e, _ -> Error e
      | None, Ok () -> Ok ()
      | None, Error m -> Error (R.Transport m))

(* The idle timeout: abort [t] when it has made no progress for [idle]
   seconds, or once [deadline] passes, until [t] is over. Closing the body
   pipe aborts at once. Once per transfer (an upload watches it, then reads
   the response's body). *)
let watch ?deadline t ~idle =
  let until =
    match deadline with Some d -> R.Deadline.at d | None -> Float.infinity
  in
  (* A fresh window at each call (the response's body after the upload). *)
  t.last <- now ();
  if not t.watched then begin
    t.watched <- true;
    let over = Deferred.ignore_m t.finished in
    let rec loop () =
      if Deferred.is_determined over then return ()
      else
        let now = now () in
        if t.only_reads && not t.reading then t.last <- now;
        let remaining = Float.min (idle -. (now -. t.last)) (until -. now) in
        if remaining <= 0. then begin
          abort_with t
            (match deadline with
            | Some d when R.Deadline.passed deadline ~now ->
                R.Deadline.error d ~now
            | _ -> R.Retry.timed_out idle);
          return ()
        end
        else Deferred.bind (Deferred.any [ sleep remaining; over ]) ~f:loop
    in
    don't_wait_for (loop ());
    (* Closed by the reader, not by the transfer's end. *)
    upon (Pipe.closed t.chunks) (fun () ->
        if not t.over then abort_with t (R.Transport "download closed"))
  end

(* [d] within [timeout] seconds, else abort [t]. *)
let with_timeout t timeout d =
  Deferred.map
    (Clock_ns.with_timeout (Core.Time_ns.Span.of_sec (Float.max 0. timeout)) d)
    ~f:(function
      | `Result r -> r
      | `Timeout ->
          abort_with t (R.Retry.timed_out timeout);
          Error (R.Retry.timed_out timeout))

(* The rest of the body, under the idle timeout. *)
let read_body t ~idle =
  watch t ~idle;
  let* chunks = Pipe.to_list t.chunks in
  let* f = outcome t in
  return (Result.map (fun () -> String.concat "" chunks) f)

(* The first [max] bytes of the body, under the idle timeout; the rest is
   left unread (the transfer is aborted). *)
let read_body_prefix t ~idle ~max =
  watch t ~idle;
  let buf = Buffer.create 1024 in
  let rec loop () =
    if Buffer.length buf >= max then begin
      abort_with t (R.Transport "download closed");
      return (Ok (Buffer.sub buf 0 max))
    end
    else
      let* r = Pipe.read t.chunks in
      match r with
      | `Eof ->
          Deferred.map (outcome t)
            ~f:(Result.map (fun () -> Buffer.contents buf))
      | `Ok c ->
          Buffer.add_string buf c;
          loop ()
  in
  loop ()

(* The whole response. *)
let send ?upload ?decode ~idempotent ~timeout r =
  let t = start ?upload ?decode ~idempotent r in
  with_timeout t timeout
    (let* h = Ivar.read t.head in
     match h with
     | Error m -> return (Error (R.Transport m))
     | Ok (status, headers) -> (
         let* body = Pipe.to_list t.chunks in
         let* f = t.finished in
         match f with
         | Ok () -> return (Ok (status, headers, String.concat "" body))
         | Error m -> return (Error (R.Transport m))))

let report log event = match log with Some f -> f (event ()) | None -> ()

(* The base URL: given, or the API's (see Make). *)
let need_base_url base_url op =
  match R.request_base_url ?override:base_url ~default:None op with
  | Some u -> u
  | None -> invalid_arg "Openapi_async: no base URL (pass ~base_url)"

let response log ~meth ~url ~attempt ~started ~status ~headers ~body =
  report log (fun () ->
      R.Log.Response
        {
          meth;
          url;
          attempt;
          status;
          duration = now () -. started;
          headers = R.rate_limit_headers headers;
          cached = false;
          body;
        })

(* An operation's request, as sent at every attempt (with its idempotency
   key), and whether it is idempotent. *)
let prepare ?(headers = []) ~rules ?idempotent ~base_url ~agent ?user_agent
    ~auth op =
  let op = R.add_headers headers op in
  R.Retry.prepare ~rules ?idempotent op
    (R.to_http
       ~base_url:(need_base_url base_url op)
       ~agent ?user_agent ~auth op)

let no_on_retry ~attempt:_ ~delay:_ _ = ()

module L = R.Loop (struct
  type 'a t = 'a Deferred.t

  let return = return
  let bind d f = Deferred.bind d ~f
  let fail e = raise e
end)

(* Pacing (Openapi_runner.Pacing), with Async's throttles. *)
type limiter = {
  pacing : R.Pacing.t;
  all : unit Throttle.t option;
  mutations : unit Throttle.t option;
  schedule : R.Pacing.schedule;
}

let make_limiter (pacing : R.Pacing.t) =
  let throttle n =
    Throttle.create ~continue_on_error:true ~max_concurrent_jobs:n
  in
  {
    pacing;
    all = Option.map throttle pacing.max_concurrent;
    mutations = Option.map throttle pacing.max_concurrent_mutations;
    schedule = R.Pacing.schedule ();
  }

(* [pace lim ~mutation f]: [f ()] once [lim] allows a request: a mutation
   waits for its own slot and its start, then any request for a slot. *)
let pace lim ~mutation f =
  let use throttle f =
    match throttle with None -> f () | Some t -> Throttle.enqueue t f
  in
  if mutation then
    use lim.mutations (fun () ->
        let d = R.Pacing.reserve lim.pacing lim.schedule ~now:(now ()) in
        if d > 0. then Deferred.bind (sleep d) ~f:(fun () -> use lim.all f)
        else use lim.all f)
  else use lim.all f

(* A client's credentials provider. *)
type credentials =
  ?rejected:(string * string) list -> unit -> (string * string) list Deferred.t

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
    ~now ~sleep ~pace:(pace limiter) request once

(* [later f]: [f ()] in a job of its own, so that what it raises, such as
   [Invalid_argument] for a request without a base URL, reaches the
   caller's monitor as the deferred's failure rather than at the call. *)
let later f = Deferred.bind (return ()) ~f

let run_with_log ?provider ?base_url ?(timeout = 60.) ?(retry = default_retry)
    ?idempotent ?follow_redirects ?headers ?on_response ?cache
    ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent ?user_agent
    ~auth op =
  later @@ fun () ->
  let request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  let follow = Option.value follow_redirects ~default:(R.Redirect.follows op) in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?cache ?on_response
    ~log ~retry ~rules ~idempotent ~on_retry ?verdict ~follow ~auth ~limiter
    request
    (fun ~attempt:_ ~time_left ~response:_ ~received ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      (* Decoded (JSON): compressed, decoded by libcurl. *)
      Deferred.map (send ~decode:true ~idempotent ~timeout request) ~f:(function
        | Error e -> L.Failed (e, R.Retry.transport)
        | Ok (status, headers, body) -> (
            (* The response to decode: the cache's on a 304 it answers. *)
            let effective_status, effective_headers, body =
              received ~status ~headers body
            in
            match redirect ~status ~headers with
            | Some next -> L.Redirect (status, next)
            | None -> (
                let status = effective_status and headers = effective_headers in
                match
                  R.Retry.decode ~rules ~now:(now ()) ~headers op ~status body
                with
                | `Ok v -> L.Done v
                | `Error (e, verdict) -> L.Failed (e, verdict)))))

let exchange_with_log ?provider ?base_url ?(timeout = 60.)
    ?(retry = default_retry) ?idempotent ?(follow_redirects = false) ?headers
    ?on_response ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent
    ?user_agent ~auth op =
  later @@ fun () ->
  let request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?on_response ~log
    ~retry ~rules ~idempotent ~on_retry ?verdict ~follow:follow_redirects ~auth
    ~limiter request
    (fun ~attempt:_ ~time_left ~response ~received:_ ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      Deferred.map (send ~idempotent ~timeout request) ~f:(function
        | Error e -> L.Failed (e, R.Retry.transport)
        | Ok (status, headers, body) -> (
            response ~status ~headers ~body:(Some body);
            match redirect ~status ~headers with
            | Some next -> L.Redirect (status, next)
            | None ->
                L.Done
                  {
                    R.status;
                    headers =
                      List.map
                        (fun (k, v) -> (String.lowercase_ascii k, v))
                        headers;
                    body;
                  })))

let fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth f acc op =
  let rec loop sent acc op =
    let* page =
      run_with_log ?provider ?base_url ?timeout ?retry ?idempotent
        ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
        ~limiter ~rules ~log ~agent ?user_agent ~auth op
    in
    let* acc = f acc page in
    match R.follow_page sent op page with
    | Some (op, sent) -> loop sent acc op
    | None -> return acc
  in
  loop (R.first_page op) acc op

let all_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth op =
  Deferred.map
    (fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
       ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
       ~limiter ~rules ~log ~agent ?user_agent ~auth
       (fun acc (p : _ R.page) -> return (p.items :: acc))
       [] op)
    ~f:(fun l -> List.concat (List.rev l))

(* Streaming *)

type download = {
  status : int;
  headers : (string * string) list;
  body : string Pipe.Reader.t;
  transfer : (unit, R.error) result Deferred.t;
}

type ('i, 'r) reader = {
  next : unit -> 'i option Deferred.t;
  result : unit -> 'r;
}

(* [download], whose 2xx response is given to [ready] within the attempt:
   its outcome, such as a failure to retry before a stream's first
   item. *)
let download_ready ?provider ?base_url ?(timeout = 60.) ?(retry = default_retry)
    ?idempotent ?(follow_redirects = true) ?headers ?on_response
    ?(on_retry = no_on_retry) ?verdict ?deadline ?(only_reads = false) ~limiter
    ~rules ~log ~agent ?user_agent ~auth ~ready op =
  let retry = R.Deadline.retry deadline retry in
  Deferred.bind
    ( Monitor.try_with ~extract_exn:true @@ fun () ->
      later @@ fun () ->
      let request, idempotent =
        prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth
          op
      in
      loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?on_response ~log
        ~retry ~rules ~idempotent ~on_retry ?verdict ~follow:follow_redirects
        ~auth ~limiter request
        (fun ~attempt:_ ~time_left ~response ~received:_ ~redirect request ->
          let timeout = R.Retry.cut timeout time_left in
          let t = start ~idempotent request in
          let* h =
            with_timeout t timeout
              (Deferred.map (Ivar.read t.head)
                 ~f:(Result.map_error (fun m -> R.Transport m)))
          in
          match h with
          | Error e -> return (L.Failed (e, R.Retry.transport))
          | Ok (status, headers) when status >= 200 && status < 300 ->
              response ~status ~headers ~body:None;
              t.only_reads <- only_reads;
              watch ?deadline t ~idle:timeout;
              (* Out of the pacing, which the response's headers end. *)
              let reading b =
                if b then t.last <- now ();
                t.reading <- b
              in
              return
                (L.Continue
                   (fun () ->
                     ready ~reading
                       {
                         status;
                         headers;
                         body = t.chunks;
                         transfer = outcome t;
                       }))
          | Ok (status, headers) -> (
              match redirect ~status ~headers with
              | Some next ->
                  (* A redirect's body is not needed. *)
                  abort_with t (R.Transport "download closed");
                  response ~status ~headers ~body:None;
                  return (L.Redirect (status, next))
              | None -> (
                  (* An error's body, up to what the error keeps. *)
                  let* body_res =
                    read_body_prefix t ~idle:timeout ~max:R.max_error_body
                  in
                  match body_res with
                  | Error e -> return (L.Failed (e, R.Retry.transport))
                  | Ok body ->
                      response ~status ~headers ~body:(Some body);
                      let e, verdict =
                        R.Retry.failure ~rules ~now:(now ()) ~headers ~status
                          body
                      in
                      return (L.Failed (e, verdict))))) )
    ~f:(function
      | Ok v -> return v
      | Stdlib.Error (R.Error e) ->
          raise (R.Error (R.Deadline.failed deadline ~now:(now ()) e))
      | Stdlib.Error e -> raise e)

let close (d : download) = Pipe.close_read d.body

(* A stream being read, as every runner reads it. *)
module Reader = R.Stream_reader (struct
  type 'a t = 'a Deferred.t

  let return = Deferred.return
  let bind d f = Deferred.bind d ~f
  let map f d = Deferred.map d ~f
  let fail e = raise e

  let catch f h =
    Deferred.bind (Monitor.try_with ~extract_exn:true f) ~f:(function
      | Ok v -> return v
      | Stdlib.Error e -> h e)
end)

(* The body's next piece, with [reading] told whether a read waits, for the
   idle timeout. *)
let read_piece ~reading (d : download) () =
  reading true;
  Pipe.read d.body >>= fun r ->
  reading false;
  match r with
  | `Ok c -> return (Some c)
  | `Eof -> (
      d.transfer >>| function Ok () -> None | Error e -> raise (R.Error e))

(* [stream_with]'s and [with_stream]'s [ready]: an event stream (or any
   response, without [whole]) read up to its first item within the
   attempt, so that a failure before it is retried as the call's
   [verdict] says ([Fail] by default); another response given whole. *)
let stream_ready ~event_stream ?whole ~on_fail ~before ~on_item make ~reading d
    =
  match whole with
  | Some _ when not (event_stream d.headers) ->
      return (L.Done (d, `Whole reading))
  | _ -> (
      Monitor.try_with ~extract_exn:true (fun () ->
          let st =
            Reader.make ~on_fail:(on_fail d) ~before ~on_item
              ~read:(read_piece ~reading d) (make ())
          in
          Reader.first st >>| fun () -> st)
      >>| function
      | Ok st -> L.Done (d, `Stream st)
      | Error e -> (
          close d;
          match e with R.Error e -> L.Failed (e, R.Retry.Fail) | e -> raise e))

let with_content_type headers content_type =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "content-type") headers
  @ [ ("Content-Type", content_type) ]

(* [k request] with the provider's headers. *)
let with_provided ?provider ~headers request k =
  match (provider : credentials option) with
  | None -> k request
  | Some f ->
      Deferred.bind (f ()) ~f:(fun provided ->
          k (R.add_credentials ~keep:(List.map fst headers) provided request))

let upload_with_log ?provider ?base_url ?(timeout = 60.) ?content_type ?length
    ?(headers = []) ?(on_response = fun ~status:_ ~headers:_ -> ()) ~limiter
    ~rules ~log ~agent ?user_agent ~auth chunks op =
  later @@ fun () ->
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
  let request =
    { request with headers = with_content_type request.headers content_type }
  in
  let meth = request.meth and url = request.url in
  (* Paced as any request; redirects are not followed (the body is a
     stream). *)
  pace limiter ~mutation:(upload_mutation op meth) @@ fun () ->
  (* The provider's headers, asked for once the pacing allows the request.
     A 401 is not retried: the body, a stream, cannot be sent again. *)
  with_provided ?provider ~headers request @@ fun request ->
  report log (fun () -> R.Log.Request { meth; url; attempt = 1; body = None });
  let started = now () in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    raise (R.Error error)
  in
  (* The timeout is an idle timeout: the body is sent for as long as it
     progresses, then the response must come within [timeout]. *)
  let t = start ~upload:(length, chunks) request in
  watch t ~idle:timeout;
  let* h =
    Deferred.choose
      [
        Deferred.choice (Ivar.read t.head)
          (Result.map_error (fun m -> R.Transport m));
        Deferred.choice t.finished (fun _ ->
            Error (Option.value t.failure ~default:(R.Transport "no response")));
      ]
  in
  let h = match (h, t.failure) with Error _, Some e -> Error e | h, _ -> h in
  match h with
  | Error e -> fail e
  | Ok (status, headers) -> (
      let* body = read_body t ~idle:timeout in
      match body with
      | Error e -> fail e
      | Ok body -> (
          response log ~meth ~url ~attempt:1 ~started ~status ~headers
            ~body:(Some body);
          on_response ~status ~headers;
          match
            R.Retry.decode ~rules ~now:(now ()) ~headers op ~status body
          with
          | `Ok v -> return v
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
    'a Deferred.t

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
    'b Deferred.t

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
    ?on_item:('i -> unit Deferred.t) ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    'r Deferred.t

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
    (('i, 'r) reader -> 'b Deferred.t) ->
    'b Deferred.t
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
    ('acc -> ('r, 'i) page -> 'acc Deferred.t) ->
    'acc ->
    ('r, 'i) page Openapi_runtime.op ->
    'acc Deferred.t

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
    'i list Deferred.t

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
    ('i, exn) result Pipe.Reader.t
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
  val sleep : float -> unit Deferred.t
  val now : unit -> float

  module Client : sig
    type t

    type credentials =
      ?rejected:(string * string) list ->
      unit ->
      (string * string) list Deferred.t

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
    Openapi_runtime.raw Deferred.t

  include
    PAGES
      with type client := Client.t
       and type ('r, 'i) page := 'i Openapi_runtime.page

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Pipe.Reader.t;
    transfer : (unit, Openapi_runner.error) result Deferred.t;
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
    download Deferred.t

  val upload :
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?credentials:bool ->
    Client.t ->
    string Pipe.Reader.t ->
    'a Openapi_runtime.op ->
    'a Deferred.t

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
      'a Deferred.t;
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
      Openapi_runtime.raw Deferred.t;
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
      ('acc -> 'a Openapi_runtime.page -> 'acc Deferred.t) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc Deferred.t;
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
      'a list Deferred.t;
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
      ('a, exn) result Pipe.Reader.t;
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
      download Deferred.t;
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
      'b Deferred.t;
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
      ?on_item:('i -> unit Deferred.t) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r Deferred.t;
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
      (('i, 'r) reader -> 'b Deferred.t) ->
      'b Deferred.t;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      string Pipe.Reader.t ->
      'a Openapi_runtime.op ->
      'a Deferred.t;
  }

  val bound : Client.t -> bound

  module Io : Openapi_runner.IO with type 'a t = 'a Deferred.t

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
  let sleep = sleep
  let now = now

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Pipe.Reader.t;
    transfer : (unit, R.error) result Deferred.t;
  }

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

  module Client = struct
    (* Its settings, its own pacing, and its cache (conditional requests). *)
    type t = {
      config : R.Config.t;
      limiter : limiter;
      cache : R.Cache.t option;
      headers : (string * string) list;
      provider : credentials option;
    }

    (* A Content-Type or User-Agent would replace the body's or the
       computed one. *)
    let client_headers =
      List.filter (fun (k, _) ->
          not
            (List.mem (String.lowercase_ascii k)
               [ "content-type"; "user-agent" ]))

    let of_config ?cache ?(headers = []) ?credentials config =
      {
        config;
        limiter = make_limiter A.pacing;
        cache;
        headers = client_headers headers;
        provider = credentials;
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

    let with_credentials c f = { c with provider = Some f }

    let with_base_url c base_url =
      { c with config = { c.config with base_url } }

    let headers c = c.headers

    type nonrec credentials = credentials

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
      ?deadline:(R.Deadline.make ~now:(now ()) ~path:op.R.path deadline)
      ~ready:(fun ~reading:_ d -> return (L.Done d))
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
    let deadline_failed e =
      match e with
      | R.Error e -> R.Error (R.Deadline.failed deadline ~now:(now ()) e)
      | e -> e
    in
    (* The last progress, a piece of the body read or an item taken: with
       [count_pauses], the reader's pauses count from it, as libcurl's
       transfer, which buffers the body, cannot tell them. *)
    let last = ref (now ()) in
    (* A failure of [next]: with the deadline's context, the body closed. *)
    let on_fail d e =
      let e = deadline_failed e in
      close d;
      e
    in
    let before () =
      let t = now () in
      match deadline with
      | Some dl when R.Deadline.passed deadline ~now:t ->
          Some (Error (R.Deadline.error dl ~now:t))
      | _ -> None
    in
    download_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ~only_reads:true
      ~ready:(fun ~reading d ->
        stream_ready ~event_stream ?whole ~on_fail ~before
          ~on_item:(fun () -> last := now ())
          make
          ~reading:(fun b ->
            if not b then last := now ();
            reading b)
          d)
      c op
    >>= fun (d, st) ->
    (* Once [f] is done: a [next] still waiting, or called then, gives
       [None], rather than failing in a monitor that is gone. *)
    let reader = ref None in
    Monitor.protect
      ~finally:(fun () ->
        Option.iter Reader.close !reader;
        close d;
        return ())
      (fun () ->
        (match (st, whole) with
          | `Stream st, _ -> return st
          | `Whole _, None -> assert false
          | `Whole reading, Some whole -> (
              Monitor.try_with ~extract_exn:true (fun () ->
                  (* Read with reads that the idle timeout watches. *)
                  let rec read_all acc =
                    reading true;
                    Pipe.read d.body >>= fun r ->
                    reading false;
                    match r with
                    | `Ok c -> read_all (c :: acc)
                    | `Eof -> return (List.rev acc)
                  in
                  read_all [] >>= fun chunks ->
                  d.transfer >>| function
                  | Error e -> raise (Error e)
                  | Ok () -> (
                      match
                        R.of_http ~headers:d.headers op ~status:d.status
                          (String.concat "" chunks)
                      with
                      | Ok v ->
                          Reader.of_result ~on_fail:(on_fail d) ~before
                            (whole v)
                      | Error e -> raise (Error e)))
              >>| function
              | Ok st -> st
              | Error e -> raise (deadline_failed e)))
        >>= fun st ->
        reader := Some st;
        if count_pauses then (
          let idle = Client.timeout c timeout in
          last := now ();
          let rec watch () =
            if not (Reader.active st) then return ()
            else
              let remaining = idle -. (now () -. !last) in
              if remaining <= 0. then (
                (* The timeout wins over what a read waiting then sees. *)
                Reader.abort st (Error (R.Retry.timed_out idle));
                close d;
                return ())
              else sleep remaining >>= watch
          in
          don't_wait_for (watch ()));
        let next () = Reader.next st in
        let result () =
          match Reader.result st with
          | Some r -> r
          | None ->
              invalid_arg
                "Openapi_async.with_stream: the result of a stream not read to \
                 its end"
        in
        f { next; result })

  let with_stream ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?whole c make op f =
    with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials
      ?deadline:(R.Deadline.make ~now:(now ()) ~path:op.R.path deadline)
      ?count_pauses ?whole c make op f

  let stream_with ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?(on_item = fun _ -> return ()) ?whole c make op =
    let deadline = R.Deadline.make ~now:(now ()) ~path:op.R.path deadline in
    (* No item once the deadline has passed: an [on_item] cannot be
       cancelled, but the next one is not called. *)
    let on_item i =
      let now = now () in
      match deadline with
      | Some d when R.Deadline.passed deadline ~now ->
          raise (Error (R.Deadline.error d ~now))
      | _ -> on_item i
    in
    with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?whole c make op (fun r ->
        let rec loop () =
          r.next () >>= function
          | Some i -> on_item i >>= loop
          | None -> return (r.result ())
        in
        loop ())

  let upload ?timeout:t ?content_type ?length ?headers ?on_response
      ?(credentials = true) (c : Client.t) chunks op =
    upload_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t) ?content_type
      ?length ?headers ?on_response ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      chunks (Client.client_op c op)

  module P = R.Poll.Make (struct
    type 'a t = 'a Deferred.t

    let return = return
    let bind x f = Deferred.bind x ~f
    let fail e = raise e

    let catch f h =
      Deferred.bind (Monitor.try_with ~extract_exn:true f) ~f:(function
        | Ok v -> return v
        | Stdlib.Error e -> h e)
  end)

  let poll ?timeout:t ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials ?deadline ?min_timeout ?backoff ?first
      (c : Client.t) ready op =
    P.poll ~sleep ~now ?deadline ?min_timeout ?backoff ?first ~path:op.R.path
      ready ~send:(fun ~timeout ~retry:cut ->
        run
          ~timeout:(timeout (Client.timeout c t))
          ~retry:(cut (Client.retry c retry))
          ?idempotent ?follow_redirects ?headers ?on_response ?on_retry ?verdict
          ?credentials c op)

  (* Each item is written once the one before has been read, so the next
     page is requested once the last item of a page has been read. *)
  let items ?timeout ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials c op =
    let r, w = Pipe.create () in
    let rec page sent op =
      Deferred.bind
        (Monitor.try_with ~extract_exn:true (fun () ->
             run ?timeout ?retry ?idempotent ?follow_redirects ?headers
               ?on_response ?on_retry ?verdict ?credentials c op))
        ~f:(function
          | Stdlib.Error e ->
              Deferred.map (Pipe.write_if_open w (Stdlib.Error e)) ~f:(fun () ->
                  Pipe.close w)
          | Ok (p : _ R.page) ->
              let rec write = function
                | _ when Pipe.is_closed w -> return ()
                | [] -> (
                    match R.follow_page sent op p with
                    | Some (op, sent) -> page sent op
                    | None ->
                        Pipe.close w;
                        return ()
                    | exception (R.Error _ as e) ->
                        Deferred.map (Pipe.write_if_open w (Stdlib.Error e))
                          ~f:(fun () -> Pipe.close w))
                | i :: l ->
                    Deferred.bind (Pipe.write w (Ok i)) ~f:(fun () -> write l)
              in
              write p.items)
    in
    don't_wait_for (page (R.first_page op) op);
    r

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
      'a Deferred.t;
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
      R.raw Deferred.t;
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
      ('acc -> 'a R.page -> 'acc Deferred.t) ->
      'acc ->
      'a R.page R.op ->
      'acc Deferred.t;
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
      'a list Deferred.t;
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
      ('a, exn) result Pipe.Reader.t;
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
      download Deferred.t;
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
      'b Deferred.t;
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
      ?on_item:('i -> unit Deferred.t) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r Deferred.t;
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
      (('i, 'r) reader -> 'b Deferred.t) ->
      'b Deferred.t;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      string Pipe.Reader.t ->
      'a R.op ->
      'a Deferred.t;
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

  (* For code written once for every runner. *)

  module Io = struct
    type 'a t = 'a Deferred.t

    let return = Deferred.return
    let bind d f = Deferred.bind d ~f
    let map f d = Deferred.map d ~f
    let fail e = raise e

    let catch f h =
      Deferred.bind (Monitor.try_with ~extract_exn:true f) ~f:(function
        | Ok v -> return v
        | Stdlib.Error e -> h e)
  end

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      Deferred.map
        (Monitor.try_with ~extract_exn:true (fun () -> run client op))
        ~f:(function
          | Ok v -> Ok v
          | Stdlib.Error (R.Error e) -> Stdlib.Error e
          | Stdlib.Error e -> raise e)
  end
end

include (
  Make
    (R.Default_api) :
      S with type download := download and type retry := retry)
