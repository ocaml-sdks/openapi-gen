module R = Cloudflare_runtime

let ( let* ) = Lwt.bind

exception Error = R.Error

type retry = R.Retry.t = { max_retries : int; initial_delay : float; max_delay : float; retryable : int -> bool }

let default_retry = R.Retry.default
let no_retry = R.Retry.none

let with_timeout timeout p =
  Lwt.pick [ p; Lwt.map (fun () -> Stdlib.Error `Timeout) (Cloudflare_http.sleep (Float.max 0. timeout)) ]

(* Reporting to the log function (Cloudflare_runtime.Log). *)
let report log event = match log with Some f -> f (event ()) | None -> ()

let error_msg = function Failure m -> m | e -> Printexc.to_string e

let run_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ~log
    ?user_agent ~auth op =
  let* request = Lwt.wrap (fun () -> R.to_http ?base_url ?user_agent ~auth op) in
  let meth = request.meth and url = request.url in
  let rec loop attempt =
    report log (fun () -> R.Log.Request { meth; url; attempt });
    let started = Cloudflare_http.now () in
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Cloudflare_http.status; headers; body } -> (
        let now = Cloudflare_http.now () in
        report log (fun () -> R.Log.Response { meth; url; attempt; status; duration = now -. started });
        match R.Retry.decode ~retryable:retry.retryable ~now ~headers op ~status body with
        | `Ok v -> Lwt.return v
        | `Retry (e, hint) -> retry_or_fail attempt e hint
        | `Fail error ->
            report log (fun () -> R.Log.Failure { meth; url; attempt; error });
            Lwt.fail (Error error))
  and retry_or_fail attempt error retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        report log (fun () -> R.Log.Retry { meth; url; attempt; delay; error });
        on_retry ~attempt ~delay error;
        let* () = Cloudflare_http.sleep delay in
        loop (attempt + 1)
    | None ->
        report log (fun () -> R.Log.Failure { meth; url; attempt; error });
        Lwt.fail (Error error)
  in
  loop 1

let run ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
  run_with_log ?base_url ?timeout ?retry ?on_retry ~log:(R.Log.resolve log) ?user_agent ~auth op

let fold_pages_with_log ?base_url ?timeout ?retry ?on_retry ~log ?user_agent ~auth f acc op =
  let rec loop acc op =
    Lwt.bind (run_with_log ?base_url ?timeout ?retry ?on_retry ~log ?user_agent ~auth op) (fun page ->
        Lwt.bind (f acc page) (fun acc ->
            match R.next_page op page with Some op -> loop acc op | None -> Lwt.return acc))
  in
  loop acc op

let fold_pages ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth f acc op =
  fold_pages_with_log ?base_url ?timeout ?retry ?on_retry ~log:(R.Log.resolve log) ?user_agent ~auth f acc op

let all_with_log ?base_url ?timeout ?retry ?on_retry ~log ?user_agent ~auth op =
  Lwt.map
    (fun l -> List.concat (List.rev l))
    (fold_pages_with_log ?base_url ?timeout ?retry ?on_retry ~log ?user_agent ~auth
       (fun acc (p : _ R.page) -> Lwt.return (p.items :: acc))
       [] op)

let all ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
  all_with_log ?base_url ?timeout ?retry ?on_retry ~log:(R.Log.resolve log) ?user_agent ~auth op

(* Streaming *)

type download = { status : int; headers : (string * string) list; body : string Lwt_stream.t }

let transport_errors s =
  Lwt_stream.from (fun () ->
      Lwt.catch
        (fun () -> Lwt_stream.get s)
        (function
          | Lwt.Canceled -> Lwt.fail Lwt.Canceled
          | Error _ as e -> Lwt.fail e
          | e -> Lwt.fail (Error (R.Transport (error_msg e)))))

let read_all s = Lwt.map (String.concat "") (Lwt_stream.to_list s)

let read_all_timed ~timeout ~started chunks =
  let remaining = timeout -. (Cloudflare_http.now () -. started) in
  with_timeout remaining
    (Lwt.catch
       (fun () -> Lwt.map Result.ok (read_all chunks))
       (function
         | Lwt.Canceled -> Lwt.fail Lwt.Canceled
         | e -> Lwt.return (Stdlib.Error (`Transport (error_msg e)))))

let download_with_log ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ())
    ~log ?user_agent ~auth op =
  let* request = Lwt.wrap (fun () -> R.to_http ?base_url ?user_agent ~auth op) in
  let meth = request.meth and url = request.url in
  let rec loop attempt =
    report log (fun () -> R.Log.Request { meth; url; attempt });
    let started = Cloudflare_http.now () in
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send_stream request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Cloudflare_http.s_status; s_headers; chunks } when s_status >= 200 && s_status < 300 ->
        report log (fun () ->
            R.Log.Response { meth; url; attempt; status = s_status; duration = Cloudflare_http.now () -. started });
        Lwt.return { status = s_status; headers = s_headers; body = transport_errors chunks }
    | Ok { Cloudflare_http.s_status; s_headers; chunks } -> (
        let* body_res = read_all_timed ~timeout ~started chunks in
        match body_res with
        | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
        | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
        | Ok body ->
            let now = Cloudflare_http.now () in
            report log (fun () -> R.Log.Response { meth; url; attempt; status = s_status; duration = now -. started });
            let e = R.Retry.failure ~headers:s_headers ~status:s_status body in
            if retry.retryable s_status then retry_or_fail attempt e (R.Retry.retry_after ~now s_headers)
            else (
              report log (fun () -> R.Log.Failure { meth; url; attempt; error = e });
              Lwt.fail (Error e)))
  and retry_or_fail attempt error retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        report log (fun () -> R.Log.Retry { meth; url; attempt; delay; error });
        on_retry ~attempt ~delay error;
        let* () = Cloudflare_http.sleep delay in
        loop (attempt + 1)
    | None ->
        report log (fun () -> R.Log.Failure { meth; url; attempt; error });
        Lwt.fail (Error error)
  in
  loop 1

let download ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
  download_with_log ?base_url ?timeout ?retry ?on_retry ~log:(R.Log.resolve log) ?user_agent ~auth op

let with_content_type headers content_type =
  List.filter (fun (k, _) -> String.lowercase_ascii k <> "content-type") headers @ [ ("Content-Type", content_type) ]

let upload_with_log ?base_url ?(timeout = 60.) ?content_type ?length ~log ?user_agent ~auth chunks op =
  let* request =
    Lwt.wrap (fun () ->
        let content_type =
          match (content_type, (op : _ R.op).body) with
          | Some ct, _ -> ct
          | None, Some (R.Raw_body { content_type; _ }) -> content_type
          | None, _ -> "application/octet-stream"
        in
        let request = R.to_http ?base_url ?user_agent ~auth { (op : _ R.op) with body = None } in
        { request with headers = with_content_type request.headers content_type })
  in
  let meth = request.meth and url = request.url in
  report log (fun () -> R.Log.Request { meth; url; attempt = 1 });
  let started = Cloudflare_http.now () in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    Lwt.fail (Error error)
  in
  let* result =
    with_timeout timeout
      (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send_stream ~body:(length, chunks) request))
  in
  match result with
  | Stdlib.Error `Timeout -> fail (R.Retry.timed_out timeout)
  | Stdlib.Error (`Transport msg) -> fail (R.Transport msg)
  | Ok { Cloudflare_http.s_status; s_headers; chunks } -> (
      let* body_res = read_all_timed ~timeout ~started chunks in
      match body_res with
      | Stdlib.Error `Timeout -> fail (R.Retry.timed_out timeout)
      | Stdlib.Error (`Transport msg) -> fail (R.Transport msg)
      | Ok body -> (
          report log (fun () ->
              R.Log.Response { meth; url; attempt = 1; status = s_status; duration = Cloudflare_http.now () -. started });
          match R.of_http ~headers:s_headers op ~status:s_status body with
          | Ok v -> Lwt.return v
          | Stdlib.Error e -> fail e))

let upload ?base_url ?timeout ?content_type ?length ?log ?user_agent ~auth chunks op =
  upload_with_log ?base_url ?timeout ?content_type ?length ~log:(R.Log.resolve log) ?user_agent ~auth chunks op

module Client = struct
  type t = R.Config.t

  let make = R.Config.make
  let from_env = R.Config.from_env
  let of_config c = c
  let config c = c

  let run ?timeout ?retry ?on_retry (c : t) op =
    run_with_log ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let fold_pages ?timeout ?retry ?on_retry (c : t) f acc op =
    fold_pages_with_log ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ?user_agent:c.user_agent ~auth:c.auth f acc op

  let all ?timeout ?retry ?on_retry (c : t) op =
    all_with_log ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let download ?timeout ?retry ?on_retry (c : t) op =
    download_with_log ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ~log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let upload ?timeout ?content_type ?length (c : t) chunks op =
    upload_with_log ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout) ?content_type ?length
      ~log:c.log ?user_agent:c.user_agent ~auth:c.auth chunks op
end

(* For code written once for every runner. *)

module Io = struct
  type 'a t = 'a Lwt.t

  let return = Lwt.return
  let bind = Lwt.bind
  let map = Lwt.map
  let fail = Lwt.fail
  let catch = Lwt.catch
end

module Runner = struct
  module Io = Io

  type client = Client.t

  let run client op =
    Lwt.catch
      (fun () -> Lwt.map Result.ok (Client.run client op))
      (function Error e -> Lwt.return (Stdlib.Error e) | e -> Lwt.fail e)
end
