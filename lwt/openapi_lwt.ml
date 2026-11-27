module R = Cloudflare_runtime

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
