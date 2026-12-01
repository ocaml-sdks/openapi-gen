(* Retries, Retry-After, timeouts and streamed bodies with Openapi_lwt,
   against a local fault-injection server (base_url): natively (curl,
   cohttp) and with fetch (node). [now] gives the time in seconds. *)

let ( let* ) = Lwt.bind
module R = Openapi_runtime

let hits_jsont = Jsont.Object.map Fun.id |> Jsont.Object.mem "hits" Jsont.int ~enc:Fun.id |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let run ~now ~sleep ~base_url =
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  let buf = Buffer.create 512 in
  let line fmt = Printf.ksprintf (fun s -> Buffer.add_string buf (s ^ "\n")) fmt in
  let auth = R.Token "unused" in
  (* With [~via_client:true], through a client made by [Client.from_env]. *)
  let getenv base_url = function
    | "OPENAPI_TOKEN" -> Some "unused"
    | "OPENAPI_BASE_URL" -> Some base_url
    | _ -> None
  in
  let case ?timeout ?retry ?user_agent ?(via_client = false) ?(base_url = base_url) name path =
    let op = R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:(R.Json hits_jsont) () in
    let retries = ref [] in
    let on_retry ~attempt ~delay e = retries := Printf.sprintf "#%d after %.2fs (%s)" attempt delay (Format.asprintf "%a" R.pp_error e) :: !retries in
    let t0 = now () in
    let* outcome =
      Lwt.catch
        (fun () -> Lwt.map (fun h -> Printf.sprintf "ok, server saw %d request(s)" h) ((if via_client then Openapi_lwt.Client.run ~on_retry (Openapi_lwt.Client.from_env ~getenv:(getenv base_url) ?timeout ?retry ?user_agent ()) op else Openapi_lwt.run ~base_url ?timeout ?retry ~on_retry ?user_agent ~auth op)))
        (function Openapi_lwt.Error e -> Lwt.return (Format.asprintf "error: %a" R.pp_error e) | e -> Lwt.fail e)
    in
    line "%-34s %-45s %.1fs" name outcome (now () -. t0);
    List.iter (fun r -> line "    retry %s" r) (List.rev !retries);
    Lwt.return ()
  in
  let* () = case "503, 503, then 200" "/flaky" in
  let* () = case "429 with Retry-After: 1" "/ratelimit" in
  let* () = case "always 503 (2 retries)" "/always503" in
  let* () = case "400 (not retried)" "/bad" in
  let* () = case "slow (3s), timeout 1s, no retry" ~timeout:1. ~retry:Openapi_lwt.no_retry "/slow" in
  let* () = case "slow (3s), timeout 5s" ~timeout:5. "/slow" in
  let* () = case "503, Retry-After as an HTTP date" "/retrydate" in
  let* () = case "always 503, retrying only 429" ~retry:{ Openapi_lwt.default_retry with retryable = ( = ) 429 } "/always503" in
  let* () = case "User-Agent" ~user_agent:"robust-check/1" "/ua" in
  let* () = case "Client.from_env, User-Agent" ~via_client:true ~user_agent:"robust-check/1" "/ua" in
  let* () = case "closed port (transport error)" ~base_url:"http://127.0.0.1:1" ~retry:{ Openapi_lwt.default_retry with initial_delay = 0.2 } "/x" in
  (* Streamed bodies: abandoned, stalled or slow transfers must neither hang
     nor starve later requests. *)
  let scase name f =
    let t0 = now () in
    let* outcome =
      Lwt.catch f (function Openapi_lwt.Error e -> Lwt.return (Format.asprintf "error: %a" R.pp_error e) | e -> Lwt.fail e)
    in
    line "%-34s %-45s %.1fs" name outcome (now () -. t0);
    Lwt.return ()
  in
  let raw path = R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:R.Text () in
  let read_all (d : Openapi_lwt.download) = Lwt.map (fun l -> String.length (String.concat "" l)) (Lwt_stream.to_list d.body) in
  let* () =
    scase "stalled 2xx body, timeout 1s" (fun () ->
        let* d = Openapi_lwt.download ~base_url ~timeout:1. ~auth (raw "/stall") in
        Lwt.map (Printf.sprintf "ok, %d bytes") (read_all d))
  in
  let* () =
    scase "stalled error body, timeout 1s" (fun () ->
        let* d = Openapi_lwt.download ~base_url ~timeout:1. ~retry:Openapi_lwt.no_retry ~auth (raw "/stallerr") in
        Lwt.map (Printf.sprintf "ok, %d bytes") (read_all d))
  in
  let* () =
    scase "download unread past its timeout" (fun () ->
        let* d = Openapi_lwt.download ~base_url ~timeout:1. ~auth (raw "/big") in
        let* () = sleep 2.5 in
        Lwt.map (Printf.sprintf "ok, %d bytes") (read_all d))
  in
  let upload_op = R.make ~meth:`PUT ~path:("/upload/" ^ id) ~response:(R.Json hits_jsont) () in
  let chunks ~every ~n =
    let i = ref 0 in
    Lwt_stream.from (fun () ->
        incr i;
        if !i > n then Lwt.return None else Lwt.map (fun () -> Some (String.make 1000 'u')) (sleep every))
  in
  let* () =
    scase "upload of 2.5s, progressing, timeout 1s" (fun () ->
        Lwt.map (Printf.sprintf "ok, server saw %d bytes")
          (Openapi_lwt.upload ~base_url ~timeout:1. ~auth (chunks ~every:0.5 ~n:5) upload_op))
  in
  let* () =
    scase "upload stalling, timeout 1s" (fun () ->
        Lwt.map (Printf.sprintf "ok, server saw %d bytes")
          (Openapi_lwt.upload ~base_url ~timeout:1. ~auth (chunks ~every:3. ~n:2) upload_op))
  in
  let* () =
    scase "upload answered early (401)" (fun () ->
        let big = Lwt_stream.of_list (List.init 320 (fun _ -> String.make 65536 'u')) in
        Lwt.map (Printf.sprintf "ok, server saw %d bytes")
          (Openapi_lwt.upload ~base_url ~timeout:5. ~auth big
             (R.make ~meth:`PUT ~path:("/early/" ^ id) ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "request body, accepted" (fun () ->
        Lwt.map (Printf.sprintf "ok, server saw %d bytes") (Openapi_lwt.run ~base_url ~timeout:5. ~auth (R.make ~meth:`PUT ~path:("/upload/" ^ id) ~body:(R.Raw_body { content_type = "application/octet-stream"; data = String.make 1234 'b' }) ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "request body answered early (401)" (fun () ->
        Lwt.map (Printf.sprintf "ok, server saw %d bytes") (Openapi_lwt.run ~base_url ~timeout:5. ~auth (R.make ~meth:`PUT ~path:("/early/" ^ id) ~body:(R.Raw_body { content_type = "application/octet-stream"; data = String.make (320 * 65536) 'u' }) ~response:(R.Json hits_jsont) ())))
  in
  (* Downloads left unread (more than any thread pool), then a request. *)
  let* () =
    scase "6 unread downloads, then a request" (fun () ->
        let* _ds = Lwt_list.map_p (fun _ -> Openapi_lwt.download ~base_url ~timeout:5. ~auth (raw "/big")) [ 1; 2; 3; 4; 5; 6 ] in
        let* () = sleep 0.5 in
        Lwt.map (Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_lwt.run ~base_url ~timeout:5. ~retry:Openapi_lwt.no_retry ~auth
             (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont) ())))
  in
  Lwt.return (Buffer.contents buf)
