(* native_eio BASE_URL: the checks of check.ml, with Openapi_eio. *)
module R = Openapi_runtime

let hits_jsont = Jsont.Object.map Fun.id |> Jsont.Object.mem "hits" Jsont.int ~enc:Fun.id |> Jsont.Object.skip_unknown |> Jsont.Object.finish

(* A source giving [n] chunks of 1,000 bytes, one every [every] seconds. *)
module Slow_source = struct
  type t = { clock : float Eio.Time.clock_ty Eio.Resource.t; every : float; mutable left : int; mutable pending : int }

  let read_methods = []

  let single_read t buf =
    if t.pending = 0 then begin
      if t.left = 0 then raise End_of_file;
      Eio.Time.sleep t.clock t.every;
      t.left <- t.left - 1;
      t.pending <- 1000
    end;
    let k = min t.pending (Cstruct.length buf) in
    Cstruct.memset (Cstruct.sub buf 0 k) (Char.code 'u');
    t.pending <- t.pending - k;
    k
end

let slow_source =
  let ops = Eio.Flow.Pi.source (module Slow_source) in
  fun ~clock ~every ~n ->
    (Eio.Resource.T ({ Slow_source.clock; every; left = n; pending = 0 }, ops) :> Eio.Flow.source_ty Eio.Resource.t)

let () =
  Eio_main.run @@ fun env ->
  let client = Openapi_eio.make ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env) () in
  let base_url = Sys.argv.(1) in
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  let auth = R.Token "unused" in
  let now () = Eio.Time.now (Eio.Stdenv.clock env) in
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
    let outcome =
      try Printf.sprintf "ok, server saw %d request(s)" ((if via_client then Openapi_eio.Client.run ~on_retry (Openapi_eio.Client.from_env ~getenv:(getenv base_url) ?timeout ?retry ?user_agent client) op else Openapi_eio.run ~base_url ?timeout ?retry ~on_retry ?user_agent ~auth client op))
      with R.Error e -> Format.asprintf "error: %a" R.pp_error e
    in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome (now () -. t0);
    List.iter (fun r -> Printf.printf "    retry %s\n" r) (List.rev !retries)
  in
  case "503, 503, then 200" "/flaky";
  case "429 with Retry-After: 1" "/ratelimit";
  case "always 503 (2 retries)" "/always503";
  case "400 (not retried)" "/bad";
  case "slow (3s), timeout 1s, no retry" ~timeout:1. ~retry:Openapi_eio.no_retry "/slow";
  case "slow (3s), timeout 5s" ~timeout:5. "/slow";
  case "503, Retry-After as an HTTP date" "/retrydate";
  case "always 503, retrying only 429" ~retry:{ Openapi_eio.default_retry with retryable = ( = ) 429 } "/always503";
  case "User-Agent" ~user_agent:"robust-check/1" "/ua";
  case "Client.from_env, User-Agent" ~via_client:true ~user_agent:"robust-check/1" "/ua";
  case "closed port (transport error)" ~base_url:"http://127.0.0.1:1" ~retry:{ Openapi_eio.default_retry with initial_delay = 0.2 } "/x";
  (* Streamed bodies (as in check.ml). *)
  let clock = Eio.Stdenv.clock env in
  let scase name f =
    let t0 = now () in
    let outcome = try f () with R.Error e -> Format.asprintf "error: %a" R.pp_error e in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome (now () -. t0)
  in
  let raw path = R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:R.Text () in
  let read_all (d : Openapi_eio.download) =
    Printf.sprintf "ok, %d bytes" (String.length (Eio.Buf_read.(parse_exn take_all) d.body ~max_size:max_int))
  in
  scase "stalled 2xx body, timeout 1s" (fun () ->
      Openapi_eio.download ~base_url ~timeout:1. ~auth client (raw "/stall") read_all);
  scase "stalled error body, timeout 1s" (fun () ->
      Openapi_eio.download ~base_url ~timeout:1. ~retry:Openapi_eio.no_retry ~auth client (raw "/stallerr") read_all);
  scase "download unread past its timeout" (fun () ->
      Openapi_eio.download ~base_url ~timeout:1. ~auth client (raw "/big") (fun d ->
          Eio.Time.sleep clock 2.5;
          read_all d));
  let upload_op = R.make ~meth:`PUT ~path:("/upload/" ^ id) ~response:(R.Json hits_jsont) () in
  scase "upload of 2.5s, progressing, timeout 1s" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload ~base_url ~timeout:1. ~auth client (slow_source ~clock ~every:0.5 ~n:5) upload_op));
  scase "upload stalling, timeout 1s" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload ~base_url ~timeout:1. ~auth client (slow_source ~clock ~every:3. ~n:2) upload_op));
  scase "upload answered early (401)" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload ~base_url ~timeout:5. ~auth client
           (Eio.Flow.string_source (String.make (320 * 65536) 'u'))
           (R.make ~meth:`PUT ~path:("/early/" ^ id) ~response:(R.Json hits_jsont) ())));
  scase "request body, accepted" (fun () ->
      Printf.sprintf "ok, server saw %d bytes" (Openapi_eio.run ~base_url ~timeout:5. ~auth client (R.make ~meth:`PUT ~path:("/upload/" ^ id) ~body:(R.Raw_body { content_type = "application/octet-stream"; data = String.make 1234 'b' }) ~response:(R.Json hits_jsont) ())));
  scase "request body answered early (401)" (fun () ->
      Printf.sprintf "ok, server saw %d bytes" (Openapi_eio.run ~base_url ~timeout:5. ~auth client (R.make ~meth:`PUT ~path:("/early/" ^ id) ~body:(R.Raw_body { content_type = "application/octet-stream"; data = String.make (320 * 65536) 'u' }) ~response:(R.Json hits_jsont) ())));
  scase "6 unread downloads, then a request" (fun () ->
      Eio.Switch.run @@ fun sw ->
      for _ = 1 to 6 do
        Eio.Fiber.fork ~sw (fun () ->
            try Openapi_eio.download ~base_url ~timeout:5. ~auth client (raw "/big") (fun _ -> Eio.Time.sleep clock 1.5)
            with R.Error _ -> ())
      done;
      Eio.Time.sleep clock 0.5;
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run ~base_url ~timeout:5. ~retry:Openapi_eio.no_retry ~auth client
           (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont) ())))
