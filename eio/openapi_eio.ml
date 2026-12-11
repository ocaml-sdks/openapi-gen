module R = struct
  include Openapi_runtime
  include Openapi_runner
end

type t = {
  net : [ `Generic ] Eio.Net.ty Eio.Resource.t;
  clock : float Eio.Time.clock_ty Eio.Resource.t;
  tls : Tls.Config.client;
}

let rng_mutex = Mutex.create ()

let seed_rng () =
  Mutex.lock rng_mutex;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock rng_mutex)
    (fun () ->
      (* Mirage_crypto_rng.generate raises when no generator is set. *)
      match Mirage_crypto_rng.generate 1 with
      | _ -> ()
      | exception _ -> Mirage_crypto_rng_unix.use_default ())

(* The host name is required: without it, TLS would not check the name in
   the certificate. *)
let tls_wrap tls uri raw =
  let host =
    match
      Option.map
        (fun h -> Result.bind (Domain_name.of_string h) Domain_name.host)
        (Uri.host uri)
    with
    | Some (Ok h) -> h
    | Some (Error _) | None ->
        failwith
          ("TLS: not a host name: " ^ Option.value ~default:"" (Uri.host uri))
  in
  Tls_eio.client_of_flow tls ~host raw

let make ?authenticator ~net ~clock () =
  seed_rng ();
  let authenticator =
    match authenticator with
    | Some a -> a
    | None -> (
        match Ca_certs.authenticator () with
        | Ok a -> a
        | Error (`Msg m) ->
            invalid_arg ("Openapi_eio.make: no CA certificates: " ^ m))
  in
  let tls =
    match Tls.Config.client ~authenticator () with
    | Ok c -> c
    | Error (`Msg m) -> invalid_arg ("Openapi_eio.make: " ^ m)
  in
  let net = (net :> [ `Generic ] Eio.Net.ty Eio.Resource.t) in
  { net; clock :> float Eio.Time.clock_ty Eio.Resource.t; tls }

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

(* Exception messages on one line (Eio's span several). *)
let message e =
  let s = match e with Failure m -> m | e -> Printexc.to_string e in
  String.concat " "
    (List.filter (( <> ) "")
       (List.map String.trim (String.split_on_char '\n' s)))

(* [f ()] within [timeout] seconds; failures as [R.error]. *)
let attempt t ~timeout f =
  match
    Eio.Time.with_timeout t.clock (Float.max 0. timeout) (fun () ->
        try Ok (f ()) with
        | Eio.Cancel.Cancelled _ as e -> raise e
        | R.Error e -> Error (`Error e)
        | e -> Error (`Error (R.Transport (message e))))
  with
  | Ok v -> Ok v
  | Error `Timeout -> Error (R.Retry.timed_out timeout)
  | Error (`Error e) -> Error e

(* [f ()], failures as [R.error] (no timeout of its own). *)
let guarded f =
  try Ok (f ()) with
  | Eio.Cancel.Cancelled _ as e -> raise e
  | R.Error e -> Error e
  | e -> Error (R.Transport (message e))

let resp_status resp = Cohttp.Code.code_of_status (Http.Response.status resp)
let resp_headers resp = Http.Header.to_list (Http.Response.headers resp)

(* The first [max] bytes of [source], the rest left unread. *)
let read_prefix ~max source =
  let buf = Buffer.create 1024 and chunk = Cstruct.create 65536 in
  let rec loop () =
    if Buffer.length buf < max then
      match Eio.Flow.single_read source chunk with
      | n ->
          Buffer.add_string buf
            (Cstruct.to_string ~len:(Int.min n (max - Buffer.length buf)) chunk);
          loop ()
      | exception End_of_file -> ()
  in
  loop ();
  Buffer.contents buf

(* The headers framing a request body, set here: given only a
   Content-Range (a ranged upload), the http library takes it for the
   body's length and sends no Content-Length. [length]: [Some n] for a
   body of [n] bytes, [None] for a chunked one. *)
let framing_headers ~length headers =
  let headers =
    List.filter
      (fun (k, _) ->
        let k = String.lowercase_ascii k in
        k <> "content-length" && k <> "transfer-encoding")
      headers
  in
  headers
  @ [
      (match length with
      | Some n -> ("Content-Length", string_of_int n)
      | None -> ("Transfer-Encoding", "chunked"));
    ]

let report log event = match log with Some f -> f (event ()) | None -> ()

(* The base URL: given, or the API's (see Make). *)
let need_base_url base_url op =
  match R.request_base_url ?override:base_url ~default:None op with
  | Some u -> u
  | None -> invalid_arg "Openapi_eio: no base URL (pass ~base_url)"

let response log ~meth ~url ~attempt ~duration ~status ~headers ~body =
  report log (fun () ->
      R.Log.Response
        {
          meth;
          url;
          attempt;
          status;
          duration;
          headers = R.rate_limit_headers headers;
          cached = false;
          body;
        })

(* An operation's request, as sent at every attempt (with its idempotency
   key), and whether it is idempotent. *)
let prepare ?(headers = []) ~rules ?idempotent ~base_url ~agent ?user_agent
    ~auth op =
  let op = R.add_headers headers op in
  R.Retry.prepare ~rules ?idempotent op
    (R.to_http
       ~base_url:(need_base_url base_url op)
       ~agent ?user_agent ~auth op)

module L = R.Loop (struct
  type 'a t = 'a

  let return x = x
  let bind x f = f x
  let fail e = raise e
end)

(* Pacing (Openapi_runner.Pacing), with Eio's semaphores. *)
type limiter = {
  pacing : R.Pacing.t;
  all : Eio.Semaphore.t option;
  mutations : Eio.Semaphore.t option;
  schedule : R.Pacing.schedule;
}

let make_limiter (pacing : R.Pacing.t) =
  {
    pacing;
    all = Option.map Eio.Semaphore.make pacing.max_concurrent;
    mutations = Option.map Eio.Semaphore.make pacing.max_concurrent_mutations;
    schedule = R.Pacing.schedule ();
  }

(* [pace t lim ~mutation f]: [f release] once [lim] allows a request: a
   mutation waits for its own slot and its start, then any request for a
   slot. The slots are given back when [f] ends, or before with
   [release ()]. *)
let pace t lim ~mutation f =
  let held = ref [] in
  let release () =
    List.iter Eio.Semaphore.release !held;
    held := []
  in
  let acquire = function
    | None -> ()
    | Some s ->
        Eio.Semaphore.acquire s;
        held := s :: !held
  in
  Fun.protect ~finally:release (fun () ->
      if mutation then begin
        acquire lim.mutations;
        let d =
          R.Pacing.reserve lim.pacing lim.schedule ~now:(Eio.Time.now t.clock)
        in
        if d > 0. then Eio.Time.sleep t.clock d
      end;
      acquire lim.all;
      f release)

(* An attempt on a switch of its own, finished before the next one
   (closing its connection). A failure of the switch itself (e.g. of
   cohttp-eio's request writer, a fiber on [sw]) is a transport error,
   retried unless [committed ()] (once the caller has the response).
   [`Raise] re-raises an exception of the caller's code. *)
let on_switch ?(committed = fun () -> false) once ~attempt:_ ~time_left
    ~response ~received ~redirect request =
  let r =
    try
      Eio.Switch.run (fun sw ->
          once ~sw ~time_left ~response ~received ~redirect request)
    with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | R.Error _ as e -> raise e
    (* I/O and TLS errors (the exchange is already guarded: these come
       from the switch's teardown); other exceptions (from a logger, say)
       escape, as with the other runners. *)
    | ( Eio.Io _ | End_of_file | Unix.Unix_error _ | Tls_eio.Tls_alert _
      | Tls_eio.Tls_failure _ ) as e
      when committed () ->
        `Outcome (L.Failed (R.Transport (message e), R.Retry.Fail))
    | ( Eio.Io _ | End_of_file | Unix.Unix_error _ | Tls_eio.Tls_alert _
      | Tls_eio.Tls_failure _ ) as e ->
        `Outcome (L.Failed (R.Transport (message e), R.Retry.transport))
  in
  match r with
  | `Outcome o -> o
  | `Raise (e, bt) -> Printexc.raise_with_backtrace e bt

(* A client's credentials provider. *)
type credentials =
  ?rejected:(string * string) list -> unit -> (string * string) list

(* Whether an upload is a mutation, for pacing: as its operation says,
   else by its method. *)
let upload_mutation (op : _ R.op) meth =
  match op.mutation with Some m -> m | None -> R.Pacing.mutating meth

(* The names of a call's headers, which a credentials provider's do not
   replace. *)
let keep headers = List.map fst (Option.value headers ~default:[])

(* The retry and redirect loop (Openapi_runner.Loop). [paced] gets the
   function that gives back an attempt's pacing slots (see [pace]). *)
let loop ?mutation ?committed ?(paced = ignore) ?cache ?on_response ?provider
    ?headers t ~log ~retry ~rules ~idempotent ~on_retry ?verdict ~follow ~auth
    ~limiter request once =
  L.run ?cache ?on_response ?provider ~keep:(keep headers) ?mutation ~log ~retry
    ~rules ~idempotent ~on_retry ?verdict ~follow
    ~credentials:(R.Redirect.credentials auth)
    ~now:(fun () -> Eio.Time.now t.clock)
    ~sleep:(Eio.Time.sleep t.clock)
    ~pace:(fun ~mutation f ->
      pace t limiter ~mutation (fun release ->
          paced release;
          f ()))
    request
    (on_switch ?committed once)

(* A source calling [touch] when a read starts and when it ends: progress,
   for the idle timeout. *)
module Touching_source = struct
  type t = { src : Eio.Flow.source_ty Eio.Resource.t; touch : unit -> unit }

  let read_methods = []

  let single_read t buf =
    t.touch ();
    Fun.protect ~finally:t.touch (fun () -> Eio.Flow.single_read t.src buf)
end

let touching_source =
  let ops = Eio.Flow.Pi.source (module Touching_source) in
  fun ~touch src ->
    (Eio.Resource.T ({ Touching_source.src; touch }, ops)
      :> Eio.Flow.source_ty Eio.Resource.t)

(* [with_idle t ~idle f]: [f touch], cancelled with a timeout error once
   [touch] has not been called for [idle] seconds (an idle timeout), or
   with the deadline's error once [deadline] passes. With [reading], the
   idle time counts only while a read waits: [reading ()] is when the
   read waiting started, or [None]. *)
let with_idle t ~idle ?deadline ?reading f =
  let last = ref (Eio.Time.now t.clock) in
  let touch () = last := Eio.Time.now t.clock in
  let until =
    match deadline with Some d -> R.Deadline.at d | None -> infinity
  in
  Eio.Fiber.first
    (fun () -> f touch)
    (fun () ->
      let rec loop () =
        let now = Eio.Time.now t.clock in
        (match reading with
        | None -> ()
        | Some r -> (
            match r () with
            | None -> last := now
            | Some started -> last := Float.max !last started));
        let remaining = Float.min (idle -. (now -. !last)) (until -. now) in
        if remaining <= 0. then
          raise
            (R.Error
               (match deadline with
               | Some d when R.Deadline.passed deadline ~now ->
                   R.Deadline.error d ~now
               | _ -> R.Retry.timed_out idle))
        else (
          Eio.Time.sleep t.clock remaining;
          loop ())
      in
      loop ())

(* Uploads write the request themselves: cohttp-eio's client only sends a
   Content-Length for string bodies. *)
(* The request target of an absolute URL, exactly as built (its path and
   query): not Uri's re-serialisation, which decodes escapes ("%41",
   "%2B", "%3A", ...) and so names another resource. Without the
   fragment, which is not sent, even when it holds a '/'. *)
let target url =
  let after_scheme =
    match String.index_opt url ':' with
    | Some i when i + 2 < String.length url && String.sub url i 3 = "://" ->
        i + 3
    | _ -> 0
  in
  let n = String.length url in
  let rec first i =
    if i >= n || url.[i] = '/' || url.[i] = '?' || url.[i] = '#' then i
    else first (i + 1)
  in
  let start = first after_scheme in
  let rest = String.sub url start (n - start) in
  let rest =
    match String.index_opt rest '#' with
    | Some f -> String.sub rest 0 f
    | None -> rest
  in
  if rest = "" then "/" else if rest.[0] = '?' then "/" ^ rest else rest

let with_target url (req : Cohttp.Request.t) =
  { req with Http.Request.resource = target url }

(* cohttp-eio's IO, without its logging: [Cohttp_eio.Private.IO] logs
   every line written and read at [Logs] debug level (the source
   "cohttp.eio.io"), credentials and response bodies included, past this
   library's redaction; a reporter that ships logs through this backend
   would also feed on its own requests. *)
module Quiet_io = struct
  type 'a t = 'a

  let ( >>= ) v f = f v
  let return v = v

  type ic = Eio.Buf_read.t
  type oc = Eio.Buf_write.t
  type conn = Eio.Switch.t * Eio.Net.Sockaddr.stream

  let refill ic =
    match Eio.Buf_read.(ensure ic (buffered_bytes ic + 1)) with
    | () -> `Ok
    | exception End_of_file -> `Eof

  let with_input_buffer ic ~f =
    let contents = Eio.Buf_read.peek ic in
    let res, consumed =
      f (Cstruct.to_string contents) ~pos:0 ~len:(Cstruct.length contents)
    in
    Eio.Buf_read.consume ic consumed;
    res

  let read_line ic =
    match Eio.Buf_read.line ic with
    | line -> Some line
    | exception End_of_file -> None

  let read ic len =
    match Eio.Buf_read.ensure ic 1 with
    | exception End_of_file -> ""
    | () -> Eio.Buf_read.take (Int.min len (Eio.Buf_read.buffered_bytes ic)) ic

  let write oc s = Eio.Buf_write.string oc s
  let flush = Eio.Buf_write.flush
end

module Request_io = Cohttp.Request.Private.Make (Quiet_io)

(* cohttp-eio's IO, noting when the input ends: cohttp's body readers take
   the end of the connection in the middle of a chunked body, or before the
   Content-Length, for the end of the body. *)
module Eof_io = struct
  module IO = Quiet_io

  type 'a t = 'a IO.t

  let ( >>= ) = IO.( >>= )
  let return = IO.return

  type ic = { ic : IO.ic; mutable eof : bool }
  type oc = IO.oc
  type conn = IO.conn

  let refill t =
    match IO.refill t.ic with
    | `Eof ->
        t.eof <- true;
        `Eof
    | `Ok -> `Ok

  let with_input_buffer t ~f = IO.with_input_buffer t.ic ~f

  let read_line t =
    match IO.read_line t.ic with
    | None ->
        t.eof <- true;
        None
    | l -> l

  let read t n =
    match IO.read t.ic n with
    | "" when n > 0 ->
        t.eof <- true;
        ""
    | s -> s

  let write = IO.write
  let flush = IO.flush
end

module Response_io = Cohttp.Response.Private.Make (Eof_io)

(* The chunks of a response's body, as read: [None] at its end; a chunked
   or sized body that the connection ends first fails. *)
let body_reader resp (ic : Eof_io.ic) =
  match Cohttp.Response.has_body resp with
  | `No -> fun () -> None
  | `Yes | `Unknown -> (
      let framed =
        match
          Http.Header.get_transfer_encoding (Http.Response.headers resp)
        with
        | Http.Transfer.Chunked | Fixed _ -> true
        | Unknown -> false
      in
      ic.eof <- false;
      let reader = Response_io.make_body_reader resp ic in
      let finished = ref false in
      fun () ->
        if !finished then None
        else
          match Response_io.read_body_chunk reader with
          | Cohttp.Transfer.Chunk s -> Some s
          | Final_chunk s ->
              finished := true;
              Some s
          | Done ->
              finished := true;
              if framed && ic.eof then
                failwith "connection closed before the end of the response body"
              else None)

(* A source of the chunks [next] gives. *)
module Chunks_source = struct
  type t = {
    next : unit -> string option;
    mutable pending : string;
    mutable off : int;
  }

  let read_methods = []

  let single_read t buf =
    let rec fill () =
      if t.off >= String.length t.pending then
        match t.next () with
        | None -> raise End_of_file
        | Some s ->
            t.pending <- s;
            t.off <- 0;
            fill ()
    in
    fill ();
    let n = min (Cstruct.length buf) (String.length t.pending - t.off) in
    Cstruct.blit_from_string t.pending t.off buf 0 n;
    t.off <- t.off + n;
    n
end

let chunks_source =
  let ops = Eio.Flow.Pi.source (module Chunks_source) in
  fun next ->
    (Eio.Resource.T ({ Chunks_source.next; pending = ""; off = 0 }, ops)
      :> Eio.Flow.source_ty Eio.Resource.t)

let connect t ~sw uri =
  let scheme =
    String.lowercase_ascii (Option.value ~default:"http" (Uri.scheme uri))
  in
  if scheme <> "http" && scheme <> "https" then
    failwith ("unsupported URI scheme: " ^ scheme);
  let service =
    match Uri.port uri with Some p -> string_of_int p | None -> scheme
  in
  let host =
    match Uri.host uri with
    | Some h when h <> "" -> h
    | _ -> failwith ("no host in URL " ^ Uri.to_string uri)
  in
  let rec try_addrs = function
    | [] -> failwith ("cannot resolve " ^ host)
    | [ addr ] -> Eio.Net.connect ~sw t.net addr
    | addr :: rest -> (
        try Eio.Net.connect ~sw t.net addr with
        | Eio.Cancel.Cancelled _ as e -> raise e
        | _ -> try_addrs rest)
  in
  let socket = try_addrs (Eio.Net.getaddrinfo_stream ~service t.net host) in
  match scheme with
  | "https" ->
      (tls_wrap t.tls uri socket
        :> [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t)
  | _ ->
      (socket :> [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t)

let with_upload_headers headers content_type =
  let filtered =
    List.filter
      (fun (k, _) ->
        let k = String.lowercase_ascii k in
        k <> "content-type" && k <> "connection")
      headers
  in
  filtered @ [ ("Content-Type", content_type); ("Connection", "close") ]

(* One exchange on a connection of its own (closed with [sw]): [req] with
   its body from [source], then the response, with the chunks of its body,
   read as they arrive (see [body_reader]). The response head is read while
   the body is written: a server may answer early (an error, typically) and
   stop reading; the body then stops, and the answer is what counts, also
   when writing failed (the server closed the connection). [touch] is
   called on progress (see [with_idle]). *)
let exchange_head t ~sw ~touch ~uri req source =
  (* A switch of the exchange's own, so that cancelling it (the idle
     timeout) also cancels the fiber reading the response. *)
  Eio.Switch.run @@ fun xsw ->
  let source = touching_source ~touch source in
  (* [uri], not the request's: Cohttp.Request.uri loses the scheme. *)
  let conn = connect t ~sw uri in
  let input =
    {
      Eof_io.ic =
        Eio.Buf_read.of_flow ~max_size:max_int
          (touching_source ~touch (conn :> Eio.Flow.source_ty Eio.Resource.t));
      eof = false;
    }
  in
  (* The response head is read while the body is written: a server
     may answer early (an error, typically) and stop reading. The
     body then stops, and the answer is what counts, also when
     writing failed (the server closed the connection). *)
  let head, set_head = Eio.Promise.create () in
  Eio.Fiber.fork ~sw:xsw (fun () ->
      Eio.Promise.resolve set_head
        (try Ok (Response_io.read input) with
        | Eio.Cancel.Cancelled _ as e -> raise e
        | e -> Error e));
  (* A failure of the body's source (or a body of another length than
     announced) ends the exchange at once: the server would wait for the
     rest of the body. *)
  let length =
    match Http.Header.get_transfer_encoding (Http.Request.headers req) with
    | Http.Transfer.Fixed n -> Some (Int64.to_int n)
    | _ -> None
  in
  let source_error = ref None in
  let source_failed e =
    if !source_error = None then source_error := Some e;
    raise e
  in
  let written =
    try
      Eio.Buf_write.with_flow conn (fun out ->
          Request_io.write ~flush:true
            (fun writer ->
              let buf = Cstruct.create 65536 in
              let rec loop sent =
                if not (Eio.Promise.is_resolved head) then
                  match Eio.Flow.single_read source buf with
                  | n -> (
                      match length with
                      | Some len when sent + n > len ->
                          source_failed
                            (Failure
                               (Printf.sprintf
                                  "upload body longer than its length (%d \
                                   bytes)"
                                  len))
                      | _ ->
                          Request_io.write_body writer
                            (Cstruct.to_string ~len:n buf);
                          loop (sent + n))
                  | exception End_of_file -> (
                      match length with
                      | Some len when sent < len ->
                          source_failed
                            (Failure
                               (Printf.sprintf
                                  "upload body shorter than its length (%d of \
                                   %d bytes)"
                                  sent len))
                      | _ -> ())
                  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
                  | exception e -> source_failed e
              in
              loop 0)
            req out);
      Ok ()
    with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | e -> Error e
  in
  Option.iter raise !source_error;
  match (Eio.Promise.await head, written) with
  | (Error _ | Ok (`Eof | `Invalid _)), Error e -> raise e
  | Error e, Ok () -> raise e
  | Ok `Eof, Ok () -> failwith "connection closed by peer"
  | Ok (`Invalid reason), Ok () -> failwith reason
  | Ok (`Ok resp), _ -> (resp, body_reader resp input)

(* The status, headers and whole body of the response. *)
let read_response (resp, next) =
  let body = Buffer.create 1024 in
  let rec loop () =
    match next () with
    | Some s ->
        Buffer.add_string body s;
        loop ()
    | None -> ()
  in
  loop ();
  (resp_status resp, resp_headers resp, Buffer.contents body)

let exchange t ~sw ~touch ~uri req source =
  read_response (exchange_head t ~sw ~touch ~uri req source)

(* [send_request t ~sw r]: the response to [r], on a connection of its own
   (closed with [sw]), with the chunks of its body, read as they arrive (see
   [body_reader]). A body is sent through [exchange_head], which reads the
   response while it sends the body: an early answer (a 401 or a 413, say)
   is the result, not a broken pipe. *)
let send_request t ~sw (r : R.http_request) =
  let uri = Uri.of_string r.url in
  let headers =
    List.filter
      (fun (k, _) -> String.lowercase_ascii k <> "connection")
      r.headers
    @ [ ("Connection", "close") ]
  in
  let meth = Http.Method.of_string r.meth in
  let req =
    with_target r.url
    @@
    match r.body with
    | Some b ->
        let headers =
          framing_headers ~length:(Some (String.length b)) headers
        in
        Cohttp.Request.make_for_client
          ~headers:(Http.Header.of_list headers)
          ~body_length:(Int64.of_int (String.length b))
          meth uri
    | None ->
        (* Without a body, a Content-Range would also be taken for its
           length. *)
        let headers =
          if
            List.exists
              (fun (k, _) -> String.lowercase_ascii k = "content-range")
              headers
          then framing_headers ~length:(Some 0) headers
          else headers
        in
        Cohttp.Request.make_for_client
          ~headers:(Http.Header.of_list headers)
          ~chunked:false ~body_length:0L meth uri
  in
  match r.body with
  | Some b ->
      exchange_head t ~sw ~touch:ignore ~uri req (Eio.Flow.string_source b)
  | None -> (
      let conn = connect t ~sw uri in
      Eio.Buf_write.with_flow conn (fun out ->
          Request_io.write ~flush:true (fun _ -> ()) req out);
      let ic =
        { Eof_io.ic = Eio.Buf_read.of_flow ~max_size:max_int conn; eof = false }
      in
      match Response_io.read ic with
      | `Eof -> failwith "connection closed by peer"
      | `Invalid reason -> failwith reason
      | `Ok resp -> (resp, body_reader resp ic))

(* The same, with the body as a source. *)
let call t ~sw r =
  let resp, next = send_request t ~sw r in
  (resp, chunks_source next)

let no_on_retry ~attempt:_ ~delay:_ _ = ()

(* One attempt's exchange: the status, headers and body. *)
let send_once t ~sw ~timeout (request : R.http_request) =
  attempt t ~timeout (fun () -> read_response (send_request t ~sw request))

let run_with_log ?provider ?base_url ?(timeout = 60.) ?(retry = default_retry)
    ?idempotent ?follow_redirects ?headers ?on_response ?cache
    ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent ?user_agent
    ~auth t op =
  let request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  let follow = Option.value follow_redirects ~default:(R.Redirect.follows op) in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?cache ?on_response t
    ~log ~retry ~rules ~idempotent ~on_retry ?verdict ~follow ~auth ~limiter
    request (fun ~sw ~time_left ~response:_ ~received ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      match send_once t ~sw ~timeout request with
      | Error e -> `Outcome (L.Failed (e, R.Retry.transport))
      | Ok (status, headers, body) -> (
          (* The response to decode: the cache's on a 304 it answers. *)
          let effective_status, effective_headers, body =
            received ~status ~headers body
          in
          match redirect ~status ~headers with
          | Some next -> `Outcome (L.Redirect (status, next))
          | None -> (
              let status = effective_status and headers = effective_headers in
              match
                R.Retry.decode ~rules ~now:(Eio.Time.now t.clock) ~headers op
                  ~status body
              with
              | `Ok v -> `Outcome (L.Done v)
              | `Error (e, verdict) -> `Outcome (L.Failed (e, verdict)))))

let exchange_with_log ?provider ?base_url ?(timeout = 60.)
    ?(retry = default_retry) ?idempotent ?(follow_redirects = false) ?headers
    ?on_response ?(on_retry = no_on_retry) ?verdict ~limiter ~rules ~log ~agent
    ?user_agent ~auth t op =
  let request, idempotent =
    prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
  in
  loop ?mutation:(op : _ R.op).mutation ?provider ?headers ?on_response t ~log
    ~retry ~rules ~idempotent ~on_retry ?verdict ~follow:follow_redirects ~auth
    ~limiter request
    (fun ~sw ~time_left ~response ~received:_ ~redirect request ->
      let timeout = R.Retry.cut timeout time_left in
      match send_once t ~sw ~timeout request with
      | Error e -> `Outcome (L.Failed (e, R.Retry.transport))
      | Ok (status, headers, body) -> (
          response ~status ~headers ~body:(Some body);
          match redirect ~status ~headers with
          | Some next -> `Outcome (L.Redirect (status, next))
          | None ->
              `Outcome
                (L.Done
                   {
                     R.status;
                     headers =
                       List.map
                         (fun (k, v) -> (String.lowercase_ascii k, v))
                         headers;
                     body;
                   })))

let fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth t f acc op =
  let rec loop sent acc op =
    let page =
      run_with_log ?provider ?base_url ?timeout ?retry ?idempotent
        ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
        ~limiter ~rules ~log ~agent ?user_agent ~auth t op
    in
    let acc = f acc page in
    match R.follow_page sent op page with
    | Some (op, sent) -> loop sent acc op
    | None -> acc
  in
  loop (R.first_page op) acc op

let all_with_log ?provider ?base_url ?timeout ?retry ?idempotent
    ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict ~limiter
    ~rules ~log ~agent ?user_agent ~auth t op =
  List.concat
    (List.rev
       (fold_pages_with_log ?provider ?base_url ?timeout ?retry ?idempotent
          ?follow_redirects ?headers ?on_response ?cache ?on_retry ?verdict
          ~limiter ~rules ~log ~agent ?user_agent ~auth t
          (fun acc (p : _ R.page) -> p.items :: acc)
          [] op))

(* Streaming *)

type download = {
  status : int;
  headers : (string * string) list;
  body : Eio.Flow.source_ty Eio.Resource.t;
}

type ('i, 'r) reader = { next : unit -> 'i option; result : unit -> 'r }

(* A source whose read failures are [R.Error (Transport _)]. *)
module Checked_source = struct
  type t = Eio.Flow.source_ty Eio.Resource.t

  let read_methods = []

  let single_read t buf =
    try Eio.Flow.single_read t buf with
    | (End_of_file | Eio.Cancel.Cancelled _ | R.Error _) as e -> raise e
    | e -> raise (R.Error (R.Transport (message e)))
end

let checked_source =
  let ops = Eio.Flow.Pi.source (module Checked_source) in
  fun s -> (Eio.Resource.T (s, ops) :> Eio.Flow.source_ty Eio.Resource.t)

let download_with_log ?provider ?base_url ?(timeout = 60.)
    ?(retry = default_retry) ?idempotent ?(follow_redirects = true) ?headers
    ?on_response ?(on_retry = no_on_retry) ?verdict ?deadline
    ?(retryable = fun () -> false) ?reading ~limiter ~rules ~log ~agent
    ?user_agent ~auth t op f =
  let retry = R.Deadline.retry deadline retry in
  try
    let request, idempotent =
      prepare ?headers ~rules ?idempotent ~base_url ~agent ?user_agent ~auth op
    in
    let committed = ref false and release = ref ignore in
    loop ?mutation:(op : _ R.op).mutation ?provider ?headers
      ~committed:(fun () -> !committed)
      ~paced:(fun r -> release := r)
      ?on_response t ~log ~retry ~rules ~idempotent ~on_retry ?verdict
      ~follow:follow_redirects ~auth ~limiter request
      (fun ~sw ~time_left ~response ~received:_ ~redirect request ->
        let timeout = R.Retry.cut timeout time_left in
        match attempt t ~timeout (fun () -> call t ~sw request) with
        | Error e -> `Outcome (L.Failed (e, R.Retry.transport))
        | Ok (resp, body) -> (
            let s = resp_status resp and hs = resp_headers resp in
            if s >= 200 && s < 300 then (
              response ~status:s ~headers:hs ~body:None;
              committed := true;
              (* The pacing slots are given back once the response comes, as
               the other runners' downloads do. *)
              !release ();
              (* The body under the idle timeout: [f] is cancelled, with a
               timeout error, if nothing moves for [timeout] seconds. *)
              match
                with_idle t ~idle:timeout ?deadline ?reading (fun touch ->
                    f
                      {
                        status = s;
                        headers = hs;
                        body = checked_source (touching_source ~touch body);
                      })
              with
              | v -> `Outcome (L.Done v)
              | exception (Eio.Cancel.Cancelled _ as e) -> raise e
              (* A stream's failure before its first item: retried as the
               call's [verdict] says. *)
              | exception R.Error e when retryable () ->
                  `Outcome (L.Failed (e, R.Retry.Fail))
              | exception (R.Error _ as e) -> raise e
              | exception e -> `Raise (e, Printexc.get_raw_backtrace ()))
            else
              match redirect ~status:s ~headers:hs with
              | Some next ->
                  (* A redirect's body is not needed: the connection is
                   closed with the attempt's switch. *)
                  response ~status:s ~headers:hs ~body:None;
                  `Outcome (L.Redirect (s, next))
              | None -> (
                  (* An error's body, up to what the error keeps. *)
                  match
                    guarded (fun () ->
                        with_idle t ~idle:timeout (fun touch ->
                            read_prefix ~max:R.max_error_body
                              (touching_source ~touch body)))
                  with
                  | Error e -> `Outcome (L.Failed (e, R.Retry.transport))
                  | Ok body ->
                      response ~status:s ~headers:hs ~body:(Some body);
                      let e, verdict =
                        R.Retry.failure ~rules ~now:(Eio.Time.now t.clock)
                          ~headers:hs ~status:s body
                      in
                      `Outcome (L.Failed (e, verdict)))))
  with R.Error e ->
    raise (R.Error (R.Deadline.failed deadline ~now:(Eio.Time.now t.clock) e))

let upload_with_log ?provider ?base_url ?(timeout = 60.) ?content_type ?length
    ?(headers = []) ?(on_response = fun ~status:_ ~headers:_ -> ()) ~limiter
    ~rules ~log ~agent ?user_agent ~auth t source op =
  (* The call's headers, but its [content_type] wins. *)
  let op = R.add_headers headers op in
  let content_type = R.upload_content_type ?content_type op in
  R.check_upload_length length;
  let request =
    R.to_http
      ~base_url:(need_base_url base_url op)
      ~agent ?user_agent ~auth
      { (op : _ R.op) with body = None }
  in
  let meth = request.meth and url = request.url in
  (* Paced as any request; redirects are not followed (the body is a
     stream). *)
  pace t limiter ~mutation:(upload_mutation op meth) @@ fun _ ->
  (* The provider's headers, asked for once the pacing allows the request.
     A 401 is not retried: the body, a stream, cannot be sent again. *)
  let request =
    match (provider : credentials option) with
    | None -> request
    | Some f -> R.add_credentials ~keep:(List.map fst headers) (f ()) request
  in
  report log (fun () -> R.Log.Request { meth; url; attempt = 1; body = None });
  let started = Eio.Time.now t.clock in
  let fail error =
    report log (fun () -> R.Log.Failure { meth; url; attempt = 1; error });
    raise (R.Error error)
  in
  let uri = Uri.of_string request.url in
  let headers =
    Http.Header.of_list
      (framing_headers ~length
         (with_upload_headers request.headers content_type))
  in
  let req =
    with_target request.url
    @@
    match length with
    | Some n ->
        Cohttp.Request.make_for_client ~headers ~body_length:(Int64.of_int n)
          (Http.Method.of_string request.meth)
          uri
    | None ->
        Cohttp.Request.make_for_client ~headers ~chunked:true
          (Http.Method.of_string request.meth)
          uri
  in
  (* The timeout is an idle timeout: the body is sent for as long as it
     progresses (reads from [source]), then the response must come, and
     keep coming, within [timeout]. *)
  let result =
    try
      Eio.Switch.run @@ fun sw ->
      guarded (fun () ->
          with_idle t ~idle:timeout (fun touch ->
              exchange t ~sw ~touch ~uri req
                (source :> Eio.Flow.source_ty Eio.Resource.t)))
    with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | R.Error e -> Error e
    | e -> Error (R.Transport (message e))
  in
  match result with
  | Error e -> fail e
  | Ok (status, headers, body) -> (
      response log ~meth ~url ~attempt:1
        ~duration:(Eio.Time.now t.clock -. started)
        ~status ~headers ~body:(Some body);
      on_response ~status ~headers;
      match
        R.Retry.decode ~rules ~now:(Eio.Time.now t.clock) ~headers op ~status
          body
      with
      | `Ok v -> v
      | `Error (e, _) -> fail e)

module type CALLS = sig
  type client

  val run :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    'a Openapi_runtime.op ->
    'a

  val poll :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?min_timeout:float ->
    ?backoff:Openapi_runner.Poll.backoff ->
    ?first:'a ->
    client ->
    ('a -> 'b option) ->
    'a Openapi_runtime.op ->
    'b

  val stream_with :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?count_pauses:bool ->
    ?on_item:('i -> unit) ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    'r

  val with_stream :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    ?count_pauses:bool ->
    ?whole:('a -> 'r) ->
    client ->
    (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
    'a Openapi_runtime.op ->
    (('i, 'r) reader -> 'b) ->
    'b
end

module type PAGES = sig
  type client
  type ('r, 'i) page

  val fold_pages :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('acc -> ('r, 'i) page -> 'acc) ->
    'acc ->
    ('r, 'i) page Openapi_runtime.op ->
    'acc

  val all :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('r, 'i) page Openapi_runtime.op ->
    'i list

  val items :
    ?timeout:float ->
    ?retry:Openapi_runner.Retry.t ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    client ->
    ('r, 'i) page Openapi_runtime.op ->
    'i Seq.t
end

module type S = sig
  exception Error of Openapi_runner.error

  type nonrec t = t

  val make :
    ?authenticator:X509.Authenticator.t ->
    net:_ Eio.Net.t ->
    clock:_ Eio.Time.clock ->
    unit ->
    t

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
  val now : t -> float
  val sleep : t -> float -> unit

  type conn = t

  module Client : sig
    type t

    type credentials =
      ?rejected:(string * string) list -> unit -> (string * string) list

    val make :
      ?base_url:string ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.auth ->
      conn ->
      t

    val from_env :
      ?getenv:(string -> string option) ->
      ?timeout:float ->
      ?retry:retry ->
      ?log:(Openapi_runner.Log.event -> unit) ->
      ?user_agent:string ->
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      conn ->
      t

    val of_config :
      ?cache:Openapi_runner.Cache.t ->
      ?headers:(string * string) list ->
      ?credentials:credentials ->
      Openapi_runner.Config.t ->
      conn ->
      t

    val config : t -> Openapi_runner.Config.t
    val with_auth : t -> Openapi_runner.auth -> t
    val with_credentials : t -> credentials -> t
    val with_base_url : t -> string option -> t
    val headers : t -> (string * string) list
  end

  include CALLS with type client := Client.t

  val exchange :
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    Client.t ->
    'a Openapi_runtime.op ->
    Openapi_runtime.raw

  include
    PAGES
      with type client := Client.t
       and type ('r, 'i) page := 'i Openapi_runtime.page

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }

  val download :
    ?timeout:float ->
    ?retry:retry ->
    ?idempotent:bool ->
    ?follow_redirects:bool ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
    ?verdict:
      (Openapi_runner.error ->
      Openapi_runner.Retry.verdict ->
      Openapi_runner.Retry.verdict) ->
    ?credentials:bool ->
    ?deadline:float ->
    Client.t ->
    'a Openapi_runtime.op ->
    (download -> 'b) ->
    'b

  val upload :
    ?timeout:float ->
    ?content_type:string ->
    ?length:int ->
    ?headers:(string * string) list ->
    ?on_response:(status:int -> headers:(string * string) list -> unit) ->
    ?credentials:bool ->
    Client.t ->
    _ Eio.Flow.source ->
    'a Openapi_runtime.op ->
    'a

  type bound = {
    client : Client.t;
    run :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.op ->
      'a;
    exchange :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.op ->
      Openapi_runtime.raw;
    fold_pages :
      'a 'acc.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ('acc -> 'a Openapi_runtime.page -> 'acc) ->
      'acc ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'acc;
    all :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a list;
    items :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      'a Openapi_runtime.page Openapi_runtime.op ->
      'a Seq.t;
    download :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      'a Openapi_runtime.op ->
      (download -> 'b) ->
      'b;
    poll :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b;
    stream_with :
      'a 'i 'r.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r;
    with_stream :
      'a 'i 'r 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b) ->
      'b;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      Eio.Flow.source_ty Eio.Resource.t ->
      'a Openapi_runtime.op ->
      'a;
  }

  val bound : Client.t -> bound

  module Io : Openapi_runner.IO with type 'a t = 'a

  module Runner :
    Openapi_runner.RUNNER with module Io = Io and type client = Client.t
end

(* An API's instance: its default base URL, logger, User-Agent and
   environment. *)
module Make (A : R.API) = struct
  exception Error = R.Error

  type nonrec t = t

  let make = make

  type nonrec retry = retry = {
    max_retries : int;
    initial_delay : float;
    max_delay : float;
    max_retry_after : float;
    rate_limit_delay : float option;
    max_elapsed : float option;
  }

  let default_retry = default_retry
  let no_retry = no_retry
  let now t = Eio.Time.now t.clock
  let sleep t d = Eio.Time.sleep t.clock d

  type nonrec download = download = {
    status : int;
    headers : (string * string) list;
    body : Eio.Flow.source_ty Eio.Resource.t;
  }

  let agent = A.user_agent
  let rules = A.retry_rules

  (* Log events with the API's secrets out of their URLs. *)
  let redact log = R.Log.redacting A.log_redact log

  (* An operation without a base URL of its own has the API's. *)
  let api_op (op : _ R.op) =
    match op.base_url with
    | Some _ -> op
    | None -> { op with base_url = A.base_url }

  let auth_of auth = R.with_headers A.headers auth

  type conn = t

  module Client = struct
    (* Its connection context, settings, own pacing, and cache
       (conditional requests). *)
    type t = {
      conn : conn;
      config : R.Config.t;
      limiter : limiter;
      cache : R.Cache.t option;
      headers : (string * string) list;
      provider : credentials option;
    }

    (* A Content-Type or User-Agent would replace the body's or the
       computed one. *)
    let client_headers =
      List.filter (fun (k, _) ->
          not
            (List.mem (String.lowercase_ascii k)
               [ "content-type"; "user-agent" ]))

    let of_config ?cache ?(headers = []) ?credentials config conn =
      {
        conn;
        config;
        limiter = make_limiter A.pacing;
        cache;
        headers = client_headers headers;
        provider = credentials;
      }

    let make ?base_url ?timeout ?retry ?log ?user_agent ?cache ?headers
        ?credentials auth conn =
      of_config ?cache ?headers ?credentials
        (R.Config.make ?base_url
           ~timeout:(Option.value timeout ~default:A.timeout)
           ?retry ?log:(A.log log) ?user_agent auth)
        conn

    let from_env ?getenv ?timeout ?retry ?log ?user_agent ?cache ?headers conn =
      of_config ?cache ?headers
        (A.config_from_env ?getenv
           ~timeout:(Option.value timeout ~default:A.timeout)
           ?retry ?log ?user_agent ())
        conn

    let config c = c.config

    let with_auth c auth =
      { c with config = { c.config with auth }; provider = None }

    let with_credentials c f = { c with provider = Some f }

    let with_base_url c base_url =
      { c with config = { c.config with base_url } }

    let headers c = c.headers

    type nonrec credentials = credentials

    (* The operation with the client's headers, which replace its own
       (and a call's replace them). *)
    let client_op c op = api_op (R.add_headers c.headers op)
    let timeout c t = Option.value t ~default:c.config.timeout
    let retry c r = Option.value r ~default:c.config.retry

    (* The credentials of a call: none at all with [~credentials:false]. *)
    let auth c credentials =
      auth_of (if credentials then c.config.auth else R.Headers [])

    let provider c credentials = if credentials then c.provider else None
  end

  let run ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    run_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn (Client.client_op c op)

  let exchange ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    exchange_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn (Client.client_op c op)

  let fold_pages ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) f acc
      op =
    fold_pages_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn f acc (Client.client_op c op)

  let all ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) (c : Client.t) op =
    all_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?cache:c.cache ?on_retry ?verdict ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn (Client.client_op c op)

  (* [download], with its deadline made. *)
  let download_until ?timeout:t ?retry:r ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?(credentials = true) ?deadline ?retryable
      ?reading (c : Client.t) op f =
    download_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t)
      ~retry:(Client.retry c r) ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?deadline ?retryable ?reading
      ~limiter:c.limiter ~rules ~log:(redact c.config.log) ~agent
      ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn (Client.client_op c op) f

  let download ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline (c : Client.t) op f
      =
    download_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials
      ?deadline:
        (R.Deadline.make
           ~now:(Eio.Time.now c.conn.clock)
           ~path:op.R.path deadline)
      c op f

  (* Whether a response is server-sent events, for [stream_with]'s [whole]. *)
  let event_stream headers =
    List.exists
      (fun (k, v) ->
        String.lowercase_ascii k = "content-type"
        && String.starts_with ~prefix:"text/event-stream"
             (String.lowercase_ascii (String.trim v)))
      headers

  (* A read stopped because [with_stream]'s [f] is done. *)
  exception Stream_closed

  (* A stream being read, as every runner reads it; a cancellation is
     never kept as its failure. *)
  module Reader = R.Stream_reader (struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail e = raise e

    let catch f h =
      match f () with
      | v -> v
      | exception (Eio.Cancel.Cancelled _ as e) -> raise e
      | exception e -> h e
  end)

  (* [with_stream], with its deadline made. Within the attempt: the body
     read up to its first item, a failure before it retried as [verdict]
     says, then [f]. *)
  let with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline
      ?(count_pauses = false) ?whole (c : Client.t) make op f =
    let clock = c.conn.clock in
    let delivered = ref false in
    (* The idle timeout counts only while a read waits: [f] may take its
       time between two items. *)
    let reading = ref None in
    download_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline
      ~retryable:(fun () -> not !delivered)
      ?reading:(if count_pauses then None else Some (fun () -> !reading))
      c op
      (fun d ->
        let buf = Cstruct.create 65536 in
        (* Resolved once [f] is done: a read still waiting then, in a fiber
           that [f] did not cancel, stops, since closing the connection
           would wait for it. *)
        let stop, stopping = Eio.Promise.create () in
        (* A read that the idle timeout watches. *)
        let read () =
          reading := Some (Eio.Time.now clock);
          Fun.protect
            ~finally:(fun () -> reading := None)
            (fun () ->
              match
                Eio.Fiber.first
                  (fun () -> Some (Eio.Flow.single_read d.body buf))
                  (fun () ->
                    Eio.Promise.await stop;
                    None)
              with
              | Some n -> n
              | None -> raise Stream_closed)
        in
        let read_all () =
          let b = Buffer.create 4096 in
          let rec go () =
            match read () with
            | n ->
                Buffer.add_string b (Cstruct.to_string ~len:n buf);
                go ()
            | exception End_of_file -> Buffer.contents b
          in
          go ()
        in
        let before () =
          let now = Eio.Time.now clock in
          match deadline with
          | Some dl when R.Deadline.passed deadline ~now ->
              Some (Error (R.Deadline.error dl ~now))
          | _ -> None
        in
        let st =
          match whole with
          | Some whole when not (event_stream d.headers) -> (
              delivered := true;
              match
                R.of_http ~headers:d.headers op ~status:d.status (read_all ())
              with
              | Ok v -> Reader.of_result ~before (whole v)
              | Error e -> raise (Error e))
          | _ ->
              let read () =
                match read () with
                | n -> Some (Cstruct.to_string ~len:n buf)
                | exception End_of_file -> None
              in
              let st = Reader.make ~before ~read (make ()) in
              Reader.first st;
              st
        in
        delivered := true;
        let next () = Reader.next st in
        let result () =
          match Reader.result st with
          | Some r -> r
          | None ->
              invalid_arg
                "Openapi_eio.with_stream: the result of a stream not read to \
                 its end"
        in
        Fun.protect
          ~finally:(fun () ->
            Reader.close st;
            Eio.Promise.resolve stopping ())
          (fun () -> f { next; result }))

  let with_stream ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?whole (c : Client.t) make op f =
    with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials
      ?deadline:
        (R.Deadline.make
           ~now:(Eio.Time.now c.conn.clock)
           ~path:op.R.path deadline)
      ?count_pauses ?whole c make op f

  let stream_with ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?(on_item = ignore) ?whole (c : Client.t) make op =
    let clock = c.conn.clock in
    let deadline =
      R.Deadline.make ~now:(Eio.Time.now clock) ~path:op.R.path deadline
    in
    (* No item once the deadline has passed, even one of the chunk being
       given: an [on_item] that does not wait is not cancelled. *)
    let on_item i =
      let now = Eio.Time.now clock in
      match deadline with
      | Some d when R.Deadline.passed deadline ~now ->
          raise (Error (R.Deadline.error d ~now))
      | _ -> on_item i
    in
    with_stream_until ?timeout ?retry ?idempotent ?follow_redirects ?headers
      ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
      ?whole c make op (fun r ->
        let rec loop () =
          match r.next () with
          | Some i ->
              on_item i;
              loop ()
          | None -> r.result ()
        in
        loop ())

  let upload ?timeout:t ?content_type ?length ?headers ?on_response
      ?(credentials = true) (c : Client.t) source op =
    upload_with_log
      ?provider:(Client.provider c credentials)
      ?base_url:c.config.base_url ~timeout:(Client.timeout c t) ?content_type
      ?length ?headers ?on_response ~limiter:c.limiter ~rules
      ~log:(redact c.config.log) ~agent ?user_agent:c.config.user_agent
      ~auth:(Client.auth c credentials)
      c.conn source (Client.client_op c op)

  module P = R.Poll.Make (struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let fail e = raise e
    let catch f h = try f () with e -> h e
  end)

  let poll ?timeout:t ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials ?deadline ?min_timeout ?backoff ?first
      (c : Client.t) ready op =
    P.poll
      ~sleep:(Eio.Time.sleep c.conn.clock)
      ~now:(fun () -> Eio.Time.now c.conn.clock)
      ?deadline ?min_timeout ?backoff ?first ~path:op.R.path ready
      ~send:(fun ~timeout ~retry:cut ->
        run
          ~timeout:(timeout (Client.timeout c t))
          ~retry:(cut (Client.retry c retry))
          ?idempotent ?follow_redirects ?headers ?on_response ?on_retry ?verdict
          ?credentials c op)

  (* A page is requested when the sequence reaches it. *)
  let items ?timeout ?retry ?idempotent ?follow_redirects ?headers ?on_response
      ?on_retry ?verdict ?credentials c op =
    let rec from sent op () =
      let (p : _ R.page) =
        run ?timeout ?retry ?idempotent ?follow_redirects ?headers ?on_response
          ?on_retry ?verdict ?credentials c op
      in
      let rest =
        match R.follow_page sent op p with
        | Some (op, sent) -> from sent op
        | None -> Seq.empty
      in
      Seq.append (List.to_seq p.items) rest ()
    in
    from (R.first_page op) op

  type bound = {
    client : Client.t;
    run :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.op ->
      'a;
    exchange :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.op ->
      R.raw;
    fold_pages :
      'a 'acc.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      ('acc -> 'a R.page -> 'acc) ->
      'acc ->
      'a R.page R.op ->
      'acc;
    all :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.page R.op ->
      'a list;
    items :
      'a.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      'a R.page R.op ->
      'a Seq.t;
    download :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> R.error -> unit) ->
      ?verdict:(R.error -> R.Retry.verdict -> R.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      'a R.op ->
      (download -> 'b) ->
      'b;
    poll :
      'a 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?min_timeout:float ->
      ?backoff:Openapi_runner.Poll.backoff ->
      ?first:'a ->
      ('a -> 'b option) ->
      'a Openapi_runtime.op ->
      'b;
    stream_with :
      'a 'i 'r.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?on_item:('i -> unit) ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      'r;
    with_stream :
      'a 'i 'r 'b.
      ?timeout:float ->
      ?retry:retry ->
      ?idempotent:bool ->
      ?follow_redirects:bool ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?on_retry:(attempt:int -> delay:float -> Openapi_runner.error -> unit) ->
      ?verdict:
        (Openapi_runner.error ->
        Openapi_runner.Retry.verdict ->
        Openapi_runner.Retry.verdict) ->
      ?credentials:bool ->
      ?deadline:float ->
      ?count_pauses:bool ->
      ?whole:('a -> 'r) ->
      (unit -> ('i, 'r) Openapi_runner.Stream.t) ->
      'a Openapi_runtime.op ->
      (('i, 'r) reader -> 'b) ->
      'b;
    upload :
      'a.
      ?timeout:float ->
      ?content_type:string ->
      ?length:int ->
      ?headers:(string * string) list ->
      ?on_response:(status:int -> headers:(string * string) list -> unit) ->
      ?credentials:bool ->
      Eio.Flow.source_ty Eio.Resource.t ->
      'a R.op ->
      'a;
  }

  let bound c =
    {
      client = c;
      run =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          run ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      exchange =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          exchange ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      fold_pages =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          f
          acc
          op
        ->
          fold_pages ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c f acc op);
      all =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          all ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      items =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          op
        ->
          items ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials c op);
      download =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          op
          f
        ->
          download ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline c op f);
      poll =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?min_timeout
          ?backoff
          ?first
          ready
          op
        ->
          poll ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?min_timeout
            ?backoff ?first c ready op);
      stream_with =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?count_pauses
          ?on_item
          ?whole
          make
          op
        ->
          stream_with ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
            ?on_item ?whole c make op);
      with_stream =
        (fun ?timeout
          ?retry
          ?idempotent
          ?follow_redirects
          ?headers
          ?on_response
          ?on_retry
          ?verdict
          ?credentials
          ?deadline
          ?count_pauses
          ?whole
          make
          op
          f
        ->
          with_stream ?timeout ?retry ?idempotent ?follow_redirects ?headers
            ?on_response ?on_retry ?verdict ?credentials ?deadline ?count_pauses
            ?whole c make op f);
      upload =
        (fun ?timeout
          ?content_type
          ?length
          ?headers
          ?on_response
          ?credentials
          source
          op
        ->
          upload ?timeout ?content_type ?length ?headers ?on_response
            ?credentials c source op);
    }

  (* For code written once for every runner. *)

  module Io = struct
    type 'a t = 'a

    let return x = x
    let bind x f = f x
    let map f x = f x
    let fail e = raise e

    let catch f h =
      match f () with
      | v -> v
      | exception (Eio.Cancel.Cancelled _ as e) -> raise e
      | exception e -> h e
  end

  module Runner = struct
    module Io = Io

    type client = Client.t

    let run client op =
      try Ok (run client op) with R.Error e -> Stdlib.Error e
  end
end

include (
  Make
    (R.Default_api) :
      S with type t := t and type download := download and type retry := retry)
