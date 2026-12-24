(* native_eio BASE_URL: the checks of check.ml, with Openapi_eio. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let hits_jsont =
  Jsont.Object.map Fun.id
  |> Jsont.Object.mem "hits" Jsont.int ~enc:Fun.id
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

(* APIs with other retry rules (as in check.ml). *)
module Api (Rules : sig
  val rules : R.Retry.rules
end) =
struct
  include R.Default_api

  let retry_rules = Rules.rules
end

module Github = Openapi_eio.Make (Api (struct
  let rules = R.Retry.github_rules
end))

module Stripe = Openapi_eio.Make (Api (struct
  let rules =
    { R.Retry.default_rules with idempotency_key = Some "Idempotency-Key" }
end))

(* APIs with pacing (as in check.ml). *)
module Paced_api (P : sig
  val pacing : R.Pacing.t
end) =
struct
  include R.Default_api

  let pacing = P.pacing
end

module Paced = Openapi_eio.Make (Paced_api (struct
  let pacing =
    R.Pacing.make ~max_concurrent:2 ~max_concurrent_mutations:1
      ~mutation_interval:0.5 ()
end))

module Serial = Openapi_eio.Make (Paced_api (struct
  let pacing = R.Pacing.make ~max_concurrent:1 ()
end))

module Cloudflare = Openapi_eio.Make (Api (struct
  let rules =
    {
      R.Retry.default_rules with
      classify = R.Retry.classify ~conflict:true;
      retry_all_methods = true;
    }
end))

(* A source giving [n] chunks of 1,000 bytes, one every [every] seconds. *)
module Slow_source = struct
  type t = {
    clock : float Eio.Time.clock_ty Eio.Resource.t;
    every : float;
    mutable left : int;
    mutable pending : int;
  }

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

(* A source giving 1000 bytes, then failing. *)
module Failing_source = struct
  type t = { mutable sent : bool }

  let read_methods = []

  let single_read t buf =
    if t.sent then failwith "source broken"
    else begin
      t.sent <- true;
      Cstruct.memset (Cstruct.sub buf 0 1000) (Char.code 'u');
      1000
    end
end

let failing_source =
  let ops = Eio.Flow.Pi.source (module Failing_source) in
  fun () ->
    (Eio.Resource.T ({ Failing_source.sent = false }, ops)
      :> Eio.Flow.source_ty Eio.Resource.t)

let slow_source =
  let ops = Eio.Flow.Pi.source (module Slow_source) in
  fun ~clock ~every ~n ->
    (Eio.Resource.T ({ Slow_source.clock; every; left = n; pending = 0 }, ops)
      :> Eio.Flow.source_ty Eio.Resource.t)

(* Every message logged at any level, to check that none carries the
   token or a response body (cohttp-eio's IO logged both at debug level). *)
let logged = ref []

let () =
  Logs.set_level (Some Logs.Debug);
  Logs.set_reporter
    {
      Logs.report =
        (fun _src _level ~over k msgf ->
          msgf (fun ?header:_ ?tags:_ fmt ->
              Format.kasprintf
                (fun m ->
                  logged := m :: !logged;
                  over ();
                  k ())
                fmt));
    }

let contains s sub =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
  in
  go 0

let () =
  at_exit (fun () ->
      match
        List.filter
          (fun m -> contains m "Bearer unused" || contains m {|"hits"|})
          !logged
      with
      | [] -> ()
      | m :: _ ->
          Printf.eprintf
            "a log message carries the token or a response body: %s\n%!" m;
          exit 1);
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let client =
    Openapi_eio.make ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.clock env)
      ()
  in
  let base_url = Sys.argv.(1) in
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  let auth = R.Token "unused" in
  (* The paced APIs' clients, each of which paces its own requests, for
     cases that follow one another. *)
  let paced_client = Paced.Client.make ~base_url auth client in
  let serial_client = Serial.Client.make ~base_url auth client in
  let now () = Eio.Time.now (Eio.Stdenv.clock env) in
  (* With [~via_client:true], through a client made by [Client.from_env]. *)
  let getenv base_url = function
    | "OPENAPI_TOKEN" -> Some "unused"
    | "OPENAPI_BASE_URL" -> Some base_url
    | _ -> None
  in
  let case ?timeout ?retry ?user_agent ?(via_client = false)
      ?(base_url = base_url) ?(meth = `GET) ?(headers = []) ?idempotent
      ?(api : [ `Default | `Github | `Stripe | `Cloudflare ] = `Default) name
      path =
    let op =
      R.make ~meth
        ~path:(path ^ "/" ^ id)
        ~headers ?idempotent ~response:(R.Json hits_jsont) ()
    in
    let retries = ref [] in
    let on_retry ~attempt ~delay e =
      retries :=
        Printf.sprintf "#%d after %.2fs (%s)" attempt delay
          (Format.asprintf "%a" R.pp_error e)
        :: !retries
    in
    let t0 = now () in
    let outcome =
      try
        Printf.sprintf "ok, server saw %d request(s)"
          (match api with
          | _ when via_client ->
              Openapi_eio.run
                (Openapi_eio.Client.with_ ~on_retry
                   (Openapi_eio.Client.from_env ~getenv:(getenv base_url)
                      ?timeout ?retry ?user_agent client))
                op
          | `Default ->
              Openapi_eio.run
                (Openapi_eio.Client.with_ ?timeout ?retry ~on_retry
                   (Openapi_eio.Client.make ~base_url ?user_agent auth client))
                op
          | `Github ->
              Github.run
                (Github.Client.with_ ?timeout ?retry ~on_retry
                   (Github.Client.make ~base_url ?user_agent auth client))
                op
          | `Stripe ->
              Stripe.run
                (Stripe.Client.with_ ?timeout ?retry ~on_retry
                   (Stripe.Client.make ~base_url ?user_agent auth client))
                op
          | `Cloudflare ->
              Cloudflare.run
                (Cloudflare.Client.with_ ?timeout ?retry ~on_retry
                   (Cloudflare.Client.make ~base_url ?user_agent auth client))
                op)
      with R.Error e -> Format.asprintf "error: %a" R.pp_error e
    in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome (now () -. t0);
    List.iter (fun r -> Printf.printf "    retry %s\n" r) (List.rev !retries)
  in
  case "503, 503, then 200" "/flaky";
  case "429 with Retry-After: 1" "/ratelimit";
  case "always 503 (2 retries)" "/always503";
  case "400 (not retried)" "/bad";
  case "slow (3s), timeout 1s, no retry" ~timeout:1. ~retry:R.Retry.none "/slow";
  case "slow (3s), timeout 5s" ~timeout:5. "/slow";
  case "503, Retry-After as an HTTP date" "/retrydate";
  case "always 503, no retry" ~retry:R.Retry.none "/always503";
  case "User-Agent" ~user_agent:"robust-check/1" "/ua";
  case "Client.from_env, User-Agent" ~via_client:true
    ~user_agent:"robust-check/1" "/ua";
  case "closed port (transport error)" ~base_url:"http://127.0.0.1:1"
    ~retry:{ Openapi_eio.default_retry with initial_delay = 0.2 }
    "/x";
  (* Rate limits, idempotency, 409. *)
  case "primary limit, reset in 2s" ~api:`Github "/primary";
  case "primary limit, reset in an hour" ~api:`Github "/primaryfar";
  case "secondary limit, Retry-After: 1" ~api:`Github "/secondary";
  case "403 with Retry-After, by default" "/secondary/default";
  case "secondary limit, 1s minimum" ~api:`Github
    ~retry:(R.Retry.make ~rate_limit_delay:1. ())
    "/secondarymin";
  case "secondary limit, backoff too soon" ~api:`Github
    ~retry:(R.Retry.make ~rate_limit_delay:0. ())
    "/secondarymin/backoff";
  case "POST 503, not retried" ~meth:`POST "/post503/a";
  case "POST 503, idempotent" ~meth:`POST ~idempotent:true "/post503/b";
  case "POST 503, retrying all methods" ~meth:`POST ~api:`Cloudflare
    "/post503/c";
  case "POST 429, Retry-After: 1" ~meth:`POST "/postlimit";
  case "POST 503, idempotency key" ~meth:`POST ~api:`Stripe "/idem";
  case "POST 503, the caller's key" ~meth:`POST ~api:`Stripe
    ~headers:[ ("Idempotency-Key", "caller-key") ]
    "/idemfixed";
  case "409, not retried" "/conflict/a";
  case "409, retried (Cloudflare's)" ~api:`Cloudflare "/conflict/b";
  (* Streamed bodies (as in check.ml). *)
  let clock = Eio.Stdenv.clock env in
  let scase name f =
    let t0 = now () in
    let outcome =
      try f () with R.Error e -> Format.asprintf "error: %a" R.pp_error e
    in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome (now () -. t0)
  in
  let raw path =
    R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:R.Text ()
  in
  let read_all (d : Openapi_eio.download) =
    Printf.sprintf "ok, %d bytes"
      (String.length
         (Eio.Buf_read.(parse_exn take_all) d.body ~max_size:max_int))
  in
  scase "stalled 2xx body, timeout 1s" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:1.
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/stall") read_all);
  scase "stalled error body, timeout 1s" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:1. ~retry:R.Retry.none
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/stallerr") read_all);
  scase "download unread past its timeout" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:1.
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/big")
        (fun d ->
          Eio.Time.sleep clock 2.5;
          read_all d));
  let upload_op =
    R.make ~meth:`PUT ~path:("/upload/" ^ id) ~response:(R.Json hits_jsont) ()
  in
  scase "upload of 2.5s, progressing, timeout 1s" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload
           (Openapi_eio.Client.with_ ~timeout:1.
              (Openapi_eio.Client.make ~base_url auth client))
           (slow_source ~clock ~every:0.5 ~n:5)
           upload_op));
  scase "upload stalling, timeout 1s" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload
           (Openapi_eio.Client.with_ ~timeout:1.
              (Openapi_eio.Client.make ~base_url auth client))
           (slow_source ~clock ~every:3. ~n:2)
           upload_op));
  scase "logged upload response, but not a secret one's" (fun () ->
      let run ~secret =
        let bodies, log = Check_headers.body_log () in
        let _ =
          Openapi_eio.upload
            (Openapi_eio.Client.with_ ~timeout:5.
               (Openapi_eio.Client.make ~base_url ~log auth client))
            (slow_source ~clock ~every:0. ~n:2)
            { upload_op with R.secret }
        in
        !bodies
      in
      let plain = run ~secret:false in
      let secret = run ~secret:true in
      Check_headers.secret_upload_bodies ~plain ~secret);
  scase "upload answered early (401)" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (Eio.Flow.string_source (String.make (320 * 65536) 'u'))
           (R.make ~meth:`PUT ~path:("/early/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  scase "request body, accepted" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`PUT ~path:("/upload/" ^ id)
              ~body:
                (R.Raw_body
                   {
                     content_type = "application/octet-stream";
                     data = String.make 1234 'b';
                   })
              ~response:(R.Json hits_jsont) ())));
  scase "request body answered early (401)" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`PUT ~path:("/early/" ^ id)
              ~body:
                (R.Raw_body
                   {
                     content_type = "application/octet-stream";
                     data = String.make (320 * 65536) 'u';
                   })
              ~response:(R.Json hits_jsont) ())));
  scase "request body with Content-Range" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`PUT ~path:("/range/" ^ id)
              ~headers:[ ("Content-Range", "bytes 100-1333/5000") ]
              ~body:
                (R.Raw_body
                   {
                     content_type = "application/octet-stream";
                     data = String.make 1234 'b';
                   })
              ~response:(R.Json hits_jsont) ())));
  scase "upload with Content-Range" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload ~length:5000
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (slow_source ~clock ~every:0. ~n:5)
           (R.make ~meth:`PUT ~path:("/range/" ^ id)
              ~headers:[ ("Content-Range", "bytes 0-4999/8000") ]
              ~response:(R.Json hits_jsont) ())));
  (* A client without base URL, on an API with one: the API's. *)
  scase "client upload, the API's base URL" (fun () ->
      let api_base_url = Some base_url in
      let module M = Openapi_eio.Make (struct
        include R.Default_api

        let base_url = api_base_url
      end) in
      Printf.sprintf "ok, server saw %d bytes"
        (M.upload
           (M.Client.with_ ~timeout:5. (M.Client.make auth client))
           (slow_source ~clock ~every:0. ~n:3)
           upload_op));
  scase "exchange: 400 as a response" (fun () ->
      let (r : R.raw) =
        Openapi_eio.exchange
          (Openapi_eio.Client.with_ ~timeout:5.
             (Openapi_eio.Client.make ~base_url auth client))
          (raw "/bad")
      in
      Printf.sprintf "ok, status %d" r.status);
  scase "Log.Response: rate-limit headers" (fun () ->
      let seen = ref [] in
      let log = function
        | R.Log.Response { headers; _ } -> seen := headers
        | _ -> ()
      in
      let _ =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~timeout:5.
             (Openapi_eio.Client.make ~base_url ~log auth client))
          (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont) ())
      in
      Check_headers.rate_limit_headers !seen);
  scase "download, secondary limit, retried" (fun () ->
      Github.download
        (Github.Client.with_ ~timeout:5.
           (Github.Client.make ~base_url auth client))
        (raw "/secondary/download")
        read_all);
  (* Redirects. *)
  case "301, same origin, credentials kept" "/r301";
  case "302, other origin, credentials gone" "/r302x";
  let body =
    R.Raw_body
      { content_type = "application/octet-stream"; data = String.make 1234 'b' }
  in
  scase "POST 303, then a GET" (fun () ->
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`POST ~path:("/r303/" ^ id) ~body
              ~response:(R.Json hits_jsont) ())));
  scase "POST 307, the body sent again" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`POST ~path:("/r307/" ^ id) ~body
              ~response:(R.Json hits_jsont) ())));
  case "redirect loop (at most 5)" "/loop";
  scase "302 for a Raw op, not followed" (fun () ->
      let (r : R.raw) =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~timeout:5.
             (Openapi_eio.Client.make ~base_url auth client))
          (R.make ~meth:`GET ~path:("/moved/" ^ id) ~response:R.Raw ())
      in
      Printf.sprintf "ok, status %d" r.status);
  scase "download through a 302" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5.
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/dl302") read_all);
  (* Redirects not followed: an error that gives the Location. *)
  scase "301, redirects off" (fun () ->
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~follow_redirects:false ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`GET ~path:("/r301/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  scase "download, redirects off" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~follow_redirects:false ~timeout:5.
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/dl302") read_all);
  scase "upload answered with a 307" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (Eio.Flow.string_source (String.make 1234 'b'))
           (R.make ~meth:`PUT ~path:("/r307/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  (* Pacing. *)
  scase "3 mutations, 0.5s apart" (fun () ->
      let t0 = now () in
      (* Through a client, which paces its own requests. *)
      let paced = Paced.Client.make ~base_url ~timeout:5. auth client in
      let _ =
        Eio.Fiber.List.map
          (fun i ->
            Paced.run paced
              (R.make ~meth:`POST
                 ~path:(Printf.sprintf "/m%d/%s" i id)
                 ~response:(R.Json hits_jsont) ()))
          [ 1; 2; 3 ]
      in
      let d = now () -. t0 in
      if d >= 0.95 then "ok, 1s or more" else Printf.sprintf "error: %.2fs" d);
  scase "3 POSTs marked as reads, not spaced" (fun () ->
      let t0 = now () in
      let paced = Paced.Client.make ~base_url ~timeout:5. auth client in
      let _ =
        Eio.Fiber.List.map
          (fun i ->
            Paced.run paced
              (R.make ~meth:`POST ~mutation:false
                 ~path:(Printf.sprintf "/q%d/%s" i id)
                 ~response:(R.Json hits_jsont) ()))
          [ 1; 2; 3 ]
      in
      let d = now () -. t0 in
      if d < 0.45 then "ok, under 0.5s" else Printf.sprintf "error: %.2fs" d);
  scase "4 reads, at most 2 at once" (fun () ->
      let peaks =
        Eio.Fiber.List.map
          (fun _ ->
            Paced.run
              (Paced.Client.with_ ~timeout:5. paced_client)
              (R.make ~meth:`GET ~path:("/inflight/" ^ id)
                 ~response:(R.Json hits_jsont) ()))
          [ 1; 2; 3; 4 ]
      in
      let peak = List.fold_left max 0 peaks in
      if peak <= 2 then Printf.sprintf "ok, %d at most" peak
      else Printf.sprintf "error: %d at once" peak);
  scase "unread downloads, 1 at a time" (fun () ->
      Eio.Switch.run @@ fun sw ->
      for _ = 1 to 2 do
        Eio.Fiber.fork ~sw (fun () ->
            try
              Serial.download (Serial.Client.with_ ~timeout:5. serial_client)
                (raw "/big") (fun _ -> Eio.Time.sleep clock 1.5)
            with R.Error _ -> ())
      done;
      Eio.Time.sleep clock 0.5;
      Printf.sprintf "ok, server saw %d request(s)"
        (Serial.run
           (Serial.Client.with_ ~timeout:5. ~retry:R.Retry.none serial_client)
           (R.make ~meth:`GET ~path:("/x/serial/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  scase "paced upload answered early (401)" (fun () ->
      Printf.sprintf "ok, server saw %d bytes"
        (Serial.upload
           (Serial.Client.with_ ~timeout:5. serial_client)
           (Eio.Flow.string_source (String.make (32 * 65536) 'u'))
           (R.make ~meth:`PUT ~path:("/early/serial/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  scase "then a paced request" (fun () ->
      Printf.sprintf "ok, server saw %d request(s)"
        (Serial.run
           (Serial.Client.with_ ~timeout:5. serial_client)
           (R.make ~meth:`GET ~path:("/x/serial2/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  (* Truncated bodies are transport errors (retried where allowed). *)
  let bytes s = Printf.sprintf "ok, %d bytes" (String.length s) in
  let once = Openapi_eio.no_retry in
  scase "truncated chunked body, run" (fun () ->
      bytes
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
              (Openapi_eio.Client.make ~base_url auth client))
           (raw "/truncchunked/run")));
  scase "short body, run" (fun () ->
      bytes
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
              (Openapi_eio.Client.make ~base_url auth client))
           (raw "/truncshort/run")));
  scase "truncated chunked body, download" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/truncchunked/download")
        read_all);
  scase "short body, download" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/truncshort/download")
        read_all);
  scase "truncated chunked body, exchange" (fun () ->
      let (r : R.raw) =
        Openapi_eio.exchange
          (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
             (Openapi_eio.Client.make ~base_url auth client))
          (raw "/truncchunked/exchange")
      in
      bytes r.body);
  scase "truncated body after a POST" (fun () ->
      bytes
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`POST
              ~path:("/truncchunked/post/" ^ id)
              ~body:(R.Raw_body { content_type = "text/plain"; data = "hello" })
              ~response:R.Text ())));
  scase "truncated once, then retried" (fun () ->
      bytes
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (raw "/trunconce")));
  scase "logged URL, key redacted" (fun () ->
      let urls = ref [] in
      let log = function
        | R.Log.Request { url; _ } -> urls := url :: !urls
        | _ -> ()
      in
      let _ =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~timeout:5.
             (Openapi_eio.Client.make ~base_url ~log auth client))
          (R.make ~meth:`GET ~path:("/x/key/" ^ id)
             ~query:[ ("key", "secret"); ("a", "b") ]
             ~response:(R.Json hits_jsont) ())
      in
      Check_headers.redacted !urls);
  scase "logged bodies, but not a secret request's" (fun () ->
      let run ~secret =
        let bodies, log = Check_headers.body_log () in
        let _ =
          Openapi_eio.run
            (Openapi_eio.Client.with_ ~timeout:5.
               (Openapi_eio.Client.make ~base_url ~log auth client))
            (Check_headers.secret_op ~secret ("/token/" ^ id))
        in
        !bodies
      in
      let plain = run ~secret:false in
      let secret = run ~secret:true in
      Check_headers.secret_bodies ~plain ~secret);
  scase "logged error body, but not a secret request's" (fun () ->
      let run ~secret =
        let bodies, log = Check_headers.error_log () in
        (try
           ignore
             (Openapi_eio.run
                (Openapi_eio.Client.with_ ~timeout:5.
                   (Openapi_eio.Client.make ~base_url ~log auth client))
                (Check_headers.bad_op ~secret ("/bad/" ^ id)))
         with Openapi_eio.Error _ -> ());
        !bodies
      in
      let plain = run ~secret:false in
      let secret = run ~secret:true in
      Check_headers.secret_error_bodies ~plain ~secret);
  (* GitHub: conditional requests, per-call headers. *)
  let etag_op path =
    R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:(R.Json hits_jsont) ()
  in
  scase "conditional GET: 304, cached body" (fun () ->
      let cache = R.Cache.lru () in
      let c =
        Openapi_eio.Client.make ~base_url ~timeout:5. ~cache auth client
      in
      let poll = ref None in
      let on_response ~status:_ ~headers = poll := R.poll_interval headers in
      let a = Openapi_eio.run c (etag_op "/etag") in
      let b =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~on_response c)
          (etag_op "/etag")
      in
      Check_headers.conditional a b !poll);
  scase "cache: another token, a fresh 200" (fun () ->
      let cache = R.Cache.lru () in
      let c1 =
        Openapi_eio.Client.make ~base_url ~timeout:5. ~cache (R.Token "a")
          client
      and c2 =
        Openapi_eio.Client.make ~base_url ~timeout:5. ~cache (R.Token "b")
          client
      in
      let a = Openapi_eio.run c1 (etag_op "/etagauth") in
      let b = Openapi_eio.run c2 (etag_op "/etagauth") in
      Check_headers.fresh a b);
  scase "per-call Accept header" (fun () ->
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              ~headers:[ ("Accept", "application/vnd.github.raw") ]
              (Openapi_eio.Client.make ~base_url auth client))
           (etag_op "/accept")));
  scase "download with a per-call Accept" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5.
           ~headers:[ ("Accept", "application/vnd.github.raw") ]
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/accept/download") read_all);
  scase "request target sent as built" (fun () ->
      Check_headers.same_target id
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (Check_headers.target_op id)));
  (* Review fixes: schemes, header values, upload sources, Link headers,
     URLs without host. *)
  let raw_op path = R.make ~meth:`GET ~path ~response:R.Raw () in
  scase "exchange on a file:// URL" (fun () ->
      let (r : R.raw) =
        Openapi_eio.exchange
          (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
             (Openapi_eio.Client.make
                ~base_url:("file://" ^ Sys.getcwd () ^ "/checks/robust")
                auth client))
          (raw_op "/outcomes.expected")
      in
      Printf.sprintf "ok, status %d, %d bytes" r.status (String.length r.body));
  scase "redirect to file://, not followed" (fun () ->
      let (r : R.raw) =
        Openapi_eio.exchange
          (Openapi_eio.Client.with_ ~follow_redirects:true ~timeout:5.
             ~retry:once
             (Openapi_eio.Client.make ~base_url auth client))
          (raw "/tofile")
      in
      if r.status = 302 then "ok, status 302"
      else
        Printf.sprintf "error: status %d, %d bytes" r.status
          (String.length r.body));
  scase "run, redirect to file://" (fun () ->
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`GET ~path:("/tofile/" ^ id)
              ~response:(R.Json hits_jsont) ())));
  scase "upload, CR LF in the content type" (fun () ->
      try
        Printf.sprintf "error: sent, server saw %d bytes"
          (Openapi_eio.upload ~content_type:"text/plain\r\nX-Injected: 1"
             (Openapi_eio.Client.with_ ~timeout:5.
                (Openapi_eio.Client.make ~base_url auth client))
             (Eio.Flow.string_source "abc")
             (R.make ~meth:`PUT ~path:("/upload/ct/" ^ id)
                ~response:(R.Json hits_jsont) ()))
      with Invalid_argument _ -> "ok, rejected");
  let source_case ?(length = 5000) name source path =
    scase name (fun () ->
        let t0 = now () in
        try
          Printf.sprintf "error: server saw %d bytes"
            (Openapi_eio.upload ~length
               (Openapi_eio.Client.with_ ~timeout:5.
                  (Openapi_eio.Client.make ~base_url auth client))
               source
               (R.make ~meth:`PUT ~path:(path ^ id)
                  ~response:(R.Json hits_jsont) ()))
        with
        | Eio.Cancel.Cancelled _ as e -> raise e
        | e ->
            let m =
              match e with
              | R.Error e -> Format.asprintf "%a" R.pp_error e
              | e -> Printexc.to_string e
            in
            Check_headers.failed_at_once (now () -. t0) m)
  in
  source_case "upload, its source failing" (failing_source ()) "/upload/fail/";
  source_case "upload, its source too short"
    (Eio.Flow.string_source (String.make 1000 'u'))
    "/upload/short/";
  source_case ~length:1000 "upload, its source too long"
    (Eio.Flow.string_source (String.make 2000 'u'))
    "/upload/long/";
  scase "Link headers: two lines, REL=NEXT" (fun () ->
      Check_headers.pages
        (Openapi_eio.all
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url auth client))
           (Check_headers.links_op id)));
  scase "items, two pages" (fun () ->
      Check_headers.pages
        (List.of_seq
           (Openapi_eio.items
              (Openapi_eio.Client.with_ ~timeout:5.
                 (Openapi_eio.Client.make ~base_url auth client))
              (Check_headers.links_op id))));
  scase "a derived client's callbacks" (fun () ->
      let seen = ref [] in
      let note s ~status:_ ~headers:_ = seen := s :: !seen in
      let c =
        Openapi_eio.Client.with_ ~on_response:(note "b")
          (Openapi_eio.Client.with_ ~timeout:5. ~on_response:(note "a")
             (Openapi_eio.Client.make ~base_url auth client))
      in
      let l = Openapi_eio.all c (Check_headers.links_op id) in
      Check_headers.callbacks l (List.rev !seen));
  scase "a redirect, seen by on_response" (fun () ->
      let seen = ref [] in
      let c =
        Openapi_eio.Client.with_ ~timeout:5. ~follow_redirects:true
          ~on_response:(fun ~status ~headers:_ -> seen := status :: !seen)
          (Openapi_eio.Client.make ~base_url auth client)
      in
      let (_ : R.raw) =
        Openapi_eio.run c
          (R.make ~meth:`GET ~path:("/moved/" ^ id) ~response:R.Raw ())
      in
      let run = List.rev !seen in
      seen := [];
      ignore (Openapi_eio.download c (raw "/dl302") read_all);
      Check_headers.redirect_statuses ~run ~download:(List.rev !seen));
  scase "plain http to another host" (fun () ->
      let attempt ?(allow_http = false) ~base_url path =
        match
          Openapi_eio.run
            (Openapi_eio.Client.with_ ~timeout:5. ~retry:R.Retry.none
               ~follow_redirects:true
               (Openapi_eio.Client.make ~allow_http ~base_url auth client))
            (R.make ~meth:`GET ~path ~response:R.Raw ())
        with
        | (_ : R.raw) -> Ok ()
        | exception Openapi_eio.Error e -> Error e
      in
      let direct =
        attempt ~base_url:"http://not-local.invalid:8" ("/x/" ^ id)
      in
      let redirect = attempt ~base_url ("/away/" ^ id) in
      let allowed = attempt ~allow_http:true ~base_url ("/away/" ^ id) in
      Check_headers.cleartext ~direct ~redirect ~allowed);
  (* Review fixes (2): fragments, upload lengths, downloads' error and
     redirect bodies. *)
  scase "URL with a fragment, not sent" (fun () ->
      Check_headers.fragment_target
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5.
              (Openapi_eio.Client.make ~base_url:(base_url ^ "#frag") auth
                 client))
           (Check_headers.target_op id)));
  scase "upload, negative length" (fun () ->
      try
        Printf.sprintf "error: sent, server saw %d bytes"
          (Openapi_eio.upload ~length:(-1)
             (Openapi_eio.Client.with_ ~timeout:5.
                (Openapi_eio.Client.make ~base_url auth client))
             (Eio.Flow.string_source "abc")
             upload_op)
      with Invalid_argument _ -> "ok, rejected");
  let http_status status f =
    try "error: " ^ f () with R.Error e -> Check_headers.http_status status e
  in
  scase "download, body answered early (401)" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5. ~retry:once
           (Openapi_eio.Client.make ~base_url auth client))
        (R.make ~meth:`PUT ~path:("/early/download/" ^ id)
           ~body:
             (R.Raw_body
                {
                  content_type = "application/octet-stream";
                  data = String.make (320 * 65536) 'u';
                })
           ~response:R.Text ())
        read_all);
  scase "download, 400, long body stalled" (fun () ->
      http_status 400 (fun () ->
          Openapi_eio.download
            (Openapi_eio.Client.with_ ~timeout:1. ~retry:once
               (Openapi_eio.Client.make ~base_url auth client))
            (raw "/stallbig") read_all));
  scase "download, 302, its body stalled" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:1. ~retry:once
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/stall302") read_all);
  scase "a paced download frees its slot" (fun () ->
      Serial.download (Serial.Client.with_ ~timeout:5. serial_client)
        (raw "/big") (fun _ ->
          match
            Eio.Time.with_timeout clock 2. (fun () ->
                Ok
                  (Serial.run
                     (Serial.Client.with_ ~timeout:5. serial_client)
                     (R.make ~meth:`GET ~path:("/x/serialdl/" ^ id)
                        ~response:(R.Json hits_jsont) ())))
          with
          | Ok n -> Printf.sprintf "ok, server saw %d request(s)" n
          | Error `Timeout -> "error: blocked by the download"));
  scase "client headers, with_auth" (fun () ->
      let c =
        Openapi_eio.Client.make ~base_url ~timeout:5.
          ~headers:[ ("X-Client", "client") ]
          (R.Token "a") client
      in
      let op = raw "/whoami" in
      let a = Openapi_eio.run c op in
      let b = Openapi_eio.run c (R.add_headers [ ("X-Client", "op") ] op) in
      let d =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~headers:[ ("X-Client", "call") ] c)
          op
      in
      let e =
        Openapi_eio.run (Openapi_eio.Client.with_auth c (R.Token "b")) op
      in
      Check_headers.client_headers [ a; b; d; e ]);
  (* A credentials provider (as in check.ml). *)
  let fresh ?(meth = `GET) ?body suffix =
    R.make ~meth
      ~path:("/fresh/" ^ id ^ suffix)
      ?body ~response:(R.Json hits_jsont) ()
  in
  let with_provider ?log () =
    let p = Check_headers.provider () in
    let credentials ?rejected () = Check_headers.provide p ?rejected () in
    ( p,
      Openapi_eio.Client.make ~base_url ~timeout:5. ?log ~credentials
        (R.Headers []) client )
  in
  scase "provider: 401, renewed" (fun () ->
      let logged = ref [] in
      let p, c =
        with_provider
          ~log:(fun e -> logged := Format.asprintf "%a" R.Log.pp e :: !logged)
          ()
      in
      let n = Openapi_eio.run c (fresh "") in
      Check_headers.renewed ~logged:!logged p
        (Printf.sprintf "ok, server saw %d request(s)" n));
  scase "provider: POST 401, sent again" (fun () ->
      let p, c = with_provider () in
      let body =
        R.Raw_body { content_type = "application/json"; data = "{}" }
      in
      let n = Openapi_eio.run c (fresh ~meth:`POST ~body "-post") in
      Check_headers.renewed p (Printf.sprintf "ok, server saw %d request(s)" n));
  scase "provider: 4 at once, 1 renewal" (fun () ->
      let p, c = with_provider () in
      let l =
        Eio.Fiber.List.map
          (fun _ -> Openapi_eio.run c (fresh "-many"))
          [ 1; 2; 3; 4 ]
      in
      Check_headers.renewed p (Printf.sprintf "ok, %d answers" (List.length l)));
  scase "provider, credentials:false" (fun () ->
      let c =
        Openapi_eio.Client.make ~base_url ~timeout:5.
          ~credentials:(fun ?rejected:_ () -> [ ("Authorization", "Bearer x") ])
          (R.Token "a") client
      in
      "ok, "
      ^ Openapi_eio.run
          (Openapi_eio.Client.with_ ~credentials:false c)
          (raw "/creds/no"));
  scase "provider: upload 401, not sent again" (fun () ->
      let _, c = with_provider () in
      Printf.sprintf "ok, server saw %d bytes"
        (Openapi_eio.upload c
           (slow_source ~clock ~every:0. ~n:3)
           (fresh ~meth:`PUT "-up")));
  scase "compressed body, run" (fun () ->
      let headers = ref [] in
      let on_response ~status:_ ~headers:h = headers := h in
      let s =
        Openapi_eio.run
          (Openapi_eio.Client.with_ ~timeout:5. ~on_response
             (Openapi_eio.Client.make ~base_url auth client))
          (raw "/gzip/run")
      in
      Check_headers.decoded (String.length s) !headers);
  scase "compressed body, download" (fun () ->
      Openapi_eio.download
        (Openapi_eio.Client.with_ ~timeout:5.
           ~headers:[ ("Accept-Encoding", "gzip") ]
           (Openapi_eio.Client.make ~base_url auth client))
        (raw "/gzip/download")
        (fun d ->
          Check_headers.downloaded
            (Eio.Buf_read.(parse_exn take_all) d.body ~max_size:max_int)
            d.headers));
  case "URL without a host" ~retry:R.Retry.none
    ~base_url:("http://:" ^ Check_headers.port base_url)
    "/x";
  scase "6 unread downloads, then a request" (fun () ->
      Eio.Switch.run @@ fun sw ->
      for _ = 1 to 6 do
        Eio.Fiber.fork ~sw (fun () ->
            try
              Openapi_eio.download
                (Openapi_eio.Client.with_ ~timeout:5.
                   (Openapi_eio.Client.make ~base_url auth client))
                (raw "/big")
                (fun _ -> Eio.Time.sleep clock 1.5)
            with R.Error _ -> ())
      done;
      Eio.Time.sleep clock 0.5;
      Printf.sprintf "ok, server saw %d request(s)"
        (Openapi_eio.run
           (Openapi_eio.Client.with_ ~timeout:5. ~retry:R.Retry.none
              (Openapi_eio.Client.make ~base_url auth client))
           (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont)
              ())))
