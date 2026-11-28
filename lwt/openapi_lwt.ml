module R = Cloudflare_runtime

let ( let* ) = Lwt.bind

exception Error = R.Error

type retry = R.Retry.t = { max_retries : int; initial_delay : float; max_delay : float }

let default_retry = R.Retry.default
let no_retry = R.Retry.none

let with_timeout timeout p =
  Lwt.pick [ p; Lwt.map (fun () -> Stdlib.Error `Timeout) (Cloudflare_http.sleep timeout) ]

let run ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ~auth op =
  let request = R.to_http ?base_url ~auth op in
  let rec loop attempt =
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Cloudflare_http.status; headers; body } -> (
        match R.Retry.decode ~headers op ~status body with
        | `Ok v -> Lwt.return v
        | `Retry (e, hint) -> retry_or_fail attempt e hint
        | `Fail e -> Lwt.fail (Error e))
  and retry_or_fail attempt e retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        on_retry ~attempt ~delay e;
        let* () = Cloudflare_http.sleep delay in
        loop (attempt + 1)
    | None -> Lwt.fail (Error e)
  in
  loop 1

let fold_pages ?base_url ?timeout ?retry ?on_retry ~auth f acc op =
  let rec loop acc op =
    Lwt.bind (run ?base_url ?timeout ?retry ?on_retry ~auth op) (fun page ->
        Lwt.bind (f acc page) (fun acc ->
            match R.next_page op page with Some op -> loop acc op | None -> Lwt.return acc))
  in
  loop acc op

let all ?base_url ?timeout ?retry ?on_retry ~auth op =
  Lwt.map
    (fun l -> List.concat (List.rev l))
    (fold_pages ?base_url ?timeout ?retry ?on_retry ~auth (fun acc (p : _ R.page) -> Lwt.return (p.items :: acc)) [] op)

(* Streaming *)

type download = { status : int; headers : (string * string) list; body : string Lwt_stream.t }

let transport_errors s =
  Lwt_stream.from (fun () ->
      Lwt.catch
        (fun () -> Lwt_stream.get s)
        (function Error _ as e -> Lwt.fail e | e -> Lwt.fail (Error (R.Transport (Printexc.to_string e)))))

let read_all s = Lwt.map (String.concat "") (Lwt_stream.to_list s)

let download ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ~auth op =
  let request = R.to_http ?base_url ~auth op in
  let rec loop attempt =
    let* result =
      with_timeout timeout
        (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send_stream request))
    in
    match result with
    | Stdlib.Error `Timeout -> retry_or_fail attempt (R.Retry.timed_out timeout) None
    | Stdlib.Error (`Transport msg) -> retry_or_fail attempt (R.Transport msg) None
    | Ok { Cloudflare_http.s_status; s_headers; chunks } when s_status >= 200 && s_status < 300 ->
        Lwt.return { status = s_status; headers = s_headers; body = transport_errors chunks }
    | Ok { Cloudflare_http.s_status; s_headers; chunks } ->
        let* body = read_all chunks in
        let e = R.Retry.failure ~headers:s_headers ~status:s_status body in
        if R.Retry.retryable_status s_status then retry_or_fail attempt e (R.Retry.retry_after s_headers)
        else Lwt.fail (Error e)
  and retry_or_fail attempt e retry_after =
    match R.Retry.delay retry ~attempt ~retry_after with
    | Some delay ->
        on_retry ~attempt ~delay e;
        let* () = Cloudflare_http.sleep delay in
        loop (attempt + 1)
    | None -> Lwt.fail (Error e)
  in
  loop 1

let upload ?base_url ?(timeout = 60.) ?content_type ?length ~auth chunks op =
  let content_type =
    match (content_type, (op : _ R.op).body) with
    | Some ct, _ -> ct
    | None, Some (R.Raw_body { content_type; _ }) -> content_type
    | None, _ -> "application/octet-stream"
  in
  let request = R.to_http ?base_url ~auth { (op : _ R.op) with body = None } in
  let request = { request with headers = request.headers @ [ ("Content-Type", content_type) ] } in
  let* result =
    with_timeout timeout
      (Lwt.map (Result.map_error (fun m -> `Transport m)) (Cloudflare_http.send_stream ~body:(length, chunks) request))
  in
  match result with
  | Stdlib.Error `Timeout -> Lwt.fail (Error (R.Retry.timed_out timeout))
  | Stdlib.Error (`Transport msg) -> Lwt.fail (Error (R.Transport msg))
  | Ok { Cloudflare_http.s_status; s_headers; chunks } -> (
      let* body = Lwt.catch (fun () -> read_all chunks) (fun e -> Lwt.fail (Error (R.Transport (Printexc.to_string e)))) in
      match R.of_http ~headers:s_headers op ~status:s_status body with
      | Ok v -> Lwt.return v
      | Stdlib.Error e -> Lwt.fail (Error e))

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

  type client = unit

  let run ?base_url ~auth () op =
    Lwt.catch
      (fun () -> Lwt.map Result.ok (run ?base_url ~auth op))
      (function Error e -> Lwt.return (Stdlib.Error e) | e -> Lwt.fail e)
end
