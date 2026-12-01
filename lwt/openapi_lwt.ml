module R = Openapi_runtime

let ( let* ) = Lwt.bind

type retry = R.Retry.t = {
  max_retries : int;
  initial_delay : float;
  max_delay : float;
  max_retry_after : float;
  retryable : int -> bool;
}

let default_retry = R.Retry.default
let no_retry = R.Retry.none

let with_timeout timeout p =
  Lwt.pick [ p; Lwt.map (fun () -> Stdlib.Error `Timeout) (Openapi_http.sleep (Float.max 0. timeout)) ]

(* Reporting to the log function (Openapi_runtime.Log). *)
let report log event = match log with Some f -> f (event ()) | None -> ()

let error_msg = function Failure m -> m | e -> Printexc.to_string e

(* The base URL: given, or the API's (see Make). *)
let need_base_url = function Some u -> u | None -> invalid_arg "Openapi_lwt: no base URL (pass ~base_url)"

let run_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ~log
    ~agent ?user_agent ~auth op =
  let* request = Lwt.wrap (fun () -> R.to_http ~base_url:(need_base_url base_url) ~agent ?user_agent ~auth op) in
  let meth = request.meth and url = request.url in
  let rec loop attempt =
    report log (fun () -> R.Log.Request { meth; url; attempt });
    let started = Openapi_http.now () in
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Openapi_http.send request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Openapi_http.status; headers; body } -> (
        let now = Openapi_http.now () in
        report log (fun () -> R.Log.Response { meth; url; attempt; status; duration = now -. started });
        match R.Retry.decode ~retryable:retry.retryable ~now ~headers op ~status body with
        | `Ok v -> Lwt.return v
        | `Retry (e, hint) -> retry_or_fail attempt e hint
        | `Fail error ->
            report log (fun () -> R.Log.Failure { meth; url; attempt; error });
            Lwt.fail (R.Error error))
  and retry_or_fail attempt error retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        report log (fun () -> R.Log.Retry { meth; url; attempt; delay; error });
        on_retry ~attempt ~delay error;
        let* () = Openapi_http.sleep delay in
        loop (attempt + 1)
    | None ->
        report log (fun () -> R.Log.Failure { meth; url; attempt; error });
        Lwt.fail (R.Error error)
  in
  loop 1

let fold_pages_with_log ?base_url ?timeout ?retry ?on_retry ~log ~agent ?user_agent ~auth f acc op =
  let rec loop acc op =
    Lwt.bind (run_with_log ?base_url ?timeout ?retry ?on_retry ~log ~agent ?user_agent ~auth op) (fun page ->
        Lwt.bind (f acc page) (fun acc ->
            match R.next_page op page with Some op -> loop acc op | None -> Lwt.return acc))
  in
  loop acc op

let all_with_log ?base_url ?timeout ?retry ?on_retry ~log ~agent ?user_agent ~auth op =
  Lwt.map
    (fun l -> List.concat (List.rev l))
    (fold_pages_with_log ?base_url ?timeout ?retry ?on_retry ~log ~agent ?user_agent ~auth
       (fun acc (p : _ R.page) -> Lwt.return (p.items :: acc))
       [] op)

(* Streaming *)

type download = {
  status : int;
  headers : (string * string) list;
  body : string Lwt_stream.t;
  close : unit -> unit;
}

let transport_errors s =
  Lwt_stream.from (fun () ->
      Lwt.catch
        (fun () -> Lwt_stream.get s)
        (function
          | Lwt.Canceled -> Lwt.fail Lwt.Canceled
          | R.Error _ as e -> Lwt.fail e
          | e -> Lwt.fail (R.Error (R.Transport (error_msg e)))))

(* A watchdog: [fired] is resolved, and [on_fire] called, once [touch] has
   not been called for [idle] seconds; [stop] disarms it. *)
type watchdog = { touch : unit -> unit; stop : unit -> unit; fired : unit Lwt.t }

let watchdog ~idle ~on_fire =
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
      let remaining = idle -. (Openapi_http.now () -. !last) in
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
   aborted and reads fail with a timeout, never end. [close] aborts it at
   once; reads then fail. *)
let watched ~idle ~abort chunks =
  let failure = ref None in
  let fail_with e =
    if !failure = None then failure := Some e;
    abort ()
  in
  let w = watchdog ~idle ~on_fire:(fun () -> fail_with (R.Error (R.Retry.timed_out idle))) in
  let closed, close_w = Lwt.wait () in
  let close () =
    if !failure = None then begin
      fail_with (R.Error (R.Transport "download closed"));
      Lwt.wakeup_later close_w ()
    end;
    w.stop ()
  in
  let fail () = match !failure with Some e -> Lwt.fail e | None -> assert false in
  (* Made once: an [Lwt.map] of [w.fired] or [closed] per read would add a
     callback to them each time, never removed (they stay pending for the
     whole transfer): memory growing with the number of chunks. *)
  let stop = Lwt.map (fun () -> `Stop) (Lwt.choose [ w.fired; closed ]) in
  let body =
    Lwt_stream.from (fun () ->
        if !failure <> None then fail ()
        else begin
          w.touch ();
          Lwt.bind
            (Lwt.pick [ Lwt.map (fun c -> `Chunk c) (Lwt_stream.get chunks); stop ])
            (function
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
            match !failure with Some f -> Lwt.fail f | None -> Lwt.fail e))
  in
  (body, close)

let read_all s = Lwt.map (String.concat "") (Lwt_stream.to_list s)

(* The body of an error response, under the timeout as an idle timeout. *)
let read_error_body ~timeout ~abort chunks =
  let body, _ = watched ~idle:timeout ~abort (transport_errors chunks) in
  Lwt.catch
    (fun () -> Lwt.map Result.ok (read_all body))
    (function
      | Lwt.Canceled -> Lwt.fail Lwt.Canceled
      | R.Error (R.Transport m) -> Lwt.return (Stdlib.Error (`Transport m))
      | R.Error e -> Lwt.return (Stdlib.Error (`Error e))
      | e -> Lwt.return (Stdlib.Error (`Transport (error_msg e))))

let download_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ())
    ~log ~agent ?user_agent ~auth op =
  let* request = Lwt.wrap (fun () -> R.to_http ~base_url:(need_base_url base_url) ~agent ?user_agent ~auth op) in
  let meth = request.meth and url = request.url in
  let rec loop attempt =
    report log (fun () -> R.Log.Request { meth; url; attempt });
    let started = Openapi_http.now () in
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Openapi_http.send_stream request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Openapi_http.s_status; s_headers; chunks; abort } when s_status >= 200 && s_status < 300 ->
        report log (fun () ->
            R.Log.Response { meth; url; attempt; status = s_status; duration = Openapi_http.now () -. started });
        let body, close = watched ~idle:timeout ~abort (transport_errors chunks) in
        Lwt.return { status = s_status; headers = s_headers; body; close }
    | Ok { Openapi_http.s_status; s_headers; chunks; abort } -> (
        let* body_res = read_error_body ~timeout ~abort chunks in
        match body_res with
        | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
        | Stdlib.Error (`Error e) -> retry_or_fail attempt e None
        | Ok body ->
            let now = Openapi_http.now () in
            report log (fun () -> R.Log.Response { meth; url; attempt; status = s_status; duration = now -. started });
            let e = R.Retry.failure ~headers:s_headers ~status:s_status body in
            if retry.retryable s_status then retry_or_fail attempt e (R.Retry.retry_after ~now s_headers)
            else (
              report log (fun () -> R.Log.Failure { meth; url; attempt; error = e });
              Lwt.fail (R.Error e)))
  and retry_or_fail attempt error retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        report log (fun () -> R.Log.Retry { meth; url; attempt; delay; error });
        on_retry ~attempt ~delay error;
        let* () = Openapi_http.sleep delay in
        loop (attempt + 1)
    | None ->
        report log (fun () -> R.Log.Failure { meth; url; attempt; error });
        Lwt.fail (R.Error error)
  in
  loop 1

let with_content_type headers content_type =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "content-type") headers @ [ ("Content-Type", content_type) ]

let upload_with_log ?base_url ?(timeout = 60.) ?content_type ?length ~log ~agent ?user_agent ~auth chunks op =
  let* request =
    Lwt.wrap (fun () ->
        let content_type =
          match (content_type, (op : _ R.op).body) with
          | Some ct, _ -> ct
          | None, Some (R.Raw_body { content_type; _ }) -> content_type
          | None, _ -> "application/octet-stream"
        in
        let request = R.to_http ~base_url:(need_base_url base_url) ~agent ?user_agent ~auth { (op : _ R.op) with body = None } in
        { request with headers = with_content_type request.headers content_type })
  in
  let meth = request.meth and url = request.url in
  report log (fun () -> R.Log.Request { meth; url; attempt = 1 });
  let started = Openapi_http.now () in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    Lwt.fail (R.Error error)
  in
  (* The timeout is an idle timeout: the body is sent for as long as it
     progresses (the backend takes chunks), then the response must come
     within [timeout]. *)
  let w = watchdog ~idle:timeout ~on_fire:ignore in
  let chunks =
    Lwt_stream.from (fun () ->
        Lwt.map
          (fun c ->
            w.touch ();
            c)
          (Lwt_stream.get chunks))
  in
  let* result =
    Lwt.pick
      [
        Lwt.map (Result.map_error (fun m -> `Transport m)) (Openapi_http.send_stream ~body:(length, chunks) request);
        Lwt.map (fun () -> Stdlib.Error `Timeout) w.fired;
      ]
  in
  w.stop ();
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
              R.Log.Response { meth; url; attempt = 1; status = s_status; duration = Openapi_http.now () -. started });
          match R.of_http ~headers:s_headers op ~status:s_status body with
          | Ok v -> Lwt.return v
          | Stdlib.Error e -> fail e))

module type S = sig
  exception Error of R.error

  type retry = R.Retry.t = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    retryable : int -> bool;
  }

  val default_retry : retry
  val no_retry : retry

  val run :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.op ->
    'a Lwt.t

  val fold_pages :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    ('acc -> 'a R.page -> 'acc Lwt.t) ->
    'acc ->
    'a R.page R.op ->
    'acc Lwt.t

  val all :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.page R.op ->
    'a list Lwt.t

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }

  val download :
    ?base_url:string ->
    ?timeout:float ->
    ?retry:retry ->
    ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    'a R.op ->
    download Lwt.t

  val upload :
    ?base_url:string ->
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?log:(R.Log.event -> unit) ->
    ?user_agent:string ->
    auth:R.auth ->
    string Lwt_stream.t ->
    'a R.op ->
    'a Lwt.t

  module Io : R.IO with type 'a t = 'a Lwt.t

  module Client : sig
    type t

    val make :
      ?base_url:string -> ?timeout:float -> ?retry:retry -> ?log:(R.Log.event -> unit) -> ?user_agent:string -> R.auth -> t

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
      ?timeout:float -> ?retry:retry -> ?on_retry:(attempt:int -> delay:float -> R.error -> unit) -> t -> 'a R.op -> 'a Lwt.t

    val fold_pages :
      ?timeout:float ->
      ?retry:retry ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      ('acc -> 'a R.page -> 'acc Lwt.t) ->
      'acc ->
      'a R.page R.op ->
      'acc Lwt.t

    val all :
      ?timeout:float ->
      ?retry:retry ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.page R.op ->
      'a list Lwt.t

    val download :
      ?timeout:float ->
      ?retry:retry ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      t ->
      'a R.op ->
      download Lwt.t

    val upload : ?timeout:float -> ?content_type:string -> ?length:int -> t -> string Lwt_stream.t -> 'a R.op -> 'a Lwt.t
  end

  module Runner : R.RUNNER with module Io = Io and type client = Client.t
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
    retryable : int -> bool;
  }

  let default_retry = default_retry
  let no_retry = no_retry
  let agent = A.user_agent
  let base base_url = match base_url with Some _ -> base_url | None -> A.base_url
  let auth_of auth = R.with_headers A.headers auth

  let run ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
    run_with_log ?base_url:(base base_url) ?timeout ?retry ?on_retry ~log:(A.log log) ~agent ?user_agent ~auth:(auth_of auth) op

  let fold_pages ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth f acc op =
    fold_pages_with_log ?base_url:(base base_url) ?timeout ?retry ?on_retry ~log:(A.log log) ~agent ?user_agent ~auth:(auth_of auth) f
      acc op

  let all ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
    all_with_log ?base_url:(base base_url) ?timeout ?retry ?on_retry ~log:(A.log log) ~agent ?user_agent ~auth:(auth_of auth) op

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : string Lwt_stream.t;
    close : unit -> unit;
  }

  let download ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
    download_with_log ?base_url:(base base_url) ?timeout ?retry ?on_retry ~log:(A.log log) ~agent ?user_agent ~auth:(auth_of auth) op

  let upload ?base_url ?timeout ?content_type ?length ?log ?user_agent ~auth chunks op =
    upload_with_log ?base_url:(base base_url) ?timeout ?content_type ?length ~log:(A.log log) ~agent ?user_agent
      ~auth:(auth_of auth)
      chunks op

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
    type t = R.Config.t

    let make ?base_url ?timeout ?retry ?log ?user_agent auth =
      R.Config.make ?base_url ?timeout ?retry ?log:(A.log log) ?user_agent auth

    let from_env = A.config_from_env
    let of_config c = c
    let config c = c

    let run ?timeout ?retry ?on_retry (c : t) op =
      run_with_log ?base_url:(base c.base_url) ~timeout:(Option.value timeout ~default:c.timeout)
        ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ~agent ?user_agent:c.user_agent ~auth:(auth_of c.auth) op

    let fold_pages ?timeout ?retry ?on_retry (c : t) f acc op =
      fold_pages_with_log ?base_url:(base c.base_url) ~timeout:(Option.value timeout ~default:c.timeout)
        ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ~agent ?user_agent:c.user_agent ~auth:(auth_of c.auth) f acc op

    let all ?timeout ?retry ?on_retry (c : t) op =
      all_with_log ?base_url:(base c.base_url) ~timeout:(Option.value timeout ~default:c.timeout)
        ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ~agent ?user_agent:c.user_agent ~auth:(auth_of c.auth) op

    let download ?timeout ?retry ?on_retry (c : t) op =
      download_with_log ?base_url:(base c.base_url) ~timeout:(Option.value timeout ~default:c.timeout)
        ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ~agent ?user_agent:c.user_agent ~auth:(auth_of c.auth) op

    let upload ?timeout ?content_type ?length (c : t) chunks op =
      upload_with_log ?base_url:(base c.base_url) ~timeout:(Option.value timeout ~default:c.timeout) ?content_type ?length
        ~log:c.log ~agent ?user_agent:c.user_agent ~auth:(auth_of c.auth) chunks op
  end

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      Lwt.catch
        (fun () -> Lwt.map Result.ok (Client.run client op))
        (function Error e -> Lwt.return (Stdlib.Error e) | e -> Lwt.fail e)
  end
end

include (Make (R.Default_api) : S with type download := download and type retry := retry)
