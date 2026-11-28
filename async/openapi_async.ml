module R = Cloudflare_runtime
open Async_kernel

let ( let* ) d f = Deferred.bind d ~f
let return = Deferred.return

type retry = R.Retry.t = { max_retries : int; initial_delay : float; max_delay : float; retryable : int -> bool }

let default_retry = R.Retry.default
let no_retry = R.Retry.none
let sleep s = Clock_ns.after (Core.Time_ns.Span.of_sec s)

(* The curl side: runs in a helper thread, which does not hold the Async
   lock, and reaches Async with [in_async]. *)

let in_async f = Async_unix.Thread_safe.run_in_async_wait_exn f

let parse_header line =
  match String.index_opt line ':' with
  | Some i -> Some (String.trim (String.sub line 0 i), String.trim (String.sub line (i + 1) (String.length line - i - 1)))
  | None -> None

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
      (match r.meth with "GET" -> () | m -> Curl.set_customrequest c m);
      let headers = List.map (fun (k, v) -> k ^ ": " ^ v) r.headers in
      (match (upload, r.body) with
      | Some (length, next), _ ->
          Curl.set_upload c true;
          Option.iter (Curl.set_infilesize c) length;
          let pending = ref "" in
          Curl.set_readfunction c (fun n ->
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
      | None, None -> Curl.set_httpheader c headers);
      (* A status line starts a new response (100 Continue, redirects); the
         blank line ends it. *)
      let status = ref 0 and hs = ref [] in
      Curl.set_headerfunction c (fun line ->
          let l = String.trim line in
          if String.length l >= 5 && String.sub l 0 5 = "HTTP/" then begin
            hs := [];
            status := match String.split_on_char ' ' l with _ :: code :: _ -> int_of_string code | _ -> 0
          end
          else if l = "" then (if !status >= 200 then on_head (!status, List.rev !hs))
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
}

let start ?upload (r : R.http_request) =
  let head = Ivar.create () in
  let chunks, writer = Pipe.create () in
  Pipe.set_size_budget writer 16;
  let abort = Atomic.make false in
  let on_head h = in_async (fun () -> return (Ivar.fill_if_empty head (Ok h))) in
  let on_data d =
    (not (Atomic.get abort))
    && in_async (fun () ->
           if Pipe.is_closed writer then return false else Deferred.map (Pipe.write writer d) ~f:(fun () -> true))
  in
  let upload =
    Option.map
      (fun (length, body) ->
        ( length,
          fun () ->
            (* [""] ends the body for curl: skip empty chunks. *)
            let rec next () =
              Deferred.bind (Pipe.read body) ~f:(function `Eof -> return "" | `Ok "" -> next () | `Ok s -> return s)
            in
            in_async next ))
      upload
  in
  let finished =
    Async_unix.In_thread.run (fun () ->
        match perform ?upload ~abort ~on_head ~on_data r with
        | () -> Ok ()
        | exception Curl.CurlException (code, _, _) -> Error (Curl.strerror code)
        | exception e -> Error (Printexc.to_string e))
  in
  let finished =
    Deferred.map finished ~f:(fun res ->
        (match res with Error m -> Ivar.fill_if_empty head (Error m) | Ok () -> ());
        Pipe.close writer;
        res)
  in
  { head; chunks; finished; abort }

let cancel t =
  Atomic.set t.abort true;
  Pipe.close_read t.chunks

(* [d] within [timeout] seconds, else abort [t]. *)
let with_timeout t timeout d =
  Deferred.map (Clock_ns.with_timeout (Core.Time_ns.Span.of_sec timeout) d) ~f:(function
    | `Result r -> r
    | `Timeout ->
        cancel t;
        Error (R.Retry.timed_out timeout))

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

let now = Unix.gettimeofday
let report log event = match log with Some f -> f (event ()) | None -> ()

let with_retries ?log ~meth ~url ~retry ~on_retry once =
  let rec loop attempt =
    report log (fun () -> R.Log.Request { meth; url; attempt });
    let started = now () in
    (* [response status] reports a response to this attempt *)
    let response status =
      report log (fun () -> R.Log.Response { meth; url; attempt; status; duration = now () -. started })
    in
    let* r = once ~response () in
    match r with
    | `Done v -> return v
    | `Fail error ->
        report log (fun () -> R.Log.Failure { meth; url; attempt; error });
        raise (R.Error error)
    | `Retry (error, retry_after) -> (
        match R.Retry.delay retry ~attempt ~retry_after with
        | Some delay ->
            report log (fun () -> R.Log.Retry { meth; url; attempt; delay; error });
            on_retry ~attempt ~delay error;
            let* () = sleep delay in
            loop (attempt + 1)
        | None ->
            report log (fun () -> R.Log.Failure { meth; url; attempt; error });
            raise (R.Error error))
  in
  loop 1

let run ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ?log ?user_agent
    ~auth op =
  let log = R.Log.resolve log in
  let request = R.to_http ?base_url ?user_agent ~auth op in
  with_retries ?log ~meth:request.meth ~url:request.url ~retry ~on_retry (fun ~response () ->
      Deferred.map (send ~timeout request) ~f:(function
        | Error e -> `Retry (e, None)
        | Ok (status, headers, body) -> (
            response status;
            match R.Retry.decode ~retryable:retry.retryable ~now:(now ()) ~headers op ~status body with
            | `Ok v -> `Done v
            | (`Retry _ | `Fail _) as r -> r)))

let fold_pages ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth f acc op =
  let rec loop acc op =
    let* page = run ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op in
    let* acc = f acc page in
    match R.next_page op page with Some op -> loop acc op | None -> return acc
  in
  loop acc op

let all ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth op =
  Deferred.map
    (fold_pages ?base_url ?timeout ?retry ?on_retry ?log ?user_agent ~auth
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

let download ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ?log
    ?user_agent ~auth op =
  let log = R.Log.resolve log in
  let request = R.to_http ?base_url ?user_agent ~auth op in
  with_retries ?log ~meth:request.meth ~url:request.url ~retry ~on_retry (fun ~response () ->
      let t = start request in
      let* h = with_timeout t timeout (Deferred.map (Ivar.read t.head) ~f:(Result.map_error (fun m -> R.Transport m))) in
      match h with
      | Error e -> return (`Retry (e, None))
      | Ok (status, headers) when status >= 200 && status < 300 ->
          response status;
          let transfer = Deferred.map t.finished ~f:(Result.map_error (fun m -> R.Transport m)) in
          return (`Done { status; headers; body = t.chunks; transfer })
      | Ok (status, headers) ->
          let* body = Pipe.to_list t.chunks in
          response status;
          let e = R.Retry.failure ~headers ~status (String.concat "" body) in
          return (if retry.retryable status then `Retry (e, R.Retry.retry_after ~now:(now ()) headers) else `Fail e))

let upload ?base_url ?(timeout = 60.) ?content_type ?length ?log ?user_agent ~auth chunks op =
  let log = R.Log.resolve log in
  let content_type =
    match (content_type, (op : _ R.op).body) with
    | Some ct, _ -> ct
    | None, Some (R.Raw_body { content_type; _ }) -> content_type
    | None, _ -> "application/octet-stream"
  in
  let request = R.to_http ?base_url ?user_agent ~auth { (op : _ R.op) with body = None } in
  let request = { request with headers = request.headers @ [ ("Content-Type", content_type) ] } in
  let meth = request.meth and url = request.url in
  report log (fun () -> R.Log.Request { meth; url; attempt = 1 });
  let started = now () in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    raise (R.Error error)
  in
  let* r = send ~upload:(length, chunks) ~timeout request in
  match r with
  | Error e -> fail e
  | Ok (status, headers, body) -> (
      report log (fun () -> R.Log.Response { meth; url; attempt = 1; status; duration = now () -. started });
      match R.of_http ~headers op ~status body with Ok v -> return v | Error e -> fail e)

module Client = struct
  type t = R.Config.t

  let make = R.Config.make
  let from_env = R.Config.from_env
  let of_config c = c
  let config c = c

  let run ?timeout ?retry ?on_retry (c : t) op =
    run ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ?log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let fold_pages ?timeout ?retry ?on_retry (c : t) f acc op =
    fold_pages ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ?log:c.log ?user_agent:c.user_agent ~auth:c.auth f acc op

  let all ?timeout ?retry ?on_retry (c : t) op =
    all ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ?log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let download ?timeout ?retry ?on_retry (c : t) op =
    download ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout)
      ~retry:(Option.value retry ~default:c.retry) ?on_retry ?log:c.log ?user_agent:c.user_agent ~auth:c.auth op

  let upload ?timeout ?content_type ?length (c : t) chunks op =
    upload ?base_url:c.base_url ~timeout:(Option.value timeout ~default:c.timeout) ?content_type ?length ?log:c.log
      ?user_agent:c.user_agent ~auth:c.auth chunks op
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

  type client = unit

  let run ?base_url ~auth () op =
    Deferred.map (Monitor.try_with ~extract_exn:true (fun () -> run ?base_url ~auth op)) ~f:(function
      | Ok v -> Ok v
      | Error (R.Error e) -> Error e
      | Error e -> raise e)
end
