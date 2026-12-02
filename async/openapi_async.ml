module R = Openapi_runtime
open Async_kernel

let () = Curl.global_init Curl.CURLINIT_GLOBALALL

exception Aborted

let ( let* ) d f = Deferred.bind d ~f
let return = Deferred.return

type retry = R.Retry.t = {
  max_retries : int;
  initial_delay : float;
  max_delay : float;
  max_retry_after : float;
  rate_limit_delay : float option;
}

let default_retry = R.Retry.default
let no_retry = R.Retry.none
let sleep s = Clock_ns.after (Core.Time_ns.Span.of_sec s)
let now = Unix.gettimeofday

(* The curl side: runs in a helper thread, which does not hold the Async
   lock, and reaches Async with [in_async]. *)

let in_async f = Async_unix.Thread_safe.run_in_async_wait_exn f

let parse_header line =
  match String.index_opt line ':' with
  | Some i -> Some (String.trim (String.sub line 0 i), String.trim (String.sub line (i + 1) (String.length line - i - 1)))
  | None -> None

let parse_status_code line =
  match List.filter (( <> ) "") (String.split_on_char ' ' line) with
  | _ :: code :: _ -> Option.value ~default:0 (int_of_string_opt code)
  | _ -> 0

let format_header (k, v) = if v = "" then k ^ ";" else k ^ ": " ^ v
let has_header name headers = List.exists (fun (k, _) -> String.lowercase_ascii k = name) headers

(* [perform r] runs the transfer. [on_head] gets the final status and
   headers; [on_data] each chunk of the body, and returns [false] to abort.
   [upload]: the optional length of the request body, and a function giving
   its next chunk ([""] at the end). *)
let perform ?upload ~abort ~on_head ~on_data (r : R.http_request) =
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
      (* A status line starts a new response (100 Continue, proxy CONNECT);
         the blank line ends it. Checking [get_responsecode] skips proxy
         [200 Connection established] headers where only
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
      (* Called at least once a second, even when idle: aborts timed-out
         transfers. *)
      Curl.set_noprogress c false;
      Curl.set_xferinfofunction c (fun _ _ _ _ -> Atomic.get abort);
      Curl.perform c;
      on_head (Curl.get_responsecode c, List.rev !hs))

type transfer = {
  head : (int * (string * string) list, string) result Ivar.t;
  chunks : string Pipe.Reader.t;
  finished : (unit, string) result Deferred.t;
  abort : bool Atomic.t;
  aborted : unit Ivar.t;
  mutable last : float;  (** The last progress (see [start]). *)
  mutable failure : R.error option;  (** Why the transfer was aborted. *)
  mutable over : bool;  (** Set before the pipe is closed at the end. *)
}

(* [in_thread f]: [f ()] in a thread of its own, not in Async's pool: a
   transfer occupies its thread for as long as it lasts, and a pool would
   make other requests wait (with their timeouts running), or run out. *)
let in_thread f =
  let result = Ivar.create () in
  ignore
    (Thread.create
       (fun () ->
         let r = match f () with v -> Ok v | exception e -> Error e in
         in_async (fun () -> return (Ivar.fill_if_empty result r)))
       ());
  Deferred.map (Ivar.read result) ~f:(function Ok v -> v | Error e -> raise e)

(* Progress, for the idle timeout: data arriving, the reader taking it
   (a write into the pipe completing), and upload chunks being taken. *)
let start ?upload (r : R.http_request) =
  let head = Ivar.create () in
  let chunks, writer = Pipe.create () in
  Pipe.set_size_budget writer 16;
  let abort = Atomic.make false in
  let aborted = Ivar.create () in
  let t_ref = ref None in
  let touch () = Option.iter (fun t -> t.last <- now ()) !t_ref in
  let on_head h = in_async (fun () -> return (Ivar.fill_if_empty head (Ok h))) in
  let on_data d =
    (not (Atomic.get abort))
    && in_async (fun () ->
           touch ();
           if Pipe.is_closed writer then return false
           else
             Deferred.choose
               [
                 Deferred.choice (Pipe.write writer d) (fun () ->
                     touch ();
                     true);
                 Deferred.choice (Ivar.read aborted) (fun () -> false);
               ])
  in
  let upload =
    Option.map
      (fun (length, body) ->
        ( length,
          fun () ->
            if Atomic.get abort then raise Aborted;
            (* [""] ends the body for curl: skip empty chunks; wake up if
               cancelled while waiting on a stalled pipe. *)
            let rec next () =
              Deferred.bind
                (Deferred.choose
                   [
                     Deferred.choice (Pipe.read body) (fun x -> `Read x);
                     Deferred.choice (Ivar.read aborted) (fun () -> `Aborted);
                   ])
                ~f:(function
                  | `Aborted -> return `Aborted
                  | `Read `Eof ->
                      touch ();
                      return `Eof
                  | `Read (`Ok "") -> next ()
                  | `Read (`Ok s) ->
                      touch ();
                      return (`Chunk s))
            in
            match in_async next with `Aborted -> raise Aborted | `Eof -> "" | `Chunk s -> s ))
      upload
  in
  let finished =
    in_thread (fun () ->
        match perform ?upload ~abort ~on_head ~on_data r with
        | () -> Ok ()
        | exception Curl.CurlException (code, _, _) -> Error (Curl.strerror code)
        | exception e -> Error (Printexc.to_string e))
  in
  let finished =
    Deferred.map finished ~f:(fun res ->
        (match res with Error m -> Ivar.fill_if_empty head (Error m) | Ok () -> ());
        Option.iter (fun t -> t.over <- true) !t_ref;
        Pipe.close writer;
        res)
  in
  let t = { head; chunks; finished; abort; aborted; last = now (); failure = None; over = false } in
  t_ref := Some t;
  t

(* Abort [t], with [error] as the reason (the first one stays). *)
let abort_with t error =
  if t.failure = None then t.failure <- Some error;
  Atomic.set t.abort true;
  Ivar.fill_if_empty t.aborted ();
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
   seconds, until [t] is over. Closing the body pipe aborts at once. *)
let watch t ~idle =
  t.last <- now ();
  let over = Deferred.ignore_m t.finished in
  let rec loop () =
    if Deferred.is_determined over then return ()
    else
      let remaining = idle -. (now () -. t.last) in
      if remaining <= 0. then begin
        abort_with t (R.Retry.timed_out idle);
        return ()
      end
      else Deferred.bind (Deferred.any [ sleep remaining; over ]) ~f:loop
  in
  don't_wait_for (loop ());
  (* Closed by the reader, not by the transfer's end. *)
  upon (Pipe.closed t.chunks) (fun () -> if not t.over then abort_with t (R.Transport "download closed"))

(* [d] within [timeout] seconds, else abort [t]. *)
let with_timeout t timeout d =
  Deferred.map (Clock_ns.with_timeout (Core.Time_ns.Span.of_sec (Float.max 0. timeout)) d) ~f:(function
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

(* The whole response. *)
let send ?upload ~timeout r =
  let t = start ?upload r in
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

let response log ~meth ~url ~attempt ~started ~status ~headers =
  report log (fun () ->
      R.Log.Response { meth; url; attempt; status; duration = now () -. started; headers = R.rate_limit_headers headers })

(* An operation's request, as sent at every attempt (with its idempotency
   key), and whether it is idempotent. *)
let prepare ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op =
  R.Retry.prepare ~rules ?idempotent op (R.to_http ~base_url:(need_base_url base_url op) ~agent ?user_agent ~auth op)

let no_on_retry ~attempt:_ ~delay:_ _ = ()

module L = R.Loop (struct
  type 'a t = 'a Deferred.t

  let return = return
  let bind d f = Deferred.bind d ~f
  let fail e = raise e
end)

(* Pacing (Openapi_runtime.Pacing), with Async's throttles. *)
type limiter = {
  pacing : R.Pacing.t;
  all : unit Throttle.t option;
  mutations : unit Throttle.t option;
  schedule : R.Pacing.schedule;
}

let make_limiter (pacing : R.Pacing.t) =
  let throttle n = Throttle.create ~continue_on_error:true ~max_concurrent_jobs:n in
  {
    pacing;
    all = Option.map throttle pacing.max_concurrent;
    mutations = Option.map throttle pacing.max_concurrent_mutations;
    schedule = R.Pacing.schedule ();
  }

(* [pace lim ~meth f]: [f ()] once [lim] allows a request: a mutation
   waits for its own slot and its start, then any request for a slot. *)
let pace lim ~meth f =
  let use throttle f = match throttle with None -> f () | Some t -> Throttle.enqueue t f in
  if R.Pacing.mutating meth then
    use lim.mutations (fun () ->
        let d = R.Pacing.reserve lim.pacing lim.schedule ~now:(now ()) in
        if d > 0. then Deferred.bind (sleep d) ~f:(fun () -> use lim.all f) else use lim.all f)
  else use lim.all f

(* The retry and redirect loop (Openapi_runtime.Loop). *)
let loop ~log ~retry ~rules ~idempotent ~on_retry ~follow ~auth ~limiter request once =
  L.run ~log ~retry ~rules ~idempotent ~on_retry ~follow ~credentials:(R.Redirect.credentials auth) ~now ~sleep
    ~pace:(pace limiter) request once

let run_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?idempotent ?follow_redirects ?(on_retry = no_on_retry)
    ~limiter ~rules ~log ~agent ?user_agent ~auth op =
  let request, idempotent = prepare ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op in
  let follow = Option.value follow_redirects ~default:(R.Redirect.follows op) in
  loop ~log ~retry ~rules ~idempotent ~on_retry ~follow ~auth ~limiter request (fun ~attempt:_ ~response ~redirect request ->
      Deferred.map (send ~timeout request) ~f:(function
        | Error e -> L.Failed (e, R.Retry.transport)
        | Ok (status, headers, body) -> (
            response ~status ~headers;
            match redirect ~status ~headers with
            | Some next -> L.Redirect (status, next)
            | None -> (
                match R.Retry.decode ~rules ~now:(now ()) ~headers op ~status body with
                | `Ok v -> L.Done v
                | `Error (e, verdict) -> L.Failed (e, verdict)))))

let exchange_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?idempotent ?(follow_redirects = false)
    ?(on_retry = no_on_retry) ~limiter ~rules ~log ~agent ?user_agent ~auth op =
  let request, idempotent = prepare ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op in
  loop ~log ~retry ~rules ~idempotent ~on_retry ~follow:follow_redirects ~auth ~limiter request
    (fun ~attempt:_ ~response ~redirect request ->
      Deferred.map (send ~timeout request) ~f:(function
        | Error e -> L.Failed (e, R.Retry.transport)
        | Ok (status, headers, body) -> (
            response ~status ~headers;
            match redirect ~status ~headers with
            | Some next -> L.Redirect (status, next)
            | None -> L.Done { R.status; headers = List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers; body })))

let fold_pages_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules ~log ~agent
    ?user_agent ~auth f acc op =
  let rec loop acc op =
    let* page =
      run_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules ~log ~agent ?user_agent
        ~auth op
    in
    let* acc = f acc page in
    match R.next_page op page with Some op -> loop acc op | None -> return acc
  in
  loop acc op

let all_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules ~log ~agent ?user_agent
    ~auth op =
  Deferred.map
    (fold_pages_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules ~log ~agent
       ?user_agent ~auth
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

let download_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?idempotent ?(follow_redirects = true)
    ?(on_retry = no_on_retry) ~limiter ~rules ~log ~agent ?user_agent ~auth op =
  let request, idempotent = prepare ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op in
  loop ~log ~retry ~rules ~idempotent ~on_retry ~follow:follow_redirects ~auth ~limiter request
    (fun ~attempt:_ ~response ~redirect request ->
      let t = start request in
      let* h = with_timeout t timeout (Deferred.map (Ivar.read t.head) ~f:(Result.map_error (fun m -> R.Transport m))) in
      match h with
      | Error e -> return (L.Failed (e, R.Retry.transport))
      | Ok (status, headers) when status >= 200 && status < 300 ->
          response ~status ~headers;
          watch t ~idle:timeout;
          return (L.Done { status; headers; body = t.chunks; transfer = outcome t })
      | Ok (status, headers) -> (
          let* body_res = read_body t ~idle:timeout in
          match body_res with
          | Error e -> return (L.Failed (e, R.Retry.transport))
          | Ok body -> (
              response ~status ~headers;
              match redirect ~status ~headers with
              | Some next -> return (L.Redirect (status, next))
              | None ->
                  let e, verdict = R.Retry.failure ~rules ~now:(now ()) ~headers ~status body in
                  return (L.Failed (e, verdict)))))

let with_content_type headers content_type =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "content-type") headers @ [ ("Content-Type", content_type) ]

let upload_with_log ?base_url ?(timeout = 60.) ?content_type ?length ~limiter ~rules ~log ~agent ?user_agent ~auth chunks op =
  let content_type =
    match (content_type, (op : _ R.op).body) with
    | Some ct, _ -> ct
    | None, Some (R.Raw_body { content_type; _ }) -> content_type
    | None, _ -> "application/octet-stream"
  in
  let request = R.to_http ~base_url:(need_base_url base_url op) ~agent ?user_agent ~auth { (op : _ R.op) with body = None } in
  let request = { request with headers = with_content_type request.headers content_type } in
  let meth = request.meth and url = request.url in
  (* Paced as any request; redirects are not followed (the body is a
     stream). *)
  pace limiter ~meth @@ fun () ->
  report log (fun () -> R.Log.Request { meth; url; attempt = 1 });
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
        Deferred.choice (Ivar.read t.head) (Result.map_error (fun m -> R.Transport m));
        Deferred.choice t.finished (fun _ -> Error (Option.value t.failure ~default:(R.Transport "no response")));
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
          response log ~meth ~url ~attempt:1 ~started ~status ~headers;
          match R.Retry.decode ~rules ~now:(now ()) ~headers op ~status body with
          | `Ok v -> return v
          | `Error (e, _) -> fail e))

module type S = sig
  type retry = R.Retry.t = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
  }

  val default_retry : retry

  val no_retry : retry
  val sleep : float -> unit Deferred.t
  val now : unit -> float

  val run :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.op ->
    'a Deferred.t

  val exchange :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.op ->
    R.raw Deferred.t

  val fold_pages :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    ('acc -> 'a R.page -> 'acc Deferred.t) ->
    'acc ->
    'a R.page R.op ->
    'acc Deferred.t

  val all :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.page R.op ->
    'a list Deferred.t

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Pipe.Reader.t;
    transfer : (unit, R.error) result Deferred.t;
  }

  val download :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.op ->
    download Deferred.t

  val upload :
    ?base_url:string ->
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    string Pipe.Reader.t ->
    'a R.op ->
    'a Deferred.t

  module Client : sig
    type t

    val make :
      ?base_url:string ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(R.Log.event -> unit) ->
      ?user_agent:string ->
      R.auth ->
      t

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(R.Log.event -> unit) ->
      ?user_agent:string ->
      unit ->
      t

    val of_config : R.Config.t -> t
    val config : t -> R.Config.t

    val run :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.op ->
      'a Deferred.t

    val exchange :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.op ->
      R.raw Deferred.t

    val fold_pages :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      ('acc -> 'a R.page -> 'acc Deferred.t) ->
      'acc ->
      'a R.page R.op ->
      'acc Deferred.t

    val all :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.page R.op ->
      'a list Deferred.t

    val download :
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.op ->
      download Deferred.t

    val upload :
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      t ->
      string Pipe.Reader.t ->
      'a R.op ->
      'a Deferred.t
  end

  module Io : R.IO with type 'a t = 'a Deferred.t

  module Runner : R.RUNNER with module Io = Io and type client = Client.t
end

(* An API's instance: its default base URL, logger, User-Agent and
   environment. *)
module Make (A : R.API) = struct
  type nonrec retry = retry = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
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

  (* The pacing of the functions without client. *)
  let limiter = make_limiter A.pacing
  (* An operation without a base URL of its own has the API's. *)
  let api_op (op : _ R.op) = match op.base_url with Some _ -> op | None -> { op with base_url = A.base_url }
  let auth_of auth = R.with_headers A.headers auth

  let run ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ?log ?user_agent ~auth op =
    run_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules
      ~log:(redact (A.log log)) ~agent ?user_agent ~auth:(auth_of auth) (api_op op)

  let exchange ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ?log ?user_agent ~auth op =
    exchange_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules
      ~log:(redact (A.log log)) ~agent ?user_agent ~auth:(auth_of auth) (api_op op)

  let fold_pages ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ?log ?user_agent ~auth f acc op =
    fold_pages_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules
      ~log:(redact (A.log log)) ~agent ?user_agent ~auth:(auth_of auth) f acc (api_op op)

  let all ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ?log ?user_agent ~auth op =
    all_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules
      ~log:(redact (A.log log)) ~agent ?user_agent ~auth:(auth_of auth) (api_op op)

  let download ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ?log ?user_agent ~auth op =
    download_with_log ?base_url ?timeout ?retry ?idempotent ?follow_redirects ?on_retry ~limiter ~rules
      ~log:(redact (A.log log)) ~agent ?user_agent ~auth:(auth_of auth) (api_op op)

  let upload ?base_url ?timeout ?content_type ?length ?log ?user_agent ~auth chunks op =
    upload_with_log ?base_url ?timeout ?content_type ?length ~limiter ~rules ~log:(redact (A.log log)) ~agent
      ?user_agent ~auth:(auth_of auth) chunks (api_op op)

  module Client = struct
    (* Its settings, and its own pacing. *)
    type t = { config : R.Config.t; limiter : limiter }

    let of_config config = { config; limiter = make_limiter A.pacing }

    let make ?base_url ?timeout ?retry ?log ?user_agent auth =
      of_config (R.Config.make ?base_url ?timeout ?retry ?log:(A.log log) ?user_agent auth)

    let from_env ?getenv ?timeout ?retry ?log ?user_agent () =
      of_config (A.config_from_env ?getenv ?timeout ?retry ?log ?user_agent ())

    let config c = c.config
    let timeout c t = Option.value t ~default:c.config.timeout
    let retry c r = Option.value r ~default:c.config.retry

    let run ?timeout:t ?retry:r ?idempotent ?follow_redirects ?on_retry c op =
      run_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ~retry:(retry c r) ?idempotent
        ?follow_redirects ?on_retry ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
        ~auth:(auth_of c.config.auth) (api_op op)

    let exchange ?timeout:t ?retry:r ?idempotent ?follow_redirects ?on_retry c op =
      exchange_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ~retry:(retry c r) ?idempotent
        ?follow_redirects ?on_retry ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
        ~auth:(auth_of c.config.auth) (api_op op)

    let fold_pages ?timeout:t ?retry:r ?idempotent ?follow_redirects ?on_retry c f acc op =
      fold_pages_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ~retry:(retry c r) ?idempotent
        ?follow_redirects ?on_retry ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
        ~auth:(auth_of c.config.auth) f acc (api_op op)

    let all ?timeout:t ?retry:r ?idempotent ?follow_redirects ?on_retry c op =
      all_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ~retry:(retry c r) ?idempotent
        ?follow_redirects ?on_retry ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
        ~auth:(auth_of c.config.auth) (api_op op)

    let download ?timeout:t ?retry:r ?idempotent ?follow_redirects ?on_retry c op =
      download_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ~retry:(retry c r) ?idempotent
        ?follow_redirects ?on_retry ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
        ~auth:(auth_of c.config.auth) (api_op op)

    let upload ?timeout:t ?content_type ?length c chunks op =
      upload_with_log ?base_url:c.config.base_url ~timeout:(timeout c t) ?content_type ?length ~limiter:c.limiter
        ~rules ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent ~auth:(auth_of c.config.auth) chunks (api_op op)
  end

  (* For code written once for every runner. *)

  module Io = struct
    type 'a t = 'a Deferred.t

    let return = Deferred.return
    let bind d f = Deferred.bind d ~f
    let map f d = Deferred.map d ~f
    let fail e = raise e

    let catch f h =
      Deferred.bind (Monitor.try_with ~extract_exn:true f) ~f:(function Ok v -> return v | Error e -> h e)
  end

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      Deferred.map (Monitor.try_with ~extract_exn:true (fun () -> Client.run client op)) ~f:(function
        | Ok v -> Ok v
        | Error (R.Error e) -> Error e
        | Error e -> raise e)
  end
end

include (Make (R.Default_api) : S with type download := download and type retry := retry)
