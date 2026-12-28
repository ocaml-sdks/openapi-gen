module R = struct
  include Openapi_runtime
  include Openapi_runner
end

(* [from_env]'s [allow_http], over the environment's settings. *)
let with_allow_http allow_http (config : R.Config.t) =
  match allow_http with
  | None -> config
  | Some allow_http -> { config with allow_http }

module Make_driver (C : Httpc.Client.S) = struct
  module Io_base = struct
    include C.Io

    type 'a t = 'a C.io
  end

  let return = C.Io.return
  let ( let* ) = C.Io.bind
  let fail = C.Io.fail

  module Loop = R.Loop (Io_base)
  module Poller = R.Poll.Make (Io_base)
  module SR = R.Stream_reader (Io_base)

  type download = {
    status : int;
    headers : (string * string) list;
    next : unit -> string option C.io;
    close : unit -> unit;
  }

  type ('i, 'r) reader = { next : unit -> 'i option C.io; result : unit -> 'r }

  module type CALLS = sig
    type client

    val run : client -> 'a Openapi_runtime.op -> 'a C.io

    val poll :
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      client ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b C.io

    val stream_with :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit C.io) ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r C.io

    val with_stream :
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      client ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b C.io) ->
      'b C.io
  end

  module type PAGES = sig
    type client
    type ('r, 'i) page

    val fold_pages :
      client ->
      ('acc -> ('r, 'i) page -> 'acc C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io

    val fold_pages_until :
      client ->
      ('acc -> ('r, 'i) page -> [ `Continue of 'acc | `Stop of 'acc ] C.io) ->
      'acc ->
      ('r, 'i) page Openapi_runtime.op ->
      'acc C.io

    val all : client -> ('r, 'i) page Openapi_runtime.op -> 'i list C.io
  end

  module type S = sig
    exception Error of Openapi_runner.error

    type retry = Openapi_runner.Retry.t = {
      max_retries : int;
      initial_delay : float;
      max_delay : float;
      max_retry_after : float;
      rate_limit_delay : float option;
      max_elapsed : float option;
    }

    val default_retry : retry
    val no_retry : retry
    val now : unit -> float
    val sleep : C.t -> float -> unit C.io

    module Client : sig
      type t

      type credentials =
        ?rejected:(string * string) list -> unit -> (string * string) list C.io

      val make :
        ?base_url:string ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?allow_http:bool ->
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.auth ->
        t

      val from_env :
        ?getenv:(string -> string option) ->
        ?timeout:float ->
        ?retry:retry ->
        ?log:(Openapi_runner.Log.event -> unit) ->
        ?user_agent:string ->
        ?allow_http:bool ->
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        C.t ->
        t

      val of_config :
        ?pacing:Openapi_runner.Pacing.t ->
        ?cache:Openapi_runner.Cache.t ->
        ?headers:(string * string) list ->
        ?credentials:credentials ->
        C.t ->
        Openapi_runner.Config.t ->
        t

      val http : t -> C.t
      val config : t -> Openapi_runner.Config.t
      val with_auth : t -> Openapi_runner.auth -> t
      val with_credentials : t -> credentials -> t
      val with_base_url : t -> string option -> t
      val headers : t -> (string * string) list
      val foreign : t -> t

      val with_ :
        ?timeout:float ->
        ?retry:retry ->
        ?headers:(string * string) list ->
        ?follow_redirects:bool ->
        ?base_url:string ->
        ?credentials:bool ->
        ?on_response:(status:int -> headers:(string * string) list -> unit) ->
        ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
        ?verdict:
          (Openapi_runner.error ->
          Openapi_runner.Retry.verdict ->
          Openapi_runner.Retry.verdict) ->
        t ->
        t
    end

    include CALLS with type client := Client.t

    val exchange : Client.t -> 'a Openapi_runtime.op -> Openapi_runtime.raw C.io

    include
      PAGES
        with type client := Client.t
         and type ('r, 'i) page := 'i Openapi_runtime.page

    val items :
      Client.t ->
      'i Openapi_runtime.page Openapi_runtime.op ->
      unit ->
      'i option C.io

    type nonrec download = download = {
      status : int;
      headers : (string * string) list;
      next : unit -> string option C.io;
      close : unit -> unit;
    }

    val download :
      ?deadline:float -> Client.t -> 'a Openapi_runtime.op -> download C.io

    val upload :
      ?content_type:string ->
      ?length:int ->
      Client.t ->
      (unit -> string option C.io) ->
      'a Openapi_runtime.op ->
      'a C.io

    module Io : Openapi_runner.IO with type 'a t = 'a C.io

    module Runner :
      Openapi_runner.RUNNER with module Io = Io and type client = Client.t
  end

  (* The time of day, which the runner needs (rate-limit resets, HTTP
     dates), read once, then advanced by the driver's monotonic clock: a
     virtual runtime's in tests. *)
  let wall_now =
    let wall = Unix.gettimeofday () and mono = C.Io.now () in
    fun () -> wall +. (C.Io.now () -. mono)

  let no_on_retry ~attempt:_ ~delay:_ _ = ()

  type limiter = {
    pacing : R.Pacing.t;
    all : C.Io.Semaphore.t option;
    mutations : C.Io.Semaphore.t option;
    schedule : R.Pacing.schedule;
  }

  let make_limiter (pacing : R.Pacing.t) =
    {
      pacing;
      all = Option.map C.Io.Semaphore.create pacing.max_concurrent;
      mutations =
        Option.map C.Io.Semaphore.create pacing.max_concurrent_mutations;
      schedule = R.Pacing.schedule ();
    }

  let use_sem sem f =
    match sem with None -> f () | Some s -> C.Io.Semaphore.use s f

  (* A mutation waits for its own slot, then any request for its start
     and a slot. *)
  let pace http lim ~mutation f =
    let start () =
      let d =
        R.Pacing.reserve lim.pacing lim.schedule ~mutation ~now:(C.Io.now ())
      in
      if d > 0. then
        let* () = C.Io.sleep http d in
        use_sem lim.all f
      else use_sem lim.all f
    in
    if mutation then use_sem lim.mutations start else start ()

  (* httpc's error as the runner's: a limit of the request's that ran out
     is the attempt's [timeout], as with the other runners. The client's
     own [queue_timeout] and [connect_timeout] are not: they keep httpc's
     message. A request that httpc did not send, and that may be sent
     again, gives [Not_sent], and one that it cannot send at all
     [Unsendable]: their messages need not say so. *)
  let error_of ?timeout (e : Httpc.Client.error) =
    let unsent = Httpc.Client.is_retryable_unsent e in
    match (e.reason, timeout) with
    | `Timeout { limit; _ }, Some t
      when limit <> `Queue_timeout && limit <> `Connect_timeout -> (
        match R.Retry.timed_out t with
        | R.Transport m when unsent -> R.Not_sent m
        | error -> error)
    | _ when unsent ->
        R.Not_sent (Httpc.Client.error_to_string { e with sent = true })
    | _ when not e.sent ->
        R.Unsendable (Httpc.Client.error_to_string { e with sent = true })
    | _ -> R.Transport (Httpc.Client.error_to_string e)

  (* A request that httpc did not send, and will not send if asked again
     (a closed client, an invalid URL or request, an abort), is not
     retried: no other attempt could do better. *)
  let http_failure ?timeout (e : Httpc.Client.error) =
    let verdict =
      if Httpc.Client.is_retryable_unsent e then R.Retry.not_sent
      else if not e.sent then R.Retry.Fail
      else R.Retry.transport
    in
    Loop.Failed (error_of ?timeout e, verdict)

  let report log event = match log with Some f -> f (event ()) | None -> ()

  let with_content_type headers content_type =
    List.filter
      (fun (k, _) -> String.lowercase_ascii k <> "content-type")
      headers
    @ [ ("Content-Type", content_type) ]

  let is_event_stream headers =
    match Navette_kit.Headers.get headers "content-type" with
    | None -> false
    | Some v -> (
        match Navette_kit.Media_type.parse v with
        | Some mt -> Navette_kit.Media_type.is_event_stream mt
        | None -> false)

  let deadline_left = function
    | None -> None
    | Some d -> (
        match Float.max 0. (R.Deadline.at d -. wall_now ()) with
        | left when left < 1e9 -> Some left
        | _ -> None (* httpc takes it for a date *))

  let sent_headers (r : R.http_request) =
    Navette_kit.Headers.remove r.headers "connection"

  let string_body (r : R.http_request) : C.body =
    match r.body with None -> Empty | Some s -> String s

  let read_body_for_status (resp : C.response) =
    if resp.status >= 200 && resp.status < 300 then C.Body.to_string resp.body
    else
      C.Io.map (Result.map fst)
        (C.Body.to_string_prefix ~max:R.max_error_body resp.body)

  (* httpc's limits, which are off unless given: the runner times each
     attempt itself, as a whole ([deadline]) or by its progress, and the
     wait for a connection ([start_timeout]). *)
  let send_req http ?timeout ?(response_timeout = infinity)
      ?(read_timeout = infinity) ?total_timeout ~idempotent ~decompress
      (request : R.http_request) =
    C.send http ?start_timeout:timeout ?attempt_timeout:timeout
      ~response_timeout ~read_timeout ?total_timeout ~idempotent ~decompress
      ~headers:(sent_headers request) ~body:(string_body request)
      (Httpc.Client.meth_of_string request.meth)
      request.url

  let with_resp http ?start_timeout ?(response_timeout = infinity)
      ?(read_timeout = infinity) ?total_timeout ~idempotent ~decompress
      (request : R.http_request) body f =
    C.with_response http ?start_timeout ?total_timeout ~response_timeout
      ~read_timeout ~idempotent ~decompress ~headers:(sent_headers request)
      ~body
      (Httpc.Client.meth_of_string request.meth)
      request.url f

  let read_error_outcome ?timeout ~rules ~response op (resp : C.response) =
    let* pref = C.Body.to_string_prefix ~max:R.max_error_body resp.body in
    match pref with
    | Error e -> return (http_failure ?timeout e)
    | Ok (err_body, _) -> (
        response ~status:resp.status ~headers:resp.headers ~body:(Some err_body);
        match
          R.Retry.decode ~rules ~now:(wall_now ()) ~headers:resp.headers op
            ~status:resp.status err_body
        with
        | `Ok _ ->
            return
              (Loop.Failed
                 ( R.Unexpected
                     {
                       status = resp.status;
                       reason = Printf.sprintf "HTTP %d" resp.status;
                       body = err_body;
                     },
                   R.Retry.Fail ))
        | `Error (e, v) -> return (Loop.Failed (e, v)))

  let need_base_url base_url op =
    match R.request_base_url ?override:base_url ~default:None op with
    | Some u -> u
    | None -> invalid_arg "Openapi_navette: no base URL (pass ~base_url)"

  let prepare ?(headers = []) ~rules ?idempotent ~base_url ~agent ?user_agent
      ~auth op =
    try
      let op = R.add_headers headers op in
      return
        (R.Retry.prepare ~rules ?idempotent op
           (R.to_http
              ~base_url:(need_base_url base_url op)
              ~agent ?user_agent ~auth op))
    with e -> fail e

  let keep headers = List.map fst (Option.value headers ~default:[])

  module Make (A : R.API) : S = struct
    exception Error = R.Error

    type retry = R.Retry.t = {
      max_retries : int;
      initial_delay : float;
      max_delay : float;
      max_retry_after : float;
      rate_limit_delay : float option;
      max_elapsed : float option;
    }

    let default_retry = R.Retry.default
    let no_retry = R.Retry.none
    let now = wall_now
    let sleep = C.Io.sleep
    let agent = A.user_agent
    let rules = A.retry_rules
    let redact log = R.Log.redacting A.log_redact log

    let api_op (op : _ R.op) =
      match op.base_url with
      | Some _ -> op
      | None -> { op with base_url = A.base_url }

    let auth_of auth = R.with_headers A.headers auth

    type nonrec download = download = {
      status : int;
      headers : (string * string) list;
      next : unit -> string option C.io;
      close : unit -> unit;
    }

    module Io = Io_base

    module Client = struct
      type credentials =
        ?rejected:(string * string) list -> unit -> (string * string) list C.io

      type t = {
        http : C.t;
        config : R.Config.t;
        limiter : limiter;
        cache : R.Cache.t option;
        headers : (string * string) list;
        provider : credentials option;
        call : R.Call.t;
      }

      let client_headers =
        List.filter (fun (k, _) ->
            not
              (List.mem (String.lowercase_ascii k)
                 [ "content-type"; "user-agent" ]))

      let guard (f : credentials) : credentials =
       fun ?rejected () -> try f ?rejected () with e -> fail e

      let of_config ?pacing ?cache ?(headers = []) ?credentials http config =
        {
          http;
          config;
          limiter = make_limiter (Option.value pacing ~default:A.pacing);
          cache;
          headers = client_headers headers;
          provider = Option.map guard credentials;
          call = R.Call.default;
        }

      let make ?base_url ?timeout ?retry ?log ?user_agent ?allow_http ?pacing
          ?cache ?headers ?credentials http auth =
        of_config ?pacing ?cache ?headers ?credentials http
          (R.Config.make ?base_url
             ~timeout:(Option.value timeout ~default:A.timeout)
             ?retry ?log:(A.log log) ?user_agent ?allow_http auth)

      let from_env ?getenv ?timeout ?retry ?log ?user_agent ?allow_http ?pacing
          ?cache ?headers http =
        of_config ?pacing ?cache ?headers http
          (with_allow_http allow_http
             (A.config_from_env ?getenv
                ~timeout:(Option.value timeout ~default:A.timeout)
                ?retry ?log ?user_agent ()))

      let http c = c.http
      let config c = c.config

      let with_auth c auth =
        { c with config = { c.config with auth }; provider = None }

      let with_credentials c f = { c with provider = Some (guard f) }

      let with_base_url c base_url =
        { c with config = { c.config with base_url } }

      let headers c = c.headers

      let with_ ?timeout ?retry ?headers ?follow_redirects ?base_url
          ?credentials ?on_response ?on_retry ?verdict c =
        {
          c with
          config =
            {
              c.config with
              timeout = Option.value timeout ~default:c.config.timeout;
              retry = Option.value retry ~default:c.config.retry;
              base_url =
                (match base_url with
                | Some _ -> base_url
                | None -> c.config.base_url);
            };
          call =
            R.Call.derive ?headers ?follow_redirects ?credentials ?on_response
              ?on_retry ?verdict c.call;
        }

      (* A URL outside the API: see the interface. *)
      let foreign c =
        with_ ~credentials:false ~follow_redirects:false (with_base_url c None)

      let client_op c op = api_op (R.add_headers c.headers op)

      let auth c =
        auth_of (if c.call.credentials then c.config.auth else R.Headers [])

      let provider c = if c.call.credentials then c.provider else None
    end

    let run_loop (c : Client.t) ?cache ?retry ~follow op once =
      let headers = R.Call.headers c.call in
      let auth = Client.auth c in
      let* request, idempotent =
        prepare ?headers ~rules ~base_url:c.config.base_url ~agent
          ?user_agent:c.config.user_agent ~auth op
      in
      Loop.run ?cache ?on_response:c.call.on_response
        ?provider:(Client.provider c) ~keep:(keep headers) ?mutation:op.mutation
        ~log:(redact c.config.log)
        ~retry:(Option.value retry ~default:c.config.retry) ~rules ~idempotent
        ~on_retry:(Option.value c.call.on_retry ~default:no_on_retry)
        ?verdict:c.call.verdict ~allow_http:c.config.allow_http ~follow
        ~credentials:(R.Redirect.credentials auth)
        ~now:wall_now ~sleep:(C.Io.sleep c.http) ~pace:(pace c.http c.limiter)
        request (fun ~attempt ~time_left ~response ~received ~redirect req ->
          once ~idempotent ~attempt ~time_left ~response ~received ~redirect req)

    let run (c : Client.t) op =
      let op = Client.client_op c op in
      let follow =
        Option.value c.call.follow_redirects ~default:(R.Redirect.follows op)
      in
      run_loop c ?cache:c.cache ~follow op
        (fun
          ~idempotent
          ~attempt:_
          ~time_left
          ~response
          ~received
          ~redirect
          request
        ->
          let timeout = R.Retry.cut c.config.timeout time_left in
          let* res =
            with_resp c.http ~total_timeout:timeout ~idempotent ~decompress:true
              request (string_body request) (fun resp ->
                match redirect ~status:resp.status ~headers:resp.headers with
                | Some next ->
                    (* Reported, as the other runners do, without its
                       body, which is not read. *)
                    response ~status:resp.status ~headers:resp.headers
                      ~body:None;
                    return (Ok (`Redirect (resp.status, next)))
                | None ->
                    let* b = read_body_for_status resp in
                    return
                      (Result.map
                         (fun body -> `Body (resp.status, resp.headers, body))
                         b))
          in
          match res with
          | Error e -> return (http_failure ~timeout e)
          | Ok (`Redirect (status, next)) ->
              return (Loop.Redirect (status, next))
          | Ok (`Body (status, headers, body)) -> (
              let status, headers, body = received ~status ~headers body in
              match
                R.Retry.decode ~rules ~now:(wall_now ()) ~headers op ~status
                  body
              with
              | `Ok v -> return (Loop.Done v)
              | `Error (e, v) -> return (Loop.Failed (e, v))))

    let exchange (c : Client.t) op =
      let op = Client.client_op c op in
      let follow = Option.value c.call.follow_redirects ~default:false in
      run_loop c ~follow op
        (fun
          ~idempotent
          ~attempt:_
          ~time_left
          ~response
          ~received:_
          ~redirect
          request
        ->
          let timeout = R.Retry.cut c.config.timeout time_left in
          let* res =
            with_resp c.http ~total_timeout:timeout ~idempotent
              ~decompress:false request (string_body request) (fun resp ->
                match redirect ~status:resp.status ~headers:resp.headers with
                | Some next ->
                    response ~status:resp.status ~headers:resp.headers
                      ~body:None;
                    return (Ok (`Redirect (resp.status, next)))
                | None ->
                    let* b = C.Body.to_string resp.body in
                    return
                      (Result.map
                         (fun body -> `Body (resp.status, resp.headers, body))
                         b))
          in
          match res with
          | Error e -> return (http_failure ~timeout e)
          | Ok (`Redirect (status, next)) ->
              return (Loop.Redirect (status, next))
          | Ok (`Body (status, headers, body)) ->
              response ~status ~headers ~body:(Some body);
              let headers =
                List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers
              in
              return (Loop.Done { R.status; headers; body }))

    let poll ?deadline ?min_timeout ?backoff ?first (c : Client.t) ready op =
      let op = Client.client_op c op in
      Poller.poll ~sleep:(C.Io.sleep c.http) ~now:wall_now ?deadline
        ?min_timeout ?backoff ?first ~path:op.path
        ~send:(fun ~timeout ~retry ->
          run
            (Client.with_ ~timeout:(timeout c.config.timeout)
               ~retry:(retry c.config.retry) c)
            op)
        ready

    let fold_pages_until (c : Client.t) f acc op =
      let rec go sent acc op =
        let* page = run c op in
        let* next = f acc page in
        match next with
        | `Stop acc -> return acc
        | `Continue acc -> (
            match R.follow_page sent op page with
            | None -> return acc
            | Some (op', sent') -> go sent' acc op')
      in
      go (R.first_page op) acc op

    let fold_pages c f acc op =
      fold_pages_until c
        (fun acc page -> C.Io.map (fun acc -> `Continue acc) (f acc page))
        acc op

    let all c op =
      C.Io.map List.rev
        (fold_pages c
           (fun acc page -> return (List.rev_append page.R.items acc))
           [] op)

    let items (c : Client.t) op =
      let pending = ref [] and next_page = ref (Some (R.first_page op, op)) in
      let rec next () =
        match !pending with
        | x :: rest ->
            pending := rest;
            return (Some x)
        | [] -> (
            match !next_page with
            | None -> return None
            | Some (sent, op) ->
                let* page = run c op in
                next_page :=
                  Option.map
                    (fun (op, sent) -> (sent, op))
                    (R.follow_page sent op page);
                pending := page.R.items;
                next ())
      in
      next

    let download ?deadline (c : Client.t) op =
      let op = Client.client_op c op in
      let dl = R.Deadline.make ~now:(wall_now ()) ~path:op.path deadline in
      let retry = R.Deadline.retry dl c.config.retry in
      let follow = Option.value c.call.follow_redirects ~default:true in
      C.Io.catch
        (fun () ->
          run_loop c ~retry ~follow op
            (fun
              ~idempotent
              ~attempt:_
              ~time_left
              ~response
              ~received:_
              ~redirect
              request
            ->
              let timeout = R.Retry.cut c.config.timeout time_left in
              let* res =
                send_req c.http ~timeout ~response_timeout:timeout
                  ~read_timeout:timeout ?total_timeout:(deadline_left dl)
                  ~idempotent ~decompress:false request
              in
              match res with
              | Error e -> return (http_failure ~timeout e)
              | Ok resp -> (
                  match redirect ~status:resp.status ~headers:resp.headers with
                  | Some next ->
                      C.Body.abort resp.body;
                      response ~status:resp.status ~headers:resp.headers
                        ~body:None;
                      return (Loop.Redirect (resp.status, next))
                  | None when resp.status >= 200 && resp.status < 300 ->
                      response ~status:resp.status ~headers:resp.headers
                        ~body:None;
                      (* Download counts pauses between reads (including unread). *)
                      C.Body.set_idle_timeout resp.body timeout;
                      let closed = ref false in
                      let close () =
                        closed := true;
                        C.Body.abort resp.body
                      in
                      let next () =
                        if !closed then
                          fail (Error (R.Transport "download closed"))
                        else
                          let* ch = C.Body.next resp.body in
                          match ch with
                          | Ok (Some _ as v) -> return v
                          | Error _ when !closed ->
                              fail (Error (R.Transport "download closed"))
                          | Ok None ->
                              if !closed then
                                fail (Error (R.Transport "download closed"))
                              else return None
                          | Error e ->
                              fail
                                (Error
                                   (R.Deadline.failed dl ~now:(wall_now ())
                                      (error_of ~timeout e)))
                      in
                      return
                        (Loop.Done
                           {
                             status = resp.status;
                             headers = resp.headers;
                             next;
                             close;
                           })
                  | None -> read_error_outcome ~timeout ~rules ~response op resp
                  )))
        (function
          | Error e -> fail (Error (R.Deadline.failed dl ~now:(wall_now ()) e))
          | e -> fail e)

    (* As openapi-lwt's: paced, the provider's headers asked for once the
       pacing allows the request, logged, and never sent again, since its
       body is a stream. Its timeout is for the time without progress: the
       body is sent for as long as it progresses, then the response must
       come within [timeout]. *)
    let upload ?content_type ?length (c : Client.t) next_chunk op =
      let op = Client.client_op c op in
      let headers = Option.value (R.Call.headers c.call) ~default:[] in
      let log = redact c.config.log and timeout = c.config.timeout in
      (* Not through the loop: its own events, without the bodies of an
         operation whose bodies hold secrets. *)
      let log = if op.secret then R.Log.without_bodies log else log in
      let* request =
        try
          (* The call's headers, but its [content_type] wins. *)
          let op = R.add_headers headers op in
          let content_type = R.upload_content_type ?content_type op in
          R.check_upload_length length;
          let request =
            R.to_http
              ~base_url:(need_base_url c.config.base_url op)
              ~agent ?user_agent:c.config.user_agent ~auth:(Client.auth c)
              { (op : _ R.op) with body = None }
          in
          return
            {
              request with
              headers = with_content_type request.headers content_type;
            }
        with e -> fail e
      in
      let meth = request.meth and url = request.url in
      match R.cleartext_refusal ~allow_http:c.config.allow_http url with
      | Some error ->
          report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
          fail (R.Error error)
      | None ->
          pace c.http c.limiter
            ~mutation:
              (Option.value op.mutation ~default:(R.Pacing.mutating meth))
            (fun () ->
              let* request =
                match Client.provider c with
                | None -> return request
                | Some f -> (
                    let* provided = f () in
                    try
                      return
                        (R.add_credentials ~keep:(List.map fst headers) provided
                           request)
                    with e -> fail e)
              in
              report log (fun () ->
                  R.Log.Request { meth; url; attempt = 1; body = None });
              let started = wall_now () in
              let failed error =
                report log (fun () ->
                    R.Log.Failure { meth; url; attempt = 1; error });
                fail (Error error)
              in
              let body =
                C.stream ?length:(Option.map Int64.of_int length) next_chunk
              in
              let* res =
                with_resp c.http ~start_timeout:timeout
                  ~response_timeout:timeout ~read_timeout:timeout
                  ~idempotent:false ~decompress:false request body (fun resp ->
                    let* b = read_body_for_status resp in
                    return
                      (Result.map
                         (fun body -> `Body (resp.status, resp.headers, body))
                         b))
              in
              match res with
              | Error e -> failed (error_of ~timeout e)
              | Ok (`Body (status, headers, body)) -> (
                  report log (fun () ->
                      R.Log.Response
                        {
                          meth;
                          url;
                          attempt = 1;
                          status;
                          duration = wall_now () -. started;
                          headers = R.rate_limit_headers headers;
                          cached = false;
                          body = Some body;
                        });
                  Option.iter (fun f -> f ~status ~headers) c.call.on_response;
                  match
                    R.Retry.decode ~rules ~now:(wall_now ()) ~headers op ~status
                      body
                  with
                  | `Ok v -> return v
                  | `Error (e, _) -> failed e))

    let with_stream_dl ~dl ?(count_pauses = false) ?whole (c : Client.t)
        make_decoder op f =
      let retry = R.Deadline.retry dl c.config.retry in
      let follow = Option.value c.call.follow_redirects ~default:true in
      let before () =
        match dl with
        | Some d when R.Deadline.passed dl ~now:(wall_now ()) ->
            Some (Error (R.Deadline.error d ~now:(wall_now ())))
        | _ -> None
      in
      C.Io.catch
        (fun () ->
          let* sr, close_body =
            run_loop c ~retry ~follow op
              (fun
                ~idempotent
                ~attempt:_
                ~time_left
                ~response
                ~received:_
                ~redirect
                request
              ->
                let timeout = R.Retry.cut c.config.timeout time_left in
                let* res =
                  send_req c.http ~timeout ~response_timeout:timeout
                    ~read_timeout:timeout ?total_timeout:(deadline_left dl)
                    ~idempotent ~decompress:false request
                in
                match res with
                | Error e -> return (http_failure ~timeout e)
                | Ok resp -> (
                    match
                      redirect ~status:resp.status ~headers:resp.headers
                    with
                    | Some next ->
                        C.Body.abort resp.body;
                        response ~status:resp.status ~headers:resp.headers
                          ~body:None;
                        return (Loop.Redirect (resp.status, next))
                    | None when resp.status >= 200 && resp.status < 300 -> (
                        match whole with
                        | Some to_r when not (is_event_stream resp.headers) -> (
                            let* b = C.Body.to_string resp.body in
                            match b with
                            | Error e -> return (http_failure ~timeout e)
                            | Ok body -> (
                                response ~status:resp.status
                                  ~headers:resp.headers ~body:(Some body);
                                match
                                  R.Retry.decode ~rules ~now:(wall_now ())
                                    ~headers:resp.headers op ~status:resp.status
                                    body
                                with
                                | `Ok v ->
                                    return
                                      (Loop.Done
                                         (SR.of_result ~before (to_r v), ignore))
                                | `Error (e, v) -> return (Loop.Failed (e, v))))
                        | _ ->
                            response ~status:resp.status ~headers:resp.headers
                              ~body:None;
                            if count_pauses then
                              C.Body.set_idle_timeout resp.body timeout;
                            let close () = C.Body.abort resp.body in
                            let read () =
                              let* ch = C.Body.next resp.body in
                              match ch with
                              | Ok v -> return v
                              | Error e ->
                                  fail
                                    (Error
                                       (R.Deadline.failed dl ~now:(wall_now ())
                                          (error_of ~timeout e)))
                            in
                            let sr =
                              SR.make ~before
                                ~on_fail:(fun e ->
                                  close ();
                                  e)
                                ~read (make_decoder ())
                            in
                            return
                              (Loop.Continue
                                 (fun () ->
                                   C.Io.catch
                                     (fun () ->
                                       let* () = SR.first sr in
                                       return (Loop.Done (sr, close)))
                                     (fun e ->
                                       close ();
                                       match e with
                                       | Error err ->
                                           return
                                             (Loop.Failed (err, R.Retry.Fail))
                                       | e -> fail e))))
                    | None ->
                        read_error_outcome ~timeout ~rules ~response op resp))
          in
          let r =
            {
              next = (fun () -> SR.next sr);
              result =
                (fun () ->
                  match SR.result sr with
                  | Some v -> v
                  | None ->
                      invalid_arg
                        "Openapi_navette.reader.result: stream not finished");
            }
          in
          C.Io.protect
            (fun () -> f r)
            ~finally:(fun () ->
              SR.close sr;
              close_body ()))
        (function
          | Error e -> fail (Error (R.Deadline.failed dl ~now:(wall_now ()) e))
          | e -> fail e)

    let with_stream ?deadline ?count_pauses ?whole (c : Client.t) make_decoder
        op f =
      let op = Client.client_op c op in
      let dl = R.Deadline.make ~now:(wall_now ()) ~path:op.path deadline in
      with_stream_dl ~dl ?count_pauses ?whole c make_decoder op f

    let stream_with ?deadline ?count_pauses ?on_item ?whole (c : Client.t)
        make_decoder op =
      let op = Client.client_op c op in
      let dl = R.Deadline.make ~now:(wall_now ()) ~path:op.path deadline in
      let run_item cb x =
        match dl with
        | None -> cb x
        | Some d -> (
            let rem = Float.max 0. (R.Deadline.at d -. wall_now ()) in
            let* res = C.Io.with_timeout c.http rem (fun () -> cb x) in
            match res with
            | `Ok () -> return ()
            | `Timeout -> fail (Error (R.Deadline.error d ~now:(wall_now ()))))
      in
      with_stream_dl ~dl ?count_pauses ?whole c make_decoder op (fun r ->
          let rec loop () =
            let* item = r.next () in
            match item with
            | None -> return (r.result ())
            | Some x -> (
                match on_item with
                | None -> loop ()
                | Some cb ->
                    let* () = run_item cb x in
                    loop ())
          in
          loop ())

    module Runner :
      Openapi_runner.RUNNER with module Io = Io and type client = Client.t =
    struct
      module Io = Io

      type client = Client.t

      let run c op =
        C.Io.catch
          (fun () -> C.Io.map Result.ok (run c op))
          (function Error e -> return (Stdlib.Error e) | e -> fail e)

      let with_ ?timeout ?retry ?headers ?follow_redirects ?base_url
          ?on_response c =
        Client.with_ ?timeout ?retry ?headers ?follow_redirects ?base_url
          ?on_response c

      let now = now
      let sleep c d = sleep (Client.http c) d
    end
  end

  include (Make (R.Default_api) : S with type download := download)
end
