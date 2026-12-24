(* native_async BASE_URL: the checks of check.ml, with Openapi_async. *)
module R = struct
  include Openapi_runtime
  include Openapi_runner
end

open Async_kernel

let ( let* ) d f = Deferred.bind d ~f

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

module Github = Openapi_async.Make (Api (struct
  let rules = R.Retry.github_rules
end))

module Stripe = Openapi_async.Make (Api (struct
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

module Paced = Openapi_async.Make (Paced_api (struct
  let pacing =
    R.Pacing.make ~max_concurrent:2 ~max_concurrent_mutations:1
      ~mutation_interval:0.5 ()
end))

module Serial = Openapi_async.Make (Paced_api (struct
  let pacing = R.Pacing.make ~max_concurrent:1 ()
end))

module Cloudflare = Openapi_async.Make (Api (struct
  let rules =
    {
      R.Retry.default_rules with
      classify = R.Retry.classify ~conflict:true;
      retry_all_methods = true;
    }
end))

let main () =
  let base_url = Sys.argv.(1) in
  Random.self_init ();
  let id = Printf.sprintf "%08x" (Random.bits ()) in
  let auth = R.Token "unused" in
  (* The paced APIs' clients, each of which paces its own requests, for
     cases that follow one another. *)
  let paced_client = Paced.Client.make ~base_url auth in
  let serial_client = Serial.Client.make ~base_url auth in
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
    let t0 = Unix.gettimeofday () in
    let* r =
      Monitor.try_with ~extract_exn:true (fun () ->
          match api with
          | _ when via_client ->
              Openapi_async.run
                (Openapi_async.Client.with_ ~on_retry
                   (Openapi_async.Client.from_env ~getenv:(getenv base_url)
                      ?timeout ?retry ?user_agent ()))
                op
          | `Default ->
              Openapi_async.run
                (Openapi_async.Client.with_ ?timeout ?retry ~on_retry
                   (Openapi_async.Client.make ~base_url ?user_agent auth))
                op
          | `Github ->
              Github.run
                (Github.Client.with_ ?timeout ?retry ~on_retry
                   (Github.Client.make ~base_url ?user_agent auth))
                op
          | `Stripe ->
              Stripe.run
                (Stripe.Client.with_ ?timeout ?retry ~on_retry
                   (Stripe.Client.make ~base_url ?user_agent auth))
                op
          | `Cloudflare ->
              Cloudflare.run
                (Cloudflare.Client.with_ ?timeout ?retry ~on_retry
                   (Cloudflare.Client.make ~base_url ?user_agent auth))
                op)
    in
    let outcome =
      match r with
      | Ok h -> Printf.sprintf "ok, server saw %d request(s)" h
      | Error (R.Error e) -> Format.asprintf "error: %a" R.pp_error e
      | Error e -> raise e
    in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome
      (Unix.gettimeofday () -. t0);
    List.iter (fun r -> Printf.printf "    retry %s\n" r) (List.rev !retries);
    Deferred.unit
  in
  let* () = case "503, 503, then 200" "/flaky" in
  let* () = case "429 with Retry-After: 1" "/ratelimit" in
  let* () = case "always 503 (2 retries)" "/always503" in
  let* () = case "400 (not retried)" "/bad" in
  let* () =
    case "slow (3s), timeout 1s, no retry" ~timeout:1.
      ~retry:Openapi_async.no_retry "/slow"
  in
  let* () = case "slow (3s), timeout 5s" ~timeout:5. "/slow" in
  let* () = case "503, Retry-After as an HTTP date" "/retrydate" in
  let* () =
    case "always 503, no retry" ~retry:Openapi_async.no_retry "/always503"
  in
  let* () = case "User-Agent" ~user_agent:"robust-check/1" "/ua" in
  let* () =
    case "Client.from_env, User-Agent" ~via_client:true
      ~user_agent:"robust-check/1" "/ua"
  in
  let* () =
    case "closed port (transport error)" ~base_url:"http://127.0.0.1:1"
      ~retry:{ Openapi_async.default_retry with initial_delay = 0.2 }
      "/x"
  in
  (* Rate limits, idempotency, 409. *)
  let* () = case "primary limit, reset in 2s" ~api:`Github "/primary" in
  let* () = case "primary limit, reset in an hour" ~api:`Github "/primaryfar" in
  let* () = case "secondary limit, Retry-After: 1" ~api:`Github "/secondary" in
  let* () = case "403 with Retry-After, by default" "/secondary/default" in
  let* () =
    case "secondary limit, 1s minimum" ~api:`Github
      ~retry:(R.Retry.make ~rate_limit_delay:1. ())
      "/secondarymin"
  in
  let* () =
    case "secondary limit, backoff too soon" ~api:`Github
      ~retry:(R.Retry.make ~rate_limit_delay:0. ())
      "/secondarymin/backoff"
  in
  let* () = case "POST 503, not retried" ~meth:`POST "/post503/a" in
  let* () =
    case "POST 503, idempotent" ~meth:`POST ~idempotent:true "/post503/b"
  in
  let* () =
    case "POST 503, retrying all methods" ~meth:`POST ~api:`Cloudflare
      "/post503/c"
  in
  let* () = case "POST 429, Retry-After: 1" ~meth:`POST "/postlimit" in
  let* () = case "POST 503, idempotency key" ~meth:`POST ~api:`Stripe "/idem" in
  let* () =
    case "POST 503, the caller's key" ~meth:`POST ~api:`Stripe
      ~headers:[ ("Idempotency-Key", "caller-key") ]
      "/idemfixed"
  in
  let* () = case "409, not retried" "/conflict/a" in
  let* () = case "409, retried (Cloudflare's)" ~api:`Cloudflare "/conflict/b" in
  (* Streamed bodies (as in check.ml). A body is whole only if [transfer]
     says so. *)
  let sleep s = Clock_ns.after (Core.Time_ns.Span.of_sec s) in
  let scase name f =
    let t0 = Unix.gettimeofday () in
    let* r = Monitor.try_with ~extract_exn:true f in
    let outcome =
      match r with
      | Ok s -> s
      | Error (R.Error e) -> Format.asprintf "error: %a" R.pp_error e
      | Error e -> raise e
    in
    Printf.printf "%-34s %-45s %.1fs\n%!" name outcome
      (Unix.gettimeofday () -. t0);
    Deferred.unit
  in
  let raw path =
    R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:R.Text ()
  in
  let read_all (d : Openapi_async.download) =
    let* l = Pipe.to_list d.body in
    let* t = d.transfer in
    match t with
    | Ok () ->
        return
          (Printf.sprintf "ok, %d bytes" (String.length (String.concat "" l)))
    | Error e -> raise (R.Error e)
  in
  let* () =
    scase "stalled 2xx body, timeout 1s" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:1.
               (Openapi_async.Client.make ~base_url auth))
            (raw "/stall")
        in
        read_all d)
  in
  let* () =
    scase "stalled error body, timeout 1s" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:1.
               ~retry:Openapi_async.no_retry
               (Openapi_async.Client.make ~base_url auth))
            (raw "/stallerr")
        in
        read_all d)
  in
  let* () =
    scase "download unread past its timeout" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:1.
               (Openapi_async.Client.make ~base_url auth))
            (raw "/big")
        in
        let* () = sleep 2.5 in
        read_all d)
  in
  let upload_op =
    R.make ~meth:`PUT ~path:("/upload/" ^ id) ~response:(R.Json hits_jsont) ()
  in
  let chunks ~every ~n =
    Pipe.create_reader ~close_on_exception:true (fun w ->
        let rec loop i =
          if i > n then Deferred.unit
          else
            let* () = sleep every in
            let* () = Pipe.write w (String.make 1000 'u') in
            loop (i + 1)
        in
        loop 1)
  in
  let* () =
    scase "upload of 2.5s, progressing, timeout 1s" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload
             (Openapi_async.Client.with_ ~timeout:1.
                (Openapi_async.Client.make ~base_url auth))
             (chunks ~every:0.5 ~n:5) upload_op))
  in
  let* () =
    scase "upload stalling, timeout 1s" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload
             (Openapi_async.Client.with_ ~timeout:1.
                (Openapi_async.Client.make ~base_url auth))
             (chunks ~every:3. ~n:2) upload_op))
  in
  let* () =
    scase "logged upload response, but not a secret one's" (fun () ->
        let run ~secret =
          let bodies, log = Check_headers.body_log () in
          Deferred.map
            ~f:(fun _ -> !bodies)
            (Openapi_async.upload
               (Openapi_async.Client.with_ ~timeout:5.
                  (Openapi_async.Client.make ~base_url ~log auth))
               (chunks ~every:0. ~n:2)
               { upload_op with R.secret })
        in
        let* plain = run ~secret:false in
        let* secret = run ~secret:true in
        return (Check_headers.secret_upload_bodies ~plain ~secret))
  in
  let* () =
    scase "upload answered early (401)" (fun () ->
        let big =
          Pipe.of_list (List.init 320 (fun _ -> String.make 65536 'u'))
        in
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             big
             (R.make ~meth:`PUT ~path:("/early/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "request body, accepted" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`PUT ~path:("/upload/" ^ id)
                ~body:
                  (R.Raw_body
                     {
                       content_type = "application/octet-stream";
                       data = String.make 1234 'b';
                     })
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "request body answered early (401)" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`PUT ~path:("/early/" ^ id)
                ~body:
                  (R.Raw_body
                     {
                       content_type = "application/octet-stream";
                       data = String.make (320 * 65536) 'u';
                     })
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "request body with Content-Range" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`PUT ~path:("/range/" ^ id)
                ~headers:[ ("Content-Range", "bytes 100-1333/5000") ]
                ~body:
                  (R.Raw_body
                     {
                       content_type = "application/octet-stream";
                       data = String.make 1234 'b';
                     })
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "upload with Content-Range" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload ~length:5000
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (chunks ~every:0. ~n:5)
             (R.make ~meth:`PUT ~path:("/range/" ^ id)
                ~headers:[ ("Content-Range", "bytes 0-4999/8000") ]
                ~response:(R.Json hits_jsont) ())))
  in
  (* A client without base URL, on an API with one: the API's. *)
  let* () =
    scase "client upload, the API's base URL" (fun () ->
        let api_base_url = Some base_url in
        let module M = Openapi_async.Make (struct
          include R.Default_api

          let base_url = api_base_url
        end) in
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (M.upload
             (M.Client.with_ ~timeout:5. (M.Client.make auth))
             (chunks ~every:0. ~n:3) upload_op))
  in
  let* () =
    scase "exchange: 400 as a response" (fun () ->
        Deferred.map
          ~f:(fun (r : R.raw) -> Printf.sprintf "ok, status %d" r.status)
          (Openapi_async.exchange
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (raw "/bad")))
  in
  let* () =
    scase "Log.Response: rate-limit headers" (fun () ->
        let seen = ref [] in
        let log = function
          | R.Log.Response { headers; _ } -> seen := headers
          | _ -> ()
        in
        Deferred.map
          ~f:(fun _ -> Check_headers.rate_limit_headers !seen)
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url ~log auth))
             (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont)
                ())))
  in
  let* () =
    scase "download, secondary limit, retried" (fun () ->
        let* d =
          Github.download
            (Github.Client.with_ ~timeout:5.
               (Github.Client.make ~base_url auth))
            (raw "/secondary/download")
        in
        read_all d)
  in
  (* Redirects. *)
  let* () = case "301, same origin, credentials kept" "/r301" in
  let* () = case "302, other origin, credentials gone" "/r302x" in
  let body =
    R.Raw_body
      { content_type = "application/octet-stream"; data = String.make 1234 'b' }
  in
  let* () =
    scase "POST 303, then a GET" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`POST ~path:("/r303/" ^ id) ~body
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "POST 307, the body sent again" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`POST ~path:("/r307/" ^ id) ~body
                ~response:(R.Json hits_jsont) ())))
  in
  let* () = case "redirect loop (at most 5)" "/loop" in
  let* () =
    scase "302 for a Raw op, not followed" (fun () ->
        Deferred.map
          ~f:(fun (r : R.raw) -> Printf.sprintf "ok, status %d" r.status)
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`GET ~path:("/moved/" ^ id) ~response:R.Raw ())))
  in
  let* () =
    scase "download through a 302" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5.
               (Openapi_async.Client.make ~base_url auth))
            (raw "/dl302")
        in
        read_all d)
  in
  (* Redirects not followed: an error that gives the Location. *)
  let* () =
    scase "301, redirects off" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~follow_redirects:false ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`GET ~path:("/r301/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "download, redirects off" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~follow_redirects:false ~timeout:5.
               (Openapi_async.Client.make ~base_url auth))
            (raw "/dl302")
        in
        read_all d)
  in
  let* () =
    scase "upload answered with a 307" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (Pipe.of_list [ String.make 1234 'b' ])
             (R.make ~meth:`PUT ~path:("/r307/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  (* Pacing. *)
  let* () =
    scase "3 mutations, 0.5s apart" (fun () ->
        let t0 = Unix.gettimeofday () in
        (* Through a client, which paces its own requests. *)
        let client = Paced.Client.make ~base_url ~timeout:5. auth in
        let* _ =
          Deferred.List.map ~how:`Parallel [ 1; 2; 3 ] ~f:(fun i ->
              Paced.run client
                (R.make ~meth:`POST
                   ~path:(Printf.sprintf "/m%d/%s" i id)
                   ~response:(R.Json hits_jsont) ()))
        in
        let d = Unix.gettimeofday () -. t0 in
        return
          (if d >= 0.95 then "ok, 1s or more"
           else Printf.sprintf "error: %.2fs" d))
  in
  let* () =
    scase "3 POSTs marked as reads, not spaced" (fun () ->
        let t0 = Unix.gettimeofday () in
        let client = Paced.Client.make ~base_url ~timeout:5. auth in
        let* _ =
          Deferred.List.map ~how:`Parallel [ 1; 2; 3 ] ~f:(fun i ->
              Paced.run client
                (R.make ~meth:`POST ~mutation:false
                   ~path:(Printf.sprintf "/q%d/%s" i id)
                   ~response:(R.Json hits_jsont) ()))
        in
        let d = Unix.gettimeofday () -. t0 in
        return
          (if d < 0.45 then "ok, under 0.5s"
           else Printf.sprintf "error: %.2fs" d))
  in
  let* () =
    scase "4 reads, at most 2 at once" (fun () ->
        let* peaks =
          Deferred.List.map ~how:`Parallel [ 1; 2; 3; 4 ] ~f:(fun _ ->
              Paced.run
                (Paced.Client.with_ ~timeout:5. paced_client)
                (R.make ~meth:`GET ~path:("/inflight/" ^ id)
                   ~response:(R.Json hits_jsont) ()))
        in
        let peak = List.fold_left max 0 peaks in
        return
          (if peak <= 2 then Printf.sprintf "ok, %d at most" peak
           else Printf.sprintf "error: %d at once" peak))
  in
  let* () =
    scase "unread downloads, 1 at a time" (fun () ->
        let* _ds =
          Deferred.List.map ~how:`Sequential [ 1; 2 ] ~f:(fun _ ->
              Serial.download
                (Serial.Client.with_ ~timeout:5. serial_client)
                (raw "/big"))
        in
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Serial.run
             (Serial.Client.with_ ~timeout:5. ~retry:Openapi_async.no_retry
                serial_client)
             (R.make ~meth:`GET ~path:("/x/serial/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "paced upload answered early (401)" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Serial.upload
             (Serial.Client.with_ ~timeout:5. serial_client)
             (Pipe.of_list (List.init 32 (fun _ -> String.make 65536 'u')))
             (R.make ~meth:`PUT ~path:("/early/serial/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "then a paced request" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Serial.run
             (Serial.Client.with_ ~timeout:5. serial_client)
             (R.make ~meth:`GET ~path:("/x/serial2/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  (* Truncated bodies are transport errors (retried where allowed). *)
  let bytes s = Printf.sprintf "ok, %d bytes" (String.length s) in
  let once = Openapi_async.no_retry in
  let* () =
    scase "truncated chunked body, run" (fun () ->
        Deferred.map ~f:bytes
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (raw "/truncchunked/run")))
  in
  let* () =
    scase "short body, run" (fun () ->
        Deferred.map ~f:bytes
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (raw "/truncshort/run")))
  in
  let* () =
    scase "truncated chunked body, download" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5. ~retry:once
               (Openapi_async.Client.make ~base_url auth))
            (raw "/truncchunked/download")
        in
        read_all d)
  in
  let* () =
    scase "short body, download" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5. ~retry:once
               (Openapi_async.Client.make ~base_url auth))
            (raw "/truncshort/download")
        in
        read_all d)
  in
  let* () =
    scase "truncated chunked body, exchange" (fun () ->
        Deferred.map
          ~f:(fun (r : R.raw) -> bytes r.body)
          (Openapi_async.exchange
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (raw "/truncchunked/exchange")))
  in
  let* () =
    scase "truncated body after a POST" (fun () ->
        Deferred.map ~f:bytes
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`POST
                ~path:("/truncchunked/post/" ^ id)
                ~body:
                  (R.Raw_body { content_type = "text/plain"; data = "hello" })
                ~response:R.Text ())))
  in
  let* () =
    scase "truncated once, then retried" (fun () ->
        Deferred.map ~f:bytes
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (raw "/trunconce")))
  in
  let* () =
    scase "logged URL, key redacted" (fun () ->
        let urls = ref [] in
        let log = function
          | R.Log.Request { url; _ } -> urls := url :: !urls
          | _ -> ()
        in
        Deferred.map
          ~f:(fun _ -> Check_headers.redacted !urls)
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url ~log auth))
             (R.make ~meth:`GET ~path:("/x/key/" ^ id)
                ~query:[ ("key", "secret"); ("a", "b") ]
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "logged bodies, but not a secret request's" (fun () ->
        let run ~secret =
          let bodies, log = Check_headers.body_log () in
          Deferred.map
            ~f:(fun _ -> !bodies)
            (Openapi_async.run
               (Openapi_async.Client.with_ ~timeout:5.
                  (Openapi_async.Client.make ~base_url ~log auth))
               (Check_headers.secret_op ~secret ("/token/" ^ id)))
        in
        let* plain = run ~secret:false in
        let* secret = run ~secret:true in
        return (Check_headers.secret_bodies ~plain ~secret))
  in
  let* () =
    scase "logged error body, but not a secret request's" (fun () ->
        let run ~secret =
          let bodies, log = Check_headers.error_log () in
          Deferred.map
            ~f:(fun _ -> !bodies)
            (Monitor.try_with ~extract_exn:true (fun () ->
                 Openapi_async.run
                   (Openapi_async.Client.with_ ~timeout:5.
                      (Openapi_async.Client.make ~base_url ~log auth))
                   (Check_headers.bad_op ~secret ("/bad/" ^ id))))
        in
        let* plain = run ~secret:false in
        let* secret = run ~secret:true in
        return (Check_headers.secret_error_bodies ~plain ~secret))
  in
  (* GitHub: conditional requests, per-call headers. *)
  let etag_op path =
    R.make ~meth:`GET ~path:(path ^ "/" ^ id) ~response:(R.Json hits_jsont) ()
  in
  let* () =
    scase "conditional GET: 304, cached body" (fun () ->
        let cache = R.Cache.lru () in
        let c = Openapi_async.Client.make ~base_url ~timeout:5. ~cache auth in
        let poll = ref None in
        let on_response ~status:_ ~headers = poll := R.poll_interval headers in
        let* a = Openapi_async.run c (etag_op "/etag") in
        let* b =
          Openapi_async.run
            (Openapi_async.Client.with_ ~on_response c)
            (etag_op "/etag")
        in
        return (Check_headers.conditional a b !poll))
  in
  let* () =
    scase "cache: another token, a fresh 200" (fun () ->
        let cache = R.Cache.lru () in
        let c1 =
          Openapi_async.Client.make ~base_url ~timeout:5. ~cache (R.Token "a")
        and c2 =
          Openapi_async.Client.make ~base_url ~timeout:5. ~cache (R.Token "b")
        in
        let* a = Openapi_async.run c1 (etag_op "/etagauth") in
        let* b = Openapi_async.run c2 (etag_op "/etagauth") in
        return (Check_headers.fresh a b))
  in
  let* () =
    scase "per-call Accept header" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                ~headers:[ ("Accept", "application/vnd.github.raw") ]
                (Openapi_async.Client.make ~base_url auth))
             (etag_op "/accept")))
  in
  let* () =
    scase "download with a per-call Accept" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5.
               ~headers:[ ("Accept", "application/vnd.github.raw") ]
               (Openapi_async.Client.make ~base_url auth))
            (raw "/accept/download")
        in
        read_all d)
  in
  let* () =
    scase "request target sent as built" (fun () ->
        Deferred.map
          ~f:(Check_headers.same_target id)
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (Check_headers.target_op id)))
  in
  (* Review fixes: schemes, header values, upload sources, Link headers,
     URLs without host. *)
  let raw_op path = R.make ~meth:`GET ~path ~response:R.Raw () in
  let* () =
    scase "exchange on a file:// URL" (fun () ->
        Deferred.map
          ~f:(fun (r : R.raw) ->
            Printf.sprintf "ok, status %d, %d bytes" r.status
              (String.length r.body))
          (Openapi_async.exchange
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make
                   ~base_url:("file://" ^ Sys.getcwd () ^ "/checks/robust")
                   auth))
             (raw_op "/outcomes.expected")))
  in
  let* () =
    scase "redirect to file://, not followed" (fun () ->
        Deferred.map
          ~f:(fun (r : R.raw) ->
            if r.status = 302 then "ok, status 302"
            else
              Printf.sprintf "error: status %d, %d bytes" r.status
                (String.length r.body))
          (Openapi_async.exchange
             (Openapi_async.Client.with_ ~follow_redirects:true ~timeout:5.
                ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (raw "/tofile")))
  in
  let* () =
    scase "run, redirect to file://" (fun () ->
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5. ~retry:once
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`GET ~path:("/tofile/" ^ id)
                ~response:(R.Json hits_jsont) ())))
  in
  let* () =
    scase "upload, CR LF in the content type" (fun () ->
        let* r =
          Monitor.try_with ~extract_exn:true (fun () ->
              Openapi_async.upload ~content_type:"text/plain\r\nX-Injected: 1"
                (Openapi_async.Client.with_ ~timeout:5.
                   (Openapi_async.Client.make ~base_url auth))
                (Pipe.of_list [ "abc" ])
                (R.make ~meth:`PUT ~path:("/upload/ct/" ^ id)
                   ~response:(R.Json hits_jsont) ()))
        in
        match r with
        | Ok n -> return (Printf.sprintf "error: sent, server saw %d bytes" n)
        | Error (Invalid_argument _) -> return "ok, rejected"
        | Error e -> raise e)
  in
  let source_case ?(length = 5000) name chunks path =
    scase name (fun () ->
        let t0 = Unix.gettimeofday () in
        let* r =
          Monitor.try_with ~extract_exn:true (fun () ->
              Openapi_async.upload ~length
                (Openapi_async.Client.with_ ~timeout:5.
                   (Openapi_async.Client.make ~base_url auth))
                chunks
                (R.make ~meth:`PUT ~path:(path ^ id)
                   ~response:(R.Json hits_jsont) ()))
        in
        match r with
        | Ok n -> return (Printf.sprintf "error: server saw %d bytes" n)
        | Error e ->
            let m =
              match e with
              | R.Error e -> Format.asprintf "%a" R.pp_error e
              | e -> Printexc.to_string e
            in
            return (Check_headers.failed_at_once (Unix.gettimeofday () -. t0) m))
  in
  (* A pipe cannot fail its reader: its writer stops early, as in the next
     case. *)
  let* () =
    source_case "upload, its source failing"
      (Pipe.create_reader ~close_on_exception:false (fun w ->
           Pipe.write w (String.make 1000 'u')))
      "/upload/fail/"
  in
  let* () =
    source_case "upload, its source too short"
      (Pipe.of_list [ String.make 1000 'u' ])
      "/upload/short/"
  in
  let* () =
    source_case ~length:1000 "upload, its source too long"
      (Pipe.of_list [ String.make 2000 'u' ])
      "/upload/long/"
  in
  let* () =
    scase "Link headers: two lines, REL=NEXT" (fun () ->
        Deferred.map ~f:Check_headers.pages
          (Openapi_async.all
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url auth))
             (Check_headers.links_op id)))
  in
  let* () =
    scase "items, two pages" (fun () ->
        Deferred.map
          (Pipe.to_list
             (Openapi_async.items
                (Openapi_async.Client.with_ ~timeout:5.
                   (Openapi_async.Client.make ~base_url auth))
                (Check_headers.links_op id)))
          ~f:(fun l ->
            Check_headers.pages
              (List.map (function Ok x -> x | Error e -> raise e) l)))
  in
  let* () =
    scase "a derived client's callbacks" (fun () ->
        let seen = ref [] in
        let note s ~status:_ ~headers:_ = seen := s :: !seen in
        let c =
          Openapi_async.Client.with_ ~on_response:(note "b")
            (Openapi_async.Client.with_ ~timeout:5. ~on_response:(note "a")
               (Openapi_async.Client.make ~base_url auth))
        in
        Deferred.map
          ~f:(fun l -> Check_headers.callbacks l (List.rev !seen))
          (Openapi_async.all c (Check_headers.links_op id)))
  in
  let* () =
    scase "a redirect, seen by on_response" (fun () ->
        let seen = ref [] in
        let c =
          Openapi_async.Client.with_ ~timeout:5. ~follow_redirects:true
            ~on_response:(fun ~status ~headers:_ -> seen := status :: !seen)
            (Openapi_async.Client.make ~base_url auth)
        in
        let* (_ : R.raw) =
          Openapi_async.run c
            (R.make ~meth:`GET ~path:("/moved/" ^ id) ~response:R.Raw ())
        in
        let run = List.rev !seen in
        seen := [];
        let* d = Openapi_async.download c (raw "/dl302") in
        Deferred.map
          ~f:(fun _ ->
            Check_headers.redirect_statuses ~run ~download:(List.rev !seen))
          (read_all d))
  in
  let* () =
    scase "plain http to another host" (fun () ->
        let attempt ?(allow_http = false) ~base_url path =
          let* r =
            Monitor.try_with ~extract_exn:true (fun () ->
                Openapi_async.run
                  (Openapi_async.Client.with_ ~timeout:5.
                     ~retry:Openapi_async.no_retry ~follow_redirects:true
                     (Openapi_async.Client.make ~allow_http ~base_url auth))
                  (R.make ~meth:`GET ~path ~response:R.Raw ()))
          in
          match r with
          | Ok (_ : R.raw) -> return (Ok ())
          | Error (Openapi_async.Error e) -> return (Error e)
          | Error e -> raise e
        in
        let* direct =
          attempt ~base_url:"http://not-local.invalid:8" ("/x/" ^ id)
        in
        let* redirect = attempt ~base_url ("/away/" ^ id) in
        let* allowed = attempt ~allow_http:true ~base_url ("/away/" ^ id) in
        return (Check_headers.cleartext ~direct ~redirect ~allowed))
  in
  (* Review fixes (2): fragments, upload lengths, downloads' error and
     redirect bodies. *)
  let* () =
    scase "URL with a fragment, not sent" (fun () ->
        Deferred.map ~f:Check_headers.fragment_target
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                (Openapi_async.Client.make ~base_url:(base_url ^ "#frag") auth))
             (Check_headers.target_op id)))
  in
  let* () =
    scase "upload, negative length" (fun () ->
        let* r =
          Monitor.try_with ~extract_exn:true (fun () ->
              Openapi_async.upload ~length:(-1)
                (Openapi_async.Client.with_ ~timeout:5.
                   (Openapi_async.Client.make ~base_url auth))
                (Pipe.of_list [ "abc" ]) upload_op)
        in
        match r with
        | Ok n -> return (Printf.sprintf "error: sent, server saw %d bytes" n)
        | Error (Invalid_argument _) -> return "ok, rejected"
        | Error e -> raise e)
  in
  let http_status status f =
    let* r =
      Monitor.try_with ~extract_exn:true (fun () ->
          Deferred.bind (f ()) ~f:read_all)
    in
    match r with
    | Ok s -> return ("error: " ^ s)
    | Error (R.Error e) -> return (Check_headers.http_status status e)
    | Error e -> raise e
  in
  let* () =
    scase "download, body answered early (401)" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5. ~retry:once
               (Openapi_async.Client.make ~base_url auth))
            (R.make ~meth:`PUT ~path:("/early/download/" ^ id)
               ~body:
                 (R.Raw_body
                    {
                      content_type = "application/octet-stream";
                      data = String.make (320 * 65536) 'u';
                    })
               ~response:R.Text ())
        in
        read_all d)
  in
  let* () =
    scase "download, 400, long body stalled" (fun () ->
        http_status 400 (fun () ->
            Openapi_async.download
              (Openapi_async.Client.with_ ~timeout:1. ~retry:once
                 (Openapi_async.Client.make ~base_url auth))
              (raw "/stallbig")))
  in
  let* () =
    scase "download, 302, its body stalled" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:1. ~retry:once
               (Openapi_async.Client.make ~base_url auth))
            (raw "/stall302")
        in
        read_all d)
  in
  let* () =
    scase "a paced download frees its slot" (fun () ->
        let* d =
          Serial.download
            (Serial.Client.with_ ~timeout:5. serial_client)
            (raw "/big")
        in
        let* r =
          Clock_ns.with_timeout
            (Core.Time_ns.Span.of_sec 2.)
            (Serial.run
               (Serial.Client.with_ ~timeout:5. serial_client)
               (R.make ~meth:`GET ~path:("/x/serialdl/" ^ id)
                  ~response:(R.Json hits_jsont) ()))
        in
        Pipe.close_read d.body;
        return
          (match r with
          | `Result n -> Printf.sprintf "ok, server saw %d request(s)" n
          | `Timeout -> "error: blocked by the download"))
  in
  let* () =
    scase "client headers, with_auth" (fun () ->
        let c =
          Openapi_async.Client.make ~base_url ~timeout:5.
            ~headers:[ ("X-Client", "client") ]
            (R.Token "a")
        in
        let op = raw "/whoami" in
        let* a = Openapi_async.run c op in
        let* b =
          Openapi_async.run c (R.add_headers [ ("X-Client", "op") ] op)
        in
        let* d =
          Openapi_async.run
            (Openapi_async.Client.with_ ~headers:[ ("X-Client", "call") ] c)
            op
        in
        let* e =
          Openapi_async.run (Openapi_async.Client.with_auth c (R.Token "b")) op
        in
        return (Check_headers.client_headers [ a; b; d; e ]))
  in
  (* A credentials provider (as in check.ml). *)
  let fresh ?(meth = `GET) ?body suffix =
    R.make ~meth
      ~path:("/fresh/" ^ id ^ suffix)
      ?body ~response:(R.Json hits_jsont) ()
  in
  let with_provider ?log () =
    let p = Check_headers.provider () in
    let credentials ?rejected () =
      return (Check_headers.provide p ?rejected ())
    in
    ( p,
      Openapi_async.Client.make ~base_url ~timeout:5. ?log ~credentials
        (R.Headers []) )
  in
  let* () =
    scase "provider: 401, renewed" (fun () ->
        let logged = ref [] in
        let p, c =
          with_provider
            ~log:(fun e -> logged := Format.asprintf "%a" R.Log.pp e :: !logged)
            ()
        in
        let* n = Openapi_async.run c (fresh "") in
        return
          (Check_headers.renewed ~logged:!logged p
             (Printf.sprintf "ok, server saw %d request(s)" n)))
  in
  let* () =
    scase "provider: POST 401, sent again" (fun () ->
        let p, c = with_provider () in
        let body =
          R.Raw_body { content_type = "application/json"; data = "{}" }
        in
        let* n = Openapi_async.run c (fresh ~meth:`POST ~body "-post") in
        return
          (Check_headers.renewed p
             (Printf.sprintf "ok, server saw %d request(s)" n)))
  in
  let* () =
    scase "provider: 4 at once, 1 renewal" (fun () ->
        let p, c = with_provider () in
        let* l =
          Deferred.List.map ~how:`Parallel [ 1; 2; 3; 4 ] ~f:(fun _ ->
              Openapi_async.run c (fresh "-many"))
        in
        return
          (Check_headers.renewed p
             (Printf.sprintf "ok, %d answers" (List.length l))))
  in
  let* () =
    scase "provider, credentials:false" (fun () ->
        let c =
          Openapi_async.Client.make ~base_url ~timeout:5.
            ~credentials:(fun ?rejected:_ () ->
              return [ ("Authorization", "Bearer x") ])
            (R.Token "a")
        in
        Deferred.map
          ~f:(fun s -> "ok, " ^ s)
          (Openapi_async.run
             (Openapi_async.Client.with_ ~credentials:false c)
             (raw "/creds/no")))
  in
  let* () =
    scase "provider: upload 401, not sent again" (fun () ->
        let _, c = with_provider () in
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d bytes")
          (Openapi_async.upload c (chunks ~every:0. ~n:3)
             (fresh ~meth:`PUT "-up")))
  in
  let* () =
    scase "compressed body, run" (fun () ->
        let headers = ref [] in
        let on_response ~status:_ ~headers:h = headers := h in
        let* s =
          Openapi_async.run
            (Openapi_async.Client.with_ ~timeout:5. ~on_response
               (Openapi_async.Client.make ~base_url auth))
            (raw "/gzip/run")
        in
        return (Check_headers.decoded (String.length s) !headers))
  in
  let* () =
    scase "compressed body, download" (fun () ->
        let* d =
          Openapi_async.download
            (Openapi_async.Client.with_ ~timeout:5.
               ~headers:[ ("Accept-Encoding", "gzip") ]
               (Openapi_async.Client.make ~base_url auth))
            (raw "/gzip/download")
        in
        let* l = Pipe.to_list d.body in
        let* t = d.transfer in
        match t with
        | Ok () ->
            return (Check_headers.downloaded (String.concat "" l) d.headers)
        | Error e -> raise (R.Error e))
  in
  let* () =
    case "URL without a host" ~retry:Openapi_async.no_retry
      ~base_url:("http://:" ^ Check_headers.port base_url)
      "/x"
  in
  let* () =
    scase "6 unread downloads, then a request" (fun () ->
        let* _ds =
          Deferred.List.map ~how:`Parallel [ 1; 2; 3; 4; 5; 6 ] ~f:(fun _ ->
              Openapi_async.download
                (Openapi_async.Client.with_ ~timeout:5.
                   (Openapi_async.Client.make ~base_url auth))
                (raw "/big"))
        in
        let* () = sleep 0.5 in
        Deferred.map
          ~f:(Printf.sprintf "ok, server saw %d request(s)")
          (Openapi_async.run
             (Openapi_async.Client.with_ ~timeout:5.
                ~retry:Openapi_async.no_retry
                (Openapi_async.Client.make ~base_url auth))
             (R.make ~meth:`GET ~path:("/x/" ^ id) ~response:(R.Json hits_jsont)
                ())))
  in
  Deferred.unit

let () = Async_unix.Thread_safe.block_on_async_exn main
