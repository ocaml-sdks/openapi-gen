module R = Cloudflare_runtime

let ( let* ) = Lwt.bind

exception Error of R.error

let () =
  Printexc.register_printer (function
    | Error e -> Some (Format.asprintf "Cloudflare error: %a" R.pp_error e)
    | _ -> None)

type retry = { max_retries : int; initial_delay : float; max_delay : float }

let default_retry = { max_retries = 2; initial_delay = 0.5; max_delay = 8. }
let no_retry = { default_retry with max_retries = 0 }

let retryable_status s = s = 408 || s = 409 || s = 429 || s >= 500

(* Retry-After: delay in seconds (HTTP dates are not handled: back off). *)
let retry_after headers =
  match List.find_opt (fun (k, _) -> String.lowercase_ascii k = "retry-after") headers with
  | Some (_, v) -> Option.bind (float_of_string_opt (String.trim v)) (fun d -> if d >= 0. then Some d else None)
  | None -> None

(* Exponential backoff with jitter (between 75% and 100% of the delay). *)
(* Seeded lazily: Workers forbid generating random values at global scope
   (module initialisation); the first retry happens inside a handler. *)
let rng = lazy (Random.State.make_self_init ())

let backoff retry attempt =
  let d = Float.min retry.max_delay (retry.initial_delay *. (2. ** float (attempt - 1))) in
  d *. (1. -. Random.State.float (Lazy.force rng) 0.25)

let run ?base_url ?(timeout = 60.) ?(retry = default_retry) ?(on_retry = fun ~attempt:_ ~delay:_ _ -> ()) ~auth op =
  let request = R.to_http ?base_url ~auth op in
  let attempt_once () =
    Lwt.pick
      [ Cloudflare_http.send request;
        Lwt.map (fun () -> Stdlib.Error (Printf.sprintf "timed out after %gs" timeout)) (Cloudflare_http.sleep timeout) ]
  in
  let rec loop attempt =
    Lwt.bind (attempt_once ()) (fun result ->
        let failure, delay_hint =
          match result with
          | Stdlib.Error msg -> (Some (R.Transport msg), None)
          | Ok { Cloudflare_http.status; headers; body } when retryable_status status -> (
              match R.of_http ~headers op ~status body with
              | Stdlib.Error e -> (Some e, retry_after headers)
              | Ok _ -> (None, None))
          | Ok _ -> (None, None)
        in
        match (failure, result) with
        | Some e, _ when attempt <= retry.max_retries ->
            let delay =
              match delay_hint with Some d -> Float.min d retry.max_delay | None -> backoff retry attempt
            in
            on_retry ~attempt ~delay e;
            Lwt.bind (Cloudflare_http.sleep delay) (fun () -> loop (attempt + 1))
        | Some e, _ -> Lwt.fail (Error e)
        | None, Ok { Cloudflare_http.status; headers; body } -> (
            match R.of_http ~headers op ~status body with Ok v -> Lwt.return v | Stdlib.Error e -> Lwt.fail (Error e))
        | None, Stdlib.Error _ -> assert false)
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
  let raw_op = { op with R.response = R.Raw } in
  let rec loop attempt =
    let* result =
      Lwt.pick
        [ Cloudflare_http.send_stream request;
          Lwt.map (fun () -> Stdlib.Error (Printf.sprintf "timed out after %gs" timeout)) (Cloudflare_http.sleep timeout) ]
    in
    let failure =
      match result with
      | Stdlib.Error msg -> Lwt.return (Some (R.Transport msg, None))
      | Ok { Cloudflare_http.s_status; s_headers; chunks } when s_status >= 200 && s_status < 300 -> ignore (s_headers, chunks); Lwt.return None
      | Ok { Cloudflare_http.s_status; s_headers; chunks } ->
          let* body = read_all chunks in
          let e =
            match R.of_http ~headers:s_headers raw_op ~status:s_status body with
            | Stdlib.Error e -> e
            | Ok _ -> R.Unexpected { status = s_status; reason = "unexpected status"; body }
          in
          (* None: not retryable; Some d: retryable, with Retry-After d. *)
          Lwt.return (Some (e, if retryable_status s_status then Some (retry_after s_headers) else None))
    in
    let* failure = failure in
    match (failure, result) with
    | None, Ok { Cloudflare_http.s_status; s_headers; chunks } ->
        Lwt.return { status = s_status; headers = s_headers; body = transport_errors chunks }
    | Some (e, hint), _ when attempt <= retry.max_retries && (match e with R.Transport _ -> true | _ -> hint <> None) ->
        let delay =
          match hint with Some (Some d) -> Float.min d retry.max_delay | _ -> backoff retry attempt
        in
        on_retry ~attempt ~delay e;
        let* () = Cloudflare_http.sleep delay in
        loop (attempt + 1)
    | Some (e, _), _ -> Lwt.fail (Error e)
    | None, Stdlib.Error _ -> assert false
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
    Lwt.pick
      [ Cloudflare_http.send_stream ~body:(length, chunks) request;
        Lwt.map (fun () -> Stdlib.Error (Printf.sprintf "timed out after %gs" timeout)) (Cloudflare_http.sleep timeout) ]
  in
  match result with
  | Stdlib.Error msg -> Lwt.fail (Error (R.Transport msg))
  | Ok { Cloudflare_http.s_status; s_headers; chunks } -> (
      let* body = Lwt.catch (fun () -> read_all chunks) (fun e -> Lwt.fail (Error (R.Transport (Printexc.to_string e)))) in
      match R.of_http ~headers:s_headers op ~status:s_status body with
      | Ok v -> Lwt.return v
      | Stdlib.Error e -> Lwt.fail (Error e))
