# OCaml Cloud SDK HTTP Transport Architecture

A consolidated reference and design document for building a high-performance, multi-runtime (**Lwt**, **Eio**, and **Async**) HTTP transport layer supporting **Google Cloud (GCP)**, **AWS**, **GitHub**, and **Cloudflare** SDKs in OCaml.

---

## 1. Cloud Provider Protocol Support & Behavioral Profiles

Protocol support and optimal concurrency strategies vary significantly across the four target providers. A single transport layer should negotiate `h2,http/1.1` via ALPN by default rather than forcing HTTP/2 globally, while applying per-host concurrency and pooling policies.

| Provider / Endpoint | Protocol Support | Use HTTP/2? | Connection & Concurrency Strategy |
| :--- | :--- | :--- | :--- |
| **Google Cloud** (`*.googleapis.com`) | HTTP/1.1, HTTP/2, HTTP/3 | **Yes** (or HTTP/3) | Multiplex over HTTP/2 (`PIPEWAIT`); open extra connections near ~80–100 concurrent streams |
| **GitHub** (`api.github.com`) | HTTP/1.1, HTTP/2 | **Yes, throttled** | Reuse HTTP/2 for header compression; enforce tight client-side concurrency cap & serialize mutations |
| **Cloudflare REST** (`api.cloudflare.com`) | HTTP/1.1, HTTP/2, HTTP/3 (`Alt-Svc`) | **Yes** (or HTTP/3) | Multiplex over HTTP/2; respect standard REST rate limits |
| **Cloudflare R2** (`*.r2.cloudflarestorage.com`) | HTTP/1.1 only (via ALPN) | **No** (H1.1 fallback) | Pool persistent HTTP/1.1 connections (e.g., 16–64 per host) |
| **AWS Standard APIs** (S3, DynamoDB, etc.) | Mostly HTTP/1.1 | **No** (H1.1 fallback) | Pool persistent HTTP/1.1 connections (e.g., 16–64 per host) |
| **AWS Streaming APIs** (Kinesis, Transcribe, Bedrock) | HTTP/2 required | **Mandatory** | Full-duplex HTTP/2 framing (`application/vnd.amazon.eventstream`); some allow only 1 stream/session |

### Provider-Specific Caveats

* **Google Cloud:** Google Front End (GFE) proxies terminate TLS and recommend HTTP/2 or HTTP/3 for multiplexing, reliable stream cancellation (`RST_STREAM` / `GOAWAY`), and gRPC/streaming. GFE typically caps concurrent streams around **100 per HTTP/2 connection**, requiring a multi-connection HTTP/2 pool under heavy load. Over lossy WAN/mobile networks, HTTP/3 eliminates TCP head-of-line blocking. *(Note: self-hosted Cloud Run services require explicitly enabling end-to-end HTTP/2.)*
* **GitHub:** Negotiates HTTP/2 natively, which saves bandwidth via HPACK header compression (`Authorization`, `User-Agent`, `X-GitHub-Api-Version`). However, GitHub's secondary rate limits punish parallel bursts (100 concurrent request cap across REST + GraphQL, 90s server CPU time/min, tight point budgets, and a recommended ~1s pause between mutative `POST`/`PATCH`/`PUT`/`DELETE` calls).
* **Cloudflare:** `api.cloudflare.com` supports HTTP/2 and advertises HTTP/3 via `Alt-Svc`, while R2's S3-compatible endpoint selects HTTP/1.1 during ALPN and depends on keep-alive connection pooling for parallel throughput.
* **AWS:** High-throughput request-response APIs (S3, DynamoDB) still serve HTTP/1.1. Bidirectional event-stream APIs require HTTP/2 for full-duplex framing (not necessarily multiplexing—Transcribe Streaming allows only one active stream per session).

---

## 2. OCaml HTTP Client Ecosystem Survey

### Cross-Runtime Overview

| Library | HTTP/1.1 | HTTP/2 | HTTP/3 | Runtime(s) | TLS / Transport | Pooling / Reuse | Status & Main Catch |
| :--- | :---: | :---: | :---: | :--- | :--- | :--- | :--- |
| **`curl`** (`0.10.x`) / **`ezcurl`** / **`cohttp-curl`** | Yes | Yes | Yes* | Sync, `Curl.Multi`, Lwt, Async (`cohttp-curl`) | `libcurl` (C) | Mature built-in pool & H2 multiplexing | *H3 requires system `libcurl` with H3 backend; C dependency |
| **`httpun` + `h2` + `gluten`** | Yes | Yes | No | Lwt, Eio, Async | Bring your own (`ocaml-tls` / OpenSSL) | **DIY** | Low-level state machines; best pure-OCaml multi-runtime base |
| **`piaf`** (`0.2.0`) | Yes | Yes | No | Eio (Lwt dropped after `0.1.0`) | OpenSSL (`ssl`) | Single persistent connection | No built-in multi-conn pool; opam releases lag new OCaml 5 |
| **`requests`** + **`conpool`** | Yes | Yes | No | Eio | Pure OCaml (`tls-eio`) | **Yes** (session pool) | Young, evolving API; hosted on an opam overlay |
| **`cohttp-lwt-unix`** (`6.x`) | Yes | **No** | No | Lwt | Pure OCaml (`ocaml-tls`) or OpenSSL | Opt-in (`Connection_cache`) | HTTP/1.x only; must drain bodies; 6.x cache error edge cases |
| **`cohttp-eio`** (`6.3.0`) | Yes | **No** | No | Eio | Pure OCaml (`tls-eio`) | Plug-in via `make_generic` | HTTP/1.x only; no built-in `Connection_cache` |
| **`http-lwt-client`** (`0.3.3`) | Yes | Yes | No | Lwt | Pure OCaml (`ocaml-tls`) | **No** (one conn/call) | Concurrent calls work, but every call pays TCP+TLS handshake |
| **`httpcats`** (`0.3.4`) | Yes | Yes | No | Miou (OCaml 5) | Pure OCaml (`ocaml-tls`) | Single-request API | Pure OCaml stack, not oriented around multi-conn pooling |
| **`ocaml-quic`** / **`h3`** | No | No | WIP | Eio / Lwt | Custom QUIC-TLS | Experimental | Active development (NLnet / `nox-quic`), not production-ready yet |

### Notes on `ezcurl` / `libcurl` Defaults

* `Ezcurl.Config.default` inherits `libcurl`'s default `CURLOPT_HTTP_VERSION` (`HTTP_VERSION_2TLS` on modern `libcurl`), automatically negotiating HTTP/2 over HTTPS and falling back to HTTP/1.1 on S3/R2.
* **HTTP/3 is opt-in:** Enable via `~set_opts:(fun c -> Curl.set_httpversion c Curl.HTTP_VERSION_3)` (falls back cleanly to H2/H1.1 on modern `libcurl`).
* **Connection reuse:** One-shot `Ezcurl.get` creates and destroys a handle per call. Reuse a handle via `Ezcurl.make ()` + `~client` for sequential calls, or use `Ezcurl_lwt` / `Curl.Multi` for concurrent multiplexing (`CURLPIPE_MULTIPLEX` is on by default; set `Curl.set_pipewait c true` to coalesce cold-start bursts onto one HTTP/2 socket).
* **Verification:** Enable `Ezcurl.Config.(default |> verbose true)` and check stderr for `ALPN: server accepted h2` and `Re-using existing connection`.

---

## 3. Recommended Multi-Runtime SDK Architecture

### Core Architectural Decisions

1. **Explicit `Client.t` handle everywhere:** Pass a shared, pool-owning transport handle into GCP, AWS, GitHub, and Cloudflare SDK clients so TCP pools, TLS session caches, DNS caches, and shutdown lifecycles are shared across providers.
2. **Runtime-agnostic SDK core with zero-cost Eio direct style:** Place request signing (AWS SigV4, OAuth2/JWT refresh), retries (`Retry-After`, jitter), and pagination in a functor over a minimal `IO` signature (`type 'a t`, `bind`, `return`, `sleep`). Instantiate `type 'a t = 'a` (identity monad) for Eio and wrap the public Eio facade in direct style.
3. **Streaming request and response bodies:** Represent payloads as chunk streams rather than flat strings so large GCS/S3/R2 objects stay constant-memory.
4. **Default to a dedicated `Curl.Multi` worker thread, keep pure-OCaml `httpun` + `h2` pluggable:**
   * Avoid wiring `Curl.Multi.set_socket_function` directly into three separate OCaml event loops (fragile FD-ownership races around `POLL_REMOVE` and internal `libcurl` resolver pipes, plus no `cohttp-curl-eio`).
   * Instead, run **one dedicated OS thread** driving `Curl.Multi.poll` + `Curl.Multi.perform`, keeping all `libcurl` C state serialized and running TLS/HPACK/decompression off the OCaml runtime lock. Pair it with ~30-LOC shims for Lwt, Eio, and Async.
   * Keep the transport interface backend-agnostic so **`httpun` + `h2` + `gluten`** can be slotted in for zero-C-dependency builds or native full-duplex HTTP/2 streaming (e.g., AWS Bedrock/Transcribe).

### Rollout Plan

1. Lock down `Http_transport.S` (explicit `Client.t`, streaming bodies, cancellation, `Host_policy.t`).
2. Ship the **`Curl.Multi` worker backend** first with thin Eio, Lwt, and Async bridges for immediate pooled HTTP/1.1, multiplexed HTTP/2, and opt-in HTTP/3.
3. Add the **`httpun` + `h2` pure-OCaml pool backend** if pure-OCaml builds or native full-duplex HTTP/2 streaming become required—without changing any SDK code.

---

## 4. Shared Transport Interface (`http_transport.mli`)

```ocaml
(** http_transport.mli *)

module Method : sig
  type t =
    [ `GET | `POST | `PUT | `PATCH | `DELETE | `HEAD | `OPTIONS | `Other of string ]

  val to_string : t -> string
end

module Protocol : sig
  type t = [ `Http_1_1 | `Http_2 | `Http_3 ]
end

module Headers : sig
  (** Case-insensitive lookup, preserving order and duplicates (e.g. Set-Cookie). *)
  type t = (string * string) list

  val get : string -> t -> string option
  val get_all : string -> t -> string list
end

module Host_policy : sig
  type http_version =
    [ `Auto_h2    (** ALPN h2 + http/1.1 fallback *)
    | `Auto_h3    (** HTTP/3 with fallback to h2/h1.1 *)
    | `Http1_only (** Skip ALPN h2 (e.g. S3, R2) *)
    | `Http2_only (** Fail if h2 cannot be negotiated *)
    ]

  type t = {
    http_version : http_version;
    max_in_flight : int option;
        (** Per-host concurrent request cap enforced before hitting the wire. *)
    pipewait : bool;
        (** Wait for an in-flight handshake to multiplex H2 streams instead of
            opening parallel TCP sockets. *)
    serialize_mutations : bool;
        (** Allow at most one in-flight POST/PUT/PATCH/DELETE per host (GitHub). *)
    connect_timeout_ms : int;
    request_timeout_ms : int option;
    low_speed_limit : (int * int) option;
        (** [(bytes_per_sec, duration_sec)] abort threshold for stalled streams. *)
  }

  (** Ready-made presets for the four target clouds. *)
  val gcp : t             (* Auto_h2, pipewait=true,  max_in_flight=Some 90 *)
  val aws_standard : t    (* Http1_only, pipewait=false, max_in_flight=Some 64 *)
  val aws_streaming : t   (* Http2_only, pipewait=true,  max_in_flight=Some 32 *)
  val github : t          (* Auto_h2, pipewait=true,  max_in_flight=Some 8, serialize_mutations=true *)
  val cloudflare_rest : t (* Auto_h2, pipewait=true,  max_in_flight=Some 50 *)
  val cloudflare_r2 : t   (* Http1_only, pipewait=false, max_in_flight=Some 64 *)
end

type error =
  [ `Connect of string
  | `Timeout
  | `Tls of string
  | `Http2_stream of string
  | `Canceled
  | `Protocol of string
  | `Backend of int * string
  ]

module type IO = sig
  type 'a t
  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val sleep : float -> unit t
end

module type S = sig
  module IO : IO
  type 'a io = 'a IO.t

  (** Pool-owning client handle; share one per application/domain. *)
  type t

  (** Cooperative cancellation handle (Lwt/Async); Eio also honors fiber cancel. *)
  module Cancel : sig
    type t
    val create : unit -> t
    val cancel : t -> unit
  end

  module Body_out : sig
    type t =
      | Empty
      | String of string
          (** Fast path: sets Content-Length without streaming callbacks. *)
      | Stream of {
          length : int64 option;
              (** [None] uses Transfer-Encoding: chunked (H1.1) or H2 DATA frames. *)
          next : unit -> string option io;
        }
  end

  module Body_in : sig
    type t

    (** Pull next chunk; [None] on clean EOF. Raises/fails on transport abort. *)
    val next : t -> (string option, error) result io

    (** Discard remaining bytes so the underlying HTTP/1.1 connection can be reused. *)
    val drain : t -> unit io

    (** Abort the transfer early without draining (resets H2 stream / closes H1.1 socket). *)
    val close : t -> unit io

    val to_string :
      ?max_bytes:int -> t -> (string, [ error | `Too_large ]) result io
  end

  type request = {
    meth : Method.t;
    url : string;
    headers : Headers.t;
    body : Body_out.t;
  }

  type response = {
    status : int;
    protocol : Protocol.t;
    headers : Headers.t;
    body : Body_in.t;
  }

  type config = {
    default_policy : Host_policy.t;
    policy_for_host : string -> Host_policy.t;
    max_total_connections : int;
    follow_redirects : bool;
    ca_bundle : string option;
  }

  (** Resolves as soon as response headers arrive; caller MUST consume or close [body]. *)
  val request :
    t ->
    ?policy:Host_policy.t ->
    ?cancel:Cancel.t ->
    request ->
    (response, error) result io

  (** Scoped wrapper that always closes/drains [response.body] on return or exception. *)
  val with_response :
    t ->
    ?policy:Host_policy.t ->
    ?cancel:Cancel.t ->
    request ->
    (response -> 'a io) ->
    ('a, error) result io

  val close : t -> unit io
end
```

---

## 5. Backend 1: Dedicated `Curl.Multi` Worker Engine

### Key Implementation Details

* **OCaml-side per-host caps:** `CURLMOPT_MAX_HOST_CONNECTIONS` is global across all hosts on a multi handle. Enforcing `max_in_flight` and `serialize_mutations` in a per-host queue *before* `Curl.Multi.add` allows heterogeneous policies (e.g., GitHub capped at 8 + serialized mutations while S3/R2 opens 64 sockets and GCP runs 90 HTTP/2 streams).
* **Coalesced wake pipe:** `curl >= 0.10.0` exposes `extra_fds` on `Curl.Multi.poll`, enabling immediate wakeups from any OCaml domain without a custom C stub for `curl_multi_wakeup` (coalesced behind `wake_pending`).
* **Upload backpressure without `CURL_READFUNC_PAUSE`:** Because `ocurl`'s `set_readfunction` treats `""` as EOF, defer `Curl.Multi.add` until the first chunk arrives and call `Curl.pause easy [ PAUSE_SEND ]` while returning the last buffered non-empty chunk. Track `paused_recv` and `paused_send` separately so unpausing one direction never overwrites the other.

### Worker Implementation (`curl_worker.ml`)

```ocaml
(** curl_worker.ml -- runtime-agnostic Curl.Multi worker thread *)

open Http_transport

type transfer_id = int

(** Callbacks invoked ON THE WORKER THREAD.
    Runtime shims must make these non-blocking and thread-safe. *)
type callbacks = {
  on_headers : status:int -> protocol:Protocol.t -> headers:Headers.t -> unit;
  on_chunk : string -> unit;
  on_need_upload : unit -> unit;
  on_done : (unit, error) result -> unit;
}

type upload_init =
  | Up_empty
  | Up_string of string
  | Up_stream of { length : int64 option }

type submit_spec = {
  id : transfer_id;
  host : string;
  meth : Method.t;
  url : string;
  headers : Headers.t;
  upload : upload_init;
  policy : Host_policy.t;
  follow_redirects : bool;
  ca_bundle : string option;
  high_water_bytes : int;
  cb : callbacks;
}

type cmd =
  | Submit of submit_spec
  | Push_upload of transfer_id * string option (* None = EOF *)
  | Upload_error of transfer_id * error
  | Ack_recv_bytes of transfer_id * int        (* consumer drained N bytes *)
  | Cancel of transfer_id
  | Shutdown

type host_state = {
  mutable in_flight : int;
  mutable mutation_in_flight : bool;
  pending : submit_spec Queue.t;
}

type transfer = {
  spec : submit_spec;
  easy : Curl.t;
  mutable status : int;
  mutable cur_headers : Headers.t;
  mutable headers_sent : bool;
  mutable buffered_recv : int;
  mutable paused_recv : bool;
  up_chunks : (string * int) Queue.t;
  mutable up_eof : bool;
  mutable up_requested : bool;
  mutable paused_send : bool;
  mutable added_to_multi : bool;
}

type t = {
  cmd_mu : Mutex.t;
  cmds : cmd Queue.t;
  mutable wake_pending : bool;
  mutable closed : bool;
  wake_r : Unix.file_descr;
  wake_w : Unix.file_descr;
  next_id : int Atomic.t;
  thread : Thread.t;
}

let is_mutation = function
  | `POST | `PUT | `PATCH | `DELETE -> true
  | `GET | `HEAD | `OPTIONS | `Other _ -> false

let apply_pause tr =
  let flags =
    (if tr.paused_recv then [ Curl.PAUSE_RECV ] else [])
    @ (if tr.paused_send then [ Curl.PAUSE_SEND ] else [])
  in
  Curl.pause tr.easy flags

let wake t =
  if not t.wake_pending then begin
    t.wake_pending <- true;
    try ignore (Unix.single_write_substring t.wake_w "\x00" 0 1)
    with Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()
  end

let enqueue t cmd =
  Mutex.lock t.cmd_mu;
  let was_closed = t.closed in
  if not was_closed then begin
    Queue.push cmd t.cmds;
    wake t
  end;
  Mutex.unlock t.cmd_mu;
  not was_closed

let drain_wake_pipe wake_r =
  let buf = Bytes.create 64 in
  let rec loop () =
    match Unix.read wake_r buf 0 64 with
    | 0 -> ()
    | _ -> loop ()
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> ()
  in
  loop ()

let parse_header_line line =
  match String.index_opt line ':' with
  | None -> None
  | Some i ->
      let k = String.sub line 0 i |> String.trim in
      let v = String.sub line (i + 1) (String.length line - i - 1) |> String.trim in
      Some (k, v)

let protocol_of_easy easy : Protocol.t =
  match Curl.get_httpversion easy with
  | Curl.HTTP_VERSION_3 | Curl.HTTP_VERSION_3ONLY -> `Http_3
  | Curl.HTTP_VERSION_2 | Curl.HTTP_VERSION_2TLS | Curl.HTTP_VERSION_2_PRIOR_KNOWLEDGE -> `Http_2
  | _ -> `Http_1_1

let error_of_curl_code code easy : error =
  match code with
  | Curl.CURLE_OPERATION_TIMEOUTED -> `Timeout
  | Curl.CURLE_COULDNT_CONNECT | Curl.CURLE_COULDNT_RESOLVE_HOST ->
      `Connect (Curl.strerror code)
  | Curl.CURLE_SSL_CONNECT_ERROR | Curl.CURLE_SSL_CACERT
  | Curl.CURLE_PEER_FAILED_VERIFICATION ->
      `Tls (Curl.strerror code)
  | Curl.CURLE_HTTP2 | Curl.CURLE_HTTP2_STREAM ->
      `Http2_stream (Curl.strerror code)
  | _ ->
      `Backend (Curl.errno code, Curl.get_errorbuffer easy)

let emit_headers_once tr =
  if not tr.headers_sent then begin
    tr.headers_sent <- true;
    let status = Curl.get_httpcode tr.easy in
    let protocol = protocol_of_easy tr.easy in
    tr.spec.cb.on_headers ~status ~protocol ~headers:(List.rev tr.cur_headers)
  end

let configure_easy (spec : submit_spec) : transfer =
  let easy = Curl.init () in
  let tr = {
    spec; easy;
    status = 0; cur_headers = []; headers_sent = false;
    buffered_recv = 0; paused_recv = false;
    up_chunks = Queue.create (); up_eof = false;
    up_requested = false; paused_send = false;
    added_to_multi = false;
  } in
  Curl.set_nosignal easy true;
  Curl.set_url easy spec.url;
  Curl.set_customrequest easy (Method.to_string spec.meth);
  Curl.set_followlocation easy spec.follow_redirects;
  Curl.set_connecttimeoutms easy spec.policy.connect_timeout_ms;
  Option.iter (Curl.set_timeoutms easy) spec.policy.request_timeout_ms;
  Option.iter
    (fun (limit, secs) ->
      Curl.set_lowspeedlimit easy limit;
      Curl.set_lowspeedtime easy secs)
    spec.policy.low_speed_limit;
  Option.iter (Curl.set_cainfo easy) spec.ca_bundle;
  Curl.set_pipewait easy spec.policy.pipewait;
  (match spec.policy.http_version with
   | `Auto_h2 -> Curl.set_httpversion easy Curl.HTTP_VERSION_2TLS
   | `Auto_h3 -> Curl.set_httpversion easy Curl.HTTP_VERSION_3
   | `Http1_only -> Curl.set_httpversion easy Curl.HTTP_VERSION_1_1
   | `Http2_only -> Curl.set_httpversion easy Curl.HTTP_VERSION_2_PRIOR_KNOWLEDGE);
  Curl.set_httpheader easy
    (List.map (fun (k, v) -> k ^ ": " ^ v) spec.headers);

  (match spec.upload with
   | Up_empty ->
       if spec.meth = `HEAD then Curl.set_nobody easy true
   | Up_string s ->
       Curl.set_postfieldsize easy (String.length s);
       Curl.set_postfields easy s
   | Up_stream { length } ->
       Curl.set_upload easy true;
       Option.iter (Curl.set_infilesizelarge easy) length;
       Curl.set_readfunction easy (fun max_len ->
         if Queue.is_empty tr.up_chunks then
           ""
         else begin
           let chunk, off = Queue.peek tr.up_chunks in
           let avail = String.length chunk - off in
           let take = min max_len avail in
           let out =
             if off = 0 && take = avail then (ignore (Queue.pop tr.up_chunks); chunk)
             else if take = avail then (ignore (Queue.pop tr.up_chunks); String.sub chunk off take)
             else begin
               let rest = String.sub chunk (off + take) (avail - take) in
               ignore (Queue.pop tr.up_chunks);
               let tmp = Queue.create () in
               Queue.push (rest, 0) tmp;
               Queue.transfer tr.up_chunks tmp;
               Queue.transfer tmp tr.up_chunks;
               String.sub chunk off take
             end
           in
           if Queue.is_empty tr.up_chunks && not tr.up_eof then begin
             tr.paused_send <- true;
             apply_pause tr;
             if not tr.up_requested then begin
               tr.up_requested <- true;
               spec.cb.on_need_upload ()
             end
           end;
           out
         end));

  Curl.set_headerfunction easy (fun line ->
    let len = String.length line in
    if String.starts_with ~prefix:"HTTP/" line then begin
      tr.cur_headers <- [];
      tr.status <- (try Scanf.sscanf line "HTTP/%_s %d" Fun.id with _ -> 0)
    end else if line = "\r\n" || line = "\n" then begin
      let is_final =
        tr.status >= 200
        && not (spec.follow_redirects && tr.status >= 300 && tr.status < 400)
      in
      if is_final then emit_headers_once tr
    end else
      Option.iter (fun kv -> tr.cur_headers <- kv :: tr.cur_headers) (parse_header_line line);
    len);

  Curl.set_writefunction easy (fun chunk ->
    emit_headers_once tr;
    let n = String.length chunk in
    tr.buffered_recv <- tr.buffered_recv + n;
    spec.cb.on_chunk chunk;
    if tr.buffered_recv >= spec.high_water_bytes && not tr.paused_recv then begin
      tr.paused_recv <- true;
      apply_pause tr
    end;
    n);
  tr

let worker_loop t ~max_total_connections =
  let multi = Curl.Multi.create () in
  Curl.Multi.setopt multi (Curl.Multi.CURLMOPT_MAX_TOTAL_CONNECTIONS max_total_connections);
  let hosts : (string, host_state) Hashtbl.t = Hashtbl.create 32 in
  let by_id : (transfer_id, transfer) Hashtbl.t = Hashtbl.create 64 in
  let by_easy : (Curl.t, transfer) Hashtbl.t = Hashtbl.create 64 in

  let get_host h =
    match Hashtbl.find_opt hosts h with
    | Some s -> s
    | None ->
        let s = { in_flight = 0; mutation_in_flight = false; pending = Queue.create () } in
        Hashtbl.add hosts h s;
        s
  in

  let can_start (hs : host_state) (spec : submit_spec) =
    let cap_ok =
      match spec.policy.max_in_flight with
      | None -> true
      | Some max_n -> hs.in_flight < max_n
    in
    let mut_ok =
      not (spec.policy.serialize_mutations && is_mutation spec.meth && hs.mutation_in_flight)
    in
    cap_ok && mut_ok
  in

  let start_transfer hs spec =
    hs.in_flight <- hs.in_flight + 1;
    if is_mutation spec.meth then hs.mutation_in_flight <- true;
    let tr = configure_easy spec in
    Hashtbl.replace by_id spec.id tr;
    Hashtbl.replace by_easy tr.easy tr;
    match spec.upload with
    | Up_stream _ ->
        tr.up_requested <- true;
        spec.cb.on_need_upload ()
    | Up_empty | Up_string _ ->
        Curl.Multi.add multi tr.easy;
        tr.added_to_multi <- true
  in

  let drain_host_pending host =
    match Hashtbl.find_opt hosts host with
    | None -> ()
    | Some hs ->
        let rec scan () =
          if not (Queue.is_empty hs.pending) then
            let spec = Queue.peek hs.pending in
            if can_start hs spec then begin
              ignore (Queue.pop hs.pending);
              start_transfer hs spec;
              scan ()
            end
        in
        scan ()
  in

  let finish_transfer tr result =
    Hashtbl.remove by_id tr.spec.id;
    Hashtbl.remove by_easy tr.easy;
    if tr.added_to_multi then begin
      (try Curl.Multi.remove multi tr.easy with _ -> ());
      tr.added_to_multi <- false
    end;
    Curl.cleanup tr.easy;
    let hs = get_host tr.spec.host in
    hs.in_flight <- max 0 (hs.in_flight - 1);
    if is_mutation tr.spec.meth then hs.mutation_in_flight <- false;
    tr.spec.cb.on_done result;
    drain_host_pending tr.spec.host
  in

  let running = ref true in
  while !running do
    let batch = Queue.create () in
    Mutex.lock t.cmd_mu;
    Queue.transfer t.cmds batch;
    t.wake_pending <- false;
    Mutex.unlock t.cmd_mu;
    drain_wake_pipe t.wake_r;

    Queue.iter (function
      | Shutdown ->
          running := false
      | Submit spec ->
          let hs = get_host spec.host in
          if Queue.is_empty hs.pending && can_start hs spec then
            start_transfer hs spec
          else
            Queue.push spec hs.pending
      | Push_upload (id, chunk_opt) ->
          (match Hashtbl.find_opt by_id id with
           | None -> ()
           | Some tr ->
               tr.up_requested <- false;
               (match chunk_opt with
                | Some s when String.length s > 0 -> Queue.push (s, 0) tr.up_chunks
                | Some _ ->
                    tr.up_requested <- true;
                    tr.spec.cb.on_need_upload ()
                | None -> tr.up_eof <- true);
               if (not (Queue.is_empty tr.up_chunks) || tr.up_eof) then begin
                 if not tr.added_to_multi then begin
                   Curl.Multi.add multi tr.easy;
                   tr.added_to_multi <- true
                 end else if tr.paused_send then begin
                   tr.paused_send <- false;
                   apply_pause tr
                 end
               end)
      | Upload_error (id, err) ->
          Option.iter (fun tr -> finish_transfer tr (Error err)) (Hashtbl.find_opt by_id id)
      | Ack_recv_bytes (id, n) ->
          (match Hashtbl.find_opt by_id id with
           | None -> ()
           | Some tr ->
               tr.buffered_recv <- max 0 (tr.buffered_recv - n);
               let low_water = tr.spec.high_water_bytes / 4 in
               if tr.paused_recv && tr.buffered_recv <= low_water then begin
                 tr.paused_recv <- false;
                 apply_pause tr
               end)
      | Cancel id ->
          (match Hashtbl.find_opt by_id id with
           | Some tr -> finish_transfer tr (Error `Canceled)
           | None ->
               Hashtbl.iter (fun _ hs ->
                 let kept = Queue.create () in
                 Queue.iter (fun s ->
                   if s.id = id then s.cb.on_done (Error `Canceled)
                   else Queue.push s kept) hs.pending;
                 Queue.transfer kept hs.pending
               ) hosts)
    ) batch;

    if !running then begin
      ignore (Curl.Multi.perform multi);
      let rec reap () =
        match Curl.Multi.remove_finished multi with
        | None -> ()
        | Some (easy, code) ->
            (match Hashtbl.find_opt by_easy easy with
             | None -> ()
             | Some tr ->
                 tr.added_to_multi <- false;
                 let res =
                   if code = Curl.CURLE_OK then (emit_headers_once tr; Ok ())
                   else Error (error_of_curl_code code easy)
                 in
                 finish_transfer tr res);
            reap ()
      in
      reap ();
      (* Adjust extra_fds constructor to match installed curl >= 0.10.0 curl.mli *)
      ignore (Curl.Multi.poll ~extra_fds:[| (t.wake_r, [ Curl.Multi.WAITFD_IN ]) |] multi 1000)
    end
  done;

  Hashtbl.iter (fun _ tr ->
    if tr.added_to_multi then (try Curl.Multi.remove multi tr.easy with _ -> ());
    Curl.cleanup tr.easy;
    tr.spec.cb.on_done (Error `Canceled)
  ) by_id;
  Curl.Multi.cleanup multi;
  Unix.close t.wake_r;
  Unix.close t.wake_w

let create ~max_total_connections =
  let wake_r, wake_w = Unix.pipe ~cloexec:true () in
  Unix.set_nonblock wake_r;
  Unix.set_nonblock wake_w;
  let rec t = {
    cmd_mu = Mutex.create ();
    cmds = Queue.create ();
    wake_pending = false;
    closed = false;
    wake_r; wake_w;
    next_id = Atomic.make 1;
    thread = Thread.self ();
  } in
  let thread = Thread.create (fun () -> worker_loop t ~max_total_connections) () in
  { t with thread }
```

### Runtime Bridges for `Curl_worker`

| Runtime | Completion / Chunk Delivery | Cancellation Hook |
| :--- | :--- | :--- |
| **Eio** | Direct `Eio.Promise.resolve` and `Eio.Stream.add` (safe across domains/threads) | Catch `Eio.Cancel.Cancelled` and enqueue `Cancel id` |
| **Lwt** | Single per-client `Lwt_unix.make_notification` draining a mutex-protected thunk queue | Enqueue `Cancel id` on `Cancel.t` / `Lwt.on_cancel` |
| **Async** | Coalesced `Async.Thread_safe.enqueue_external_job` / `run_in_async_exn` filling `Ivar.t` & `Pipe.write_without_pushback` | Enqueue `Cancel id` on `Cancel.t` / timeout |

```ocaml
(** Eio bridge excerpt *)
let submit_eio worker ~sw ~upload_trigger spec_fn =
  let id = Atomic.fetch_and_add worker.Curl_worker.next_id 1 in
  let hdr_p, hdr_u = Eio.Promise.create () in
  let chunks = Eio.Stream.create max_int in
  let hdr_resolved = Atomic.make false in

  let cb : Curl_worker.callbacks = {
    on_headers = (fun ~status ~protocol ~headers ->
      if Atomic.compare_and_set hdr_resolved false true then
        Eio.Promise.resolve hdr_u (Ok (status, protocol, headers)));
    on_chunk = (fun s -> Eio.Stream.add chunks (`Chunk s));
    on_need_upload = (fun () -> Eio.Stream.add upload_trigger ());
    on_done = (fun res ->
      if Atomic.compare_and_set hdr_resolved false true then
        Eio.Promise.resolve hdr_u
          (match res with Error e -> Error e | Ok () -> Error (`Protocol "empty response"));
      Eio.Stream.add chunks (`Done res));
  } in
  ignore (Curl_worker.enqueue worker (Curl_worker.Submit (spec_fn ~id ~cb)));
  try
    match Eio.Promise.await hdr_p with
    | Error _ as e -> e
    | Ok (status, protocol, headers) ->
        let body = make_eio_body ~worker ~id ~chunks in
        Ok { Http_transport.status; protocol; headers; body }
  with
  | Eio.Cancel.Cancelled _ as exn ->
      ignore (Curl_worker.enqueue worker (Curl_worker.Cancel id));
      raise exn
```

```ocaml
(** Shared per-client Lwt notification dispatcher *)
let make_lwt_dispatcher () =
  let mu = Mutex.create () in
  let q = Queue.create () in
  let armed = ref false in
  let drain () =
    let batch = Queue.create () in
    Mutex.lock mu;
    Queue.transfer q batch;
    armed := false;
    Mutex.unlock mu;
    Queue.iter (fun f -> f ()) batch
  in
  let notif = Lwt_unix.make_notification ~once:false drain in
  let dispatch f =
    Mutex.lock mu;
    Queue.push f q;
    let should_notify = not !armed in
    if should_notify then armed := true;
    Mutex.unlock mu;
    if should_notify then Lwt_unix.send_notification notif
  in
  (dispatch, fun () -> Lwt_unix.stop_notification notif)
```

### Operational Caveats (`libcurl`)

* **HTTP/2 pause buffering:** Pausing one HTTP/2 stream while sibling streams stay active causes `libcurl` to keep reading the socket, buffering up to **10 MiB** in C memory for the paused stream before flow control stalls the peer. Close unwanted streams promptly.
* **Callback allocation tuning:** `ocurl` allocates a `string` per chunk (default 16 KiB). Raising `CURLOPT_BUFFERSIZE` to 128–256 KiB lowers callback and runtime-lock frequency for large GCS/S3/R2 transfers.
* **Keep-alive preservation:** `Body_in.close` aborts the easy handle (cheap HTTP/2 stream reset, but closes an HTTP/1.1 socket). Prefer `Body_in.drain` for short error bodies on S3/R2.

---

## 6. Backend 2: Pure-OCaml Host-Keyed Pool (`httpun` + `h2`)

Factoring runtime primitives and ALPN dialing into a small `RUNTIME` module type lets a single functor `Pure_pool.Make (R : RUNTIME) : Http_transport.S` serve Lwt, Eio, and Async.

### Structural Advantages over `libcurl`

* **Pull-driven backpressure:** Calling `Body.Reader.schedule_read` strictly inside `Body_in.next` propagates backpressure directly into HTTP/2 flow control and TCP receive windows with zero unbounded buffering.
* **Native full-duplex streaming:** `H2.Body.Writer` and `H2.Body.Reader` operate concurrently on the same stream, matching AWS Bedrock/Transcribe/Kinesis event streams naturally.

### Runtime & Dialer Boundary (`pure_runtime.mli`)

```ocaml
(** pure_runtime.mli *)

open Http_transport

type h1_conn = {
  request :
    flush_headers_immediately:bool ->
    Httpun.Request.t ->
    error_handler:(Httpun.Client_connection.error -> unit) ->
    response_handler:(Httpun.Response.t -> Httpun.Body.Reader.t -> unit) ->
    Httpun.Body.Writer.t;
  is_closed : unit -> bool;
  shutdown : unit -> unit;
}

type h2_conn = {
  request :
    flush_headers_immediately:bool ->
    H2.Request.t ->
    error_handler:(H2.Client_connection.error -> unit) ->
    response_handler:(H2.Response.t -> H2.Body.Reader.t -> unit) ->
    H2.Body.Writer.t;
  is_closed : unit -> bool;
  shutdown : unit -> unit;
}

type dialed =
  | H1 of h1_conn
  | H2 of h2_conn

module type RUNTIME = sig
  module IO : IO

  module Mutex : sig
    type t
    val create : unit -> t
    val protect : t -> (unit -> 'a) -> 'a
  end

  module Ivar : sig
    type 'a t
    val create : unit -> 'a t
    val fill_if_empty : 'a t -> 'a -> unit
    val read : 'a t -> 'a IO.t
  end

  type scope
  val async : scope -> (unit -> unit IO.t) -> unit
  val protect : finally:(unit -> unit IO.t) -> (unit -> 'a IO.t) -> 'a IO.t
  val with_timeout_ms : int -> (unit -> 'a IO.t) -> ('a, [ `Timeout ]) result IO.t
  val monotonic_now_s : unit -> float

  val dial :
    scope ->
    scheme:string ->
    host:string ->
    port:int ->
    alpn:string list ->
    ca_bundle:string option ->
    connect_timeout_ms:int ->
    on_h2_error:(H2.Client_connection.error -> unit) ->
    (dialed, error) result IO.t
end
```

### Shared Host-Keyed Pool & Streaming Engine (`pure_pool.ml`)

```ocaml
(** pure_pool.ml -- implements Http_transport.S over httpun + h2 *)

open Http_transport
open Pure_runtime

module Make (R : RUNTIME) : sig
  include S with module IO = R.IO
  val create : scope:R.scope -> config -> t
end = struct
  module IO = R.IO
  type 'a io = 'a IO.t

  let ( let* ) = IO.bind
  let return = IO.return

  module Cancel = struct
    type t = {
      mu : R.Mutex.t;
      mutable canceled : bool;
      mutable hooks : (unit -> unit) list;
    }

    let create () = { mu = R.Mutex.create (); canceled = false; hooks = [] }

    let on_cancel t f =
      let already =
        R.Mutex.protect t.mu (fun () ->
          if t.canceled then true
          else (t.hooks <- f :: t.hooks; false))
      in
      if already then f ()

    let cancel t =
      let hooks =
        R.Mutex.protect t.mu (fun () ->
          if t.canceled then []
          else (t.canceled <- true; let hs = t.hooks in t.hooks <- []; hs))
      in
      List.iter (fun f -> try f () with _ -> ()) hooks
  end

  module Body_out = struct
    type t =
      | Empty
      | String of string
      | Stream of {
          length : int64 option;
          next : unit -> string option io;
        }
  end

  module Body_in = struct
    type ops = {
      schedule_read :
        on_eof:(unit -> unit) ->
        on_read:(Bigstringaf.t -> off:int -> len:int -> unit) ->
        unit;
      close_reader : unit -> unit;
    }

    type t = {
      mu : R.Mutex.t;
      ops : ops;
      on_eof_release : unit -> unit;
      on_abort_release : unit -> unit;
      mutable eof : bool;
      mutable closed : bool;
      mutable err : error option;
      mutable waiter : (string option, error) result R.Ivar.t option;
    }

    let create ~ops ~on_eof_release ~on_abort_release =
      { mu = R.Mutex.create (); ops; on_eof_release; on_abort_release;
        eof = false; closed = false; err = None; waiter = None }

    let fail_with b err =
      let w, do_abort =
        R.Mutex.protect b.mu (fun () ->
          if b.eof || b.closed || Option.is_some b.err then (None, false)
          else begin
            b.err <- Some err;
            let w = b.waiter in
            b.waiter <- None;
            (w, true)
          end)
      in
      if do_abort then begin
        b.ops.close_reader ();
        b.on_abort_release ()
      end;
      Option.iter (fun iv -> R.Ivar.fill_if_empty iv (Error err)) w

    let next b =
      let action =
        R.Mutex.protect b.mu (fun () ->
          match b.err with
          | Some e -> `Immediate (Error e)
          | None when b.eof || b.closed -> `Immediate (Ok None)
          | None ->
              let iv = R.Ivar.create () in
              b.waiter <- Some iv;
              `Schedule iv)
      in
      match action with
      | `Immediate res -> return res
      | `Schedule iv ->
          b.ops.schedule_read
            ~on_eof:(fun () ->
              let w, do_release =
                R.Mutex.protect b.mu (fun () ->
                  if b.eof || b.closed || Option.is_some b.err then (None, false)
                  else begin
                    b.eof <- true;
                    let w = b.waiter in
                    b.waiter <- None;
                    (w, true)
                  end)
              in
              if do_release then b.on_eof_release ();
              Option.iter (fun iv -> R.Ivar.fill_if_empty iv (Ok None)) w)
            ~on_read:(fun bs ~off ~len ->
              let s = Bigstringaf.substring bs ~off ~len in
              let w =
                R.Mutex.protect b.mu (fun () ->
                  let w = b.waiter in
                  b.waiter <- None;
                  w)
              in
              Option.iter (fun iv -> R.Ivar.fill_if_empty iv (Ok (Some s))) w);
          R.Ivar.read iv

    let close b =
      let w, do_abort =
        R.Mutex.protect b.mu (fun () ->
          if b.eof || b.closed || Option.is_some b.err then (None, false)
          else begin
            b.closed <- true;
            let w = b.waiter in
            b.waiter <- None;
            (w, true)
          end)
      in
      if do_abort then begin
        b.ops.close_reader ();
        b.on_abort_release ()
      end;
      Option.iter (fun iv -> R.Ivar.fill_if_empty iv (Ok None)) w;
      return ()

    let rec drain b =
      let* chunk = next b in
      match chunk with
      | Ok (Some _) -> drain b
      | Ok None | Error _ -> return ()

    let to_string ?(max_bytes = 64 * 1024 * 1024) b =
      let buf = Buffer.create 4096 in
      let rec loop () =
        let* r = next b in
        match r with
        | Error e -> return (Error (e :> [ error | `Too_large ]))
        | Ok None -> return (Ok (Buffer.contents buf))
        | Ok (Some s) ->
            if Buffer.length buf + String.length s > max_bytes then
              let* () = close b in
              return (Error `Too_large)
            else begin
              Buffer.add_string buf s;
              loop ()
            end
      in
      loop ()
  end

  type request = {
    meth : Method.t;
    url : string;
    headers : Headers.t;
    body : Body_out.t;
  }

  type response = {
    status : int;
    protocol : Protocol.t;
    headers : Headers.t;
    body : Body_in.t;
  }

  type config = {
    default_policy : Host_policy.t;
    policy_for_host : string -> Host_policy.t;
    max_total_connections : int;
    follow_redirects : bool;
    ca_bundle : string option;
  }

  type host_key = string * string * int

  type h1_idle_entry = {
    conn : h1_conn;
    last_used_s : float;
  }

  type h2_entry = {
    conn : h2_conn;
    mutable active_streams : int;
    mutable draining : bool;
  }

  type waiter = {
    is_mut : bool;
    policy : Host_policy.t;
    ready : unit R.Ivar.t;
  }

  type host_state = {
    mutable in_flight : int;
    mutable mutation_in_flight : bool;
    waiters : waiter Queue.t;
    mutable known_proto : [ `Unknown | `H1 | `H2 ];
    h1_idle : h1_idle_entry Stack.t;
    mutable h2_conns : h2_entry list;
    mutable dialing_h2 : (h2_entry, error) result R.Ivar.t option;
  }

  type t = {
    scope : R.scope;
    cfg : config;
    mu : R.Mutex.t;
    hosts : (host_key, host_state) Hashtbl.t;
    mutable total_conns : int;
    mutable closed : bool;
    max_streams_per_h2 : int;
    idle_timeout_s : float;
  }

  let create ~scope cfg =
    { scope; cfg; mu = R.Mutex.create ();
      hosts = Hashtbl.create 32;
      total_conns = 0; closed = false;
      max_streams_per_h2 = 90;
      idle_timeout_s = 60.0 }

  let is_mutation = function
    | `POST | `PUT | `PATCH | `DELETE -> true
    | `GET | `HEAD | `OPTIONS | `Other _ -> false

  let is_idempotent = function
    | `GET | `HEAD | `PUT | `DELETE | `OPTIONS -> true
    | `POST | `PATCH | `Other _ -> false

  let get_host_locked t key =
    match Hashtbl.find_opt t.hosts key with
    | Some hs -> hs
    | None ->
        let hs = {
          in_flight = 0; mutation_in_flight = false;
          waiters = Queue.create ();
          known_proto = `Unknown;
          h1_idle = Stack.create ();
          h2_conns = [];
          dialing_h2 = None;
        } in
        Hashtbl.add t.hosts key hs;
        hs

  let can_enter_locked hs ~(policy : Host_policy.t) ~is_mut =
    let cap_ok =
      match policy.max_in_flight with
      | None -> true
      | Some n -> hs.in_flight < n
    in
    let mut_ok = not (policy.serialize_mutations && is_mut && hs.mutation_in_flight) in
    cap_ok && mut_ok

  let acquire_slot t key ~policy ~is_mut =
    let wait_iv =
      R.Mutex.protect t.mu (fun () ->
        let hs = get_host_locked t key in
        if Queue.is_empty hs.waiters && can_enter_locked hs ~policy ~is_mut then begin
          hs.in_flight <- hs.in_flight + 1;
          if is_mut then hs.mutation_in_flight <- true;
          None
        end else begin
          let iv = R.Ivar.create () in
          Queue.push { is_mut; policy; ready = iv } hs.waiters;
          Some iv
        end)
    in
    match wait_iv with
    | None -> return ()
    | Some iv -> R.Ivar.read iv

  let release_slot t key ~is_mut =
    let to_wake =
      R.Mutex.protect t.mu (fun () ->
        let hs = get_host_locked t key in
        hs.in_flight <- max 0 (hs.in_flight - 1);
        if is_mut then hs.mutation_in_flight <- false;
        let rec pop_ready acc =
          if Queue.is_empty hs.waiters then List.rev acc
          else
            let w = Queue.peek hs.waiters in
            if can_enter_locked hs ~policy:w.policy ~is_mut:w.is_mut then begin
              ignore (Queue.pop hs.waiters);
              hs.in_flight <- hs.in_flight + 1;
              if w.is_mut then hs.mutation_in_flight <- true;
              pop_ready (w.ready :: acc)
            end else List.rev acc
        in
        pop_ready [])
    in
    List.iter (fun iv -> R.Ivar.fill_if_empty iv ()) to_wake

  let evict_one_idle_h1_locked t =
    let oldest = ref None in
    Hashtbl.iter (fun _key hs ->
      if not (Stack.is_empty hs.h1_idle) then begin
        let e = Stack.top hs.h1_idle in
        match !oldest with
        | None -> oldest := Some (hs, e.last_used_s)
        | Some (_, ts) when e.last_used_s < ts -> oldest := Some (hs, e.last_used_s)
        | _ -> ()
      end) t.hosts;
    match !oldest with
    | None -> ()
    | Some (hs, _) ->
        let e = Stack.pop hs.h1_idle in
        t.total_conns <- max 0 (t.total_conns - 1);
        e.conn.shutdown ()

  let pop_live_h1_locked t hs =
    let now = R.monotonic_now_s () in
    let rec loop () =
      match Stack.pop_opt hs.h1_idle with
      | None -> None
      | Some e ->
          if e.conn.is_closed () || now -. e.last_used_s > t.idle_timeout_s then begin
            t.total_conns <- max 0 (t.total_conns - 1);
            e.conn.shutdown ();
            loop ()
          end else Some e.conn
    in
    loop ()

  let pick_h2_locked t hs =
    hs.h2_conns <-
      List.filter (fun e -> not (e.draining || e.conn.is_closed ())) hs.h2_conns;
    let best =
      List.fold_left (fun acc e ->
        if e.active_streams >= t.max_streams_per_h2 then acc
        else match acc with
          | None -> Some e
          | Some b when e.active_streams < b.active_streams -> Some e
          | _ -> acc
      ) None hs.h2_conns
    in
    Option.iter (fun e -> e.active_streams <- e.active_streams + 1) best;
    best

  let alpn_of_policy ~scheme (p : Host_policy.t) =
    if scheme <> "https" then []
    else match p.http_version with
      | `Auto_h2 | `Auto_h3 -> [ "h2"; "http/1.1" ]
      | `Http1_only -> [ "http/1.1" ]
      | `Http2_only -> [ "h2" ]

  let rec acquire_conn t ((scheme, host, port) as key) (policy : Host_policy.t) =
    let decision =
      R.Mutex.protect t.mu (fun () ->
        if t.closed then `Closed
        else
          let hs = get_host_locked t key in
          match policy.http_version with
          | `Http1_only ->
              (match pop_live_h1_locked t hs with
               | Some c -> `Reuse_h1 c
               | None -> `Dial_direct)
          | `Auto_h2 | `Auto_h3 | `Http2_only ->
              (match pick_h2_locked t hs with
               | Some e -> `Reuse_h2 e
               | None ->
                   (match hs.known_proto, pop_live_h1_locked t hs with
                    | `H1, Some c when policy.http_version <> `Http2_only -> `Reuse_h1 c
                    | _ ->
                        match hs.dialing_h2 with
                        | Some iv when policy.pipewait -> `Await_h2_dial iv
                        | None when policy.pipewait && hs.known_proto <> `H1 ->
                            let iv = R.Ivar.create () in
                            hs.dialing_h2 <- Some iv;
                            `Dial_h2_leader iv
                        | _ -> `Dial_direct)))
    in
    match decision with
    | `Closed -> return (Error `Canceled)
    | `Reuse_h1 c -> return (Ok (`H1 (c, true)))
    | `Reuse_h2 e -> return (Ok (`H2 e))
    | `Await_h2_dial iv ->
        let* r = R.Ivar.read iv in
        (match r with
         | Ok _ -> acquire_conn t key policy
         | Error _ as e -> return e)
    | `Dial_h2_leader iv ->
        let* res = dial_fresh t key policy in
        R.Mutex.protect t.mu (fun () ->
          let hs = get_host_locked t key in
          hs.dialing_h2 <- None);
        (match res with
         | Ok (`H2 e) ->
             R.Ivar.fill_if_empty iv (Ok e);
             return (Ok (`H2 e))
         | Ok (`H1 _ as h1) ->
             R.Ivar.fill_if_empty iv (Error (`Protocol "downgraded_to_h1"));
             return (Ok h1)
         | Error err ->
             R.Ivar.fill_if_empty iv (Error err);
             return (Error err))
    | `Dial_direct ->
        dial_fresh t key policy

  and dial_fresh t ((scheme, host, port) as key) (policy : Host_policy.t) =
    R.Mutex.protect t.mu (fun () ->
      if t.total_conns >= t.cfg.max_total_connections then evict_one_idle_h1_locked t;
      t.total_conns <- t.total_conns + 1);
    let h2_ref = ref None in
    let on_h2_error _err =
      R.Mutex.protect t.mu (fun () ->
        Option.iter (fun e -> e.draining <- true) !h2_ref)
    in
    let* dialed =
      R.dial t.scope ~scheme ~host ~port
        ~alpn:(alpn_of_policy ~scheme policy)
        ~ca_bundle:t.cfg.ca_bundle
        ~connect_timeout_ms:policy.connect_timeout_ms
        ~on_h2_error
    in
    match dialed with
    | Error err ->
        R.Mutex.protect t.mu (fun () -> t.total_conns <- max 0 (t.total_conns - 1));
        return (Error err)
    | Ok (H1 c) ->
        R.Mutex.protect t.mu (fun () ->
          let hs = get_host_locked t key in
          hs.known_proto <- `H1);
        return (Ok (`H1 (c, false)))
    | Ok (H2 c) ->
        let e = { conn = c; active_streams = 1; draining = false } in
        h2_ref := Some e;
        R.Mutex.protect t.mu (fun () ->
          let hs = get_host_locked t key in
          hs.known_proto <- `H2;
          hs.h2_conns <- e :: hs.h2_conns);
        return (Ok (`H2 e))

  let pump_body_out ~scope ~write_string ~flush ~close ~is_closed = function
    | Body_out.Empty -> close ()
    | Body_out.String s ->
        if String.length s > 0 then write_string s;
        close ()
    | Body_out.Stream { next; _ } ->
        R.async scope (fun () ->
          let rec loop () =
            if is_closed () then return ()
            else
              let* chunk = next () in
              match chunk with
              | None ->
                  if not (is_closed ()) then close ();
                  return ()
              | Some "" -> loop ()
              | Some s ->
                  if is_closed () then return ()
                  else begin
                    write_string s;
                    let iv = R.Ivar.create () in
                    flush (fun () -> R.Ivar.fill_if_empty iv ());
                    let* () = R.Ivar.read iv in
                    loop ()
                  end
          in
          loop ())

  let exec_h1 t key (c : h1_conn) ~host_hdr ~target ~release_host_slot ?cancel (req : request) =
    let released = Atomic.make false in
    let finish ~reusable =
      if Atomic.compare_and_set released false true then begin
        let can_reuse = reusable && not (c.is_closed ()) in
        R.Mutex.protect t.mu (fun () ->
          if can_reuse && not t.closed then begin
            let hs = get_host_locked t key in
            Stack.push { conn = c; last_used_s = R.monotonic_now_s () } hs.h1_idle
          end else begin
            t.total_conns <- max 0 (t.total_conns - 1);
            c.shutdown ()
          end);
        release_host_slot ()
      end
    in
    let headers =
      let base = ("Host", host_hdr) :: req.headers in
      match req.body with
      | Body_out.Empty -> base
      | Body_out.String s -> ("Content-Length", string_of_int (String.length s)) :: base
      | Body_out.Stream { length = Some n; _ } -> ("Content-Length", Int64.to_string n) :: base
      | Body_out.Stream { length = None; _ } -> ("Transfer-Encoding", "chunked") :: base
    in
    let h1_req =
      Httpun.Request.create
        ~headers:(Httpun.Headers.of_list headers)
        (Httpun.Method.of_string (Method.to_string req.meth))
        target
    in
    let hdr_iv = R.Ivar.create () in
    let body_ref = ref None in

    let error_handler (err : Httpun.Client_connection.error) =
      let e : error =
        match err with
        | `Malformed_response msg -> `Protocol msg
        | `Invalid_response_body_length _ -> `Protocol "invalid content-length"
        | `Exn exn -> `Connect (Printexc.to_string exn)
      in
      (match !body_ref with
       | Some b -> Body_in.fail_with b e
       | None ->
           finish ~reusable:false;
           R.Ivar.fill_if_empty hdr_iv (Error e))
    in
    let response_handler (resp : Httpun.Response.t) (reader : Httpun.Body.Reader.t) =
      let resp_headers = Httpun.Headers.to_list resp.headers in
      let server_closes =
        match Headers.get "connection" resp_headers with
        | Some v -> String.lowercase_ascii v = "close"
        | None -> false
      in
      let ops : Body_in.ops = {
        schedule_read = (fun ~on_eof ~on_read ->
          Httpun.Body.Reader.schedule_read reader ~on_eof ~on_read);
        close_reader = (fun () -> Httpun.Body.Reader.close reader);
      } in
      let b =
        Body_in.create ~ops
          ~on_eof_release:(fun () -> finish ~reusable:(not server_closes))
          ~on_abort_release:(fun () -> finish ~reusable:false)
      in
      body_ref := Some b;
      R.Ivar.fill_if_empty hdr_iv
        (Ok {
          status = Httpun.Status.to_code resp.status;
          protocol = `Http_1_1;
          headers = resp_headers;
          body = b;
        })
    in
    let writer =
      c.request ~flush_headers_immediately:true h1_req ~error_handler ~response_handler
    in
    Option.iter (fun tok ->
      Cancel.on_cancel tok (fun () ->
        Httpun.Body.Writer.close writer;
        match !body_ref with
        | Some b -> Body_in.fail_with b `Canceled
        | None ->
            finish ~reusable:false;
            R.Ivar.fill_if_empty hdr_iv (Error `Canceled))
    ) cancel;
    pump_body_out ~scope:t.scope
      ~write_string:(Httpun.Body.Writer.write_string writer)
      ~flush:(fun cb -> Httpun.Body.Writer.flush writer (fun _ -> cb ()))
      ~close:(fun () -> Httpun.Body.Writer.close writer)
      ~is_closed:(fun () -> Httpun.Body.Writer.is_closed writer)
      req.body;
    R.Ivar.read hdr_iv

  let strip_h1_only_headers hs =
    List.filter_map (fun (k, v) ->
      match String.lowercase_ascii k with
      | "connection" | "keep-alive" | "transfer-encoding" | "upgrade" | "proxy-connection" -> None
      | kl -> Some (kl, v)) hs

  let exec_h2 t key (e : h2_entry) ~scheme ~host_hdr ~target ~release_host_slot ?cancel (req : request) =
    let released = Atomic.make false in
    let release_stream () =
      if Atomic.compare_and_set released false true then begin
        R.Mutex.protect t.mu (fun () ->
          e.active_streams <- max 0 (e.active_streams - 1);
          if (e.draining || e.conn.is_closed ()) && e.active_streams = 0 then begin
            let hs = get_host_locked t key in
            hs.h2_conns <- List.filter (fun x -> x != e) hs.h2_conns;
            t.total_conns <- max 0 (t.total_conns - 1);
            e.conn.shutdown ()
          end);
        release_host_slot ()
      end
    in
    let headers =
      let base = ("host", host_hdr) :: strip_h1_only_headers req.headers in
      match req.body with
      | Body_out.String s -> ("content-length", string_of_int (String.length s)) :: base
      | Body_out.Stream { length = Some n; _ } -> ("content-length", Int64.to_string n) :: base
      | Body_out.Empty | Body_out.Stream { length = None; _ } -> base
    in
    let h2_req =
      H2.Request.create ~scheme
        ~headers:(H2.Headers.of_list headers)
        (H2.Method.of_string (Method.to_string req.meth))
        target
    in
    let hdr_iv = R.Ivar.create () in
    let body_ref = ref None in

    let error_handler (err : H2.Client_connection.error) =
      let mapped : error =
        match err with
        | `Protocol_error (_, msg) -> `Http2_stream msg
        | `Malformed_response msg -> `Protocol msg
        | `Invalid_response_body_length _ -> `Protocol "invalid content-length"
        | `Exn exn -> `Http2_stream (Printexc.to_string exn)
      in
      (match !body_ref with
       | Some b -> Body_in.fail_with b mapped
       | None ->
           release_stream ();
           R.Ivar.fill_if_empty hdr_iv (Error mapped))
    in
    let response_handler (resp : H2.Response.t) (reader : H2.Body.Reader.t) =
      let ops : Body_in.ops = {
        schedule_read = (fun ~on_eof ~on_read ->
          H2.Body.Reader.schedule_read reader ~on_eof ~on_read);
        close_reader = (fun () -> H2.Body.Reader.close reader);
      } in
      let b =
        Body_in.create ~ops
          ~on_eof_release:release_stream
          ~on_abort_release:release_stream
      in
      body_ref := Some b;
      R.Ivar.fill_if_empty hdr_iv
        (Ok {
          status = H2.Status.to_code resp.status;
          protocol = `Http_2;
          headers = H2.Headers.to_list resp.headers;
          body = b;
        })
    in
    let writer =
      e.conn.request ~flush_headers_immediately:true h2_req ~error_handler ~response_handler
    in
    Option.iter (fun tok ->
      Cancel.on_cancel tok (fun () ->
        H2.Body.Writer.close writer;
        match !body_ref with
        | Some b -> Body_in.fail_with b `Canceled
        | None ->
            release_stream ();
            R.Ivar.fill_if_empty hdr_iv (Error `Canceled))
    ) cancel;
    pump_body_out ~scope:t.scope
      ~write_string:(H2.Body.Writer.write_string writer)
      ~flush:(fun cb -> H2.Body.Writer.flush writer (fun _ -> cb ()))
      ~close:(fun () -> H2.Body.Writer.close writer)
      ~is_closed:(fun () -> H2.Body.Writer.is_closed writer)
      req.body;
    R.Ivar.read hdr_iv

  let parse_url url =
    let uri = Uri.of_string url in
    let scheme = Option.value ~default:"https" (Uri.scheme uri) in
    let host = Option.value ~default:"" (Uri.host uri) in
    let port =
      match Uri.port uri with
      | Some p -> p
      | None -> if scheme = "https" then 443 else 80
    in
    let host_hdr =
      if (scheme = "https" && port = 443) || (scheme = "http" && port = 80) then host
      else Printf.sprintf "%s:%d" host port
    in
    let target = Uri.path_and_query uri in
    (scheme, host, port, host_hdr, if target = "" then "/" else target)

  let request t ?policy ?cancel (req : request) =
    let scheme, host, port, host_hdr, target = parse_url req.url in
    let key = (scheme, host, port) in
    let policy = Option.value ~default:(t.cfg.policy_for_host host) policy in
    let is_mut = is_mutation req.meth in

    let rec attempt ~retry_stale =
      let* () = acquire_slot t key ~policy ~is_mut in
      let release_host_slot () = release_slot t key ~is_mut in
      let* acquired = acquire_conn t key policy in
      match acquired with
      | Error err ->
          release_host_slot ();
          return (Error err)
      | Ok (`H1 (c, reused)) ->
          let* res = exec_h1 t key c ~host_hdr ~target ~release_host_slot ?cancel req in
          (match res with
           | Error (`Connect _) when reused && retry_stale && is_idempotent req.meth ->
               attempt ~retry_stale:false
           | _ -> return res)
      | Ok (`H2 e) ->
          exec_h2 t key e ~scheme ~host_hdr ~target ~release_host_slot ?cancel req
    in
    match policy.request_timeout_ms with
    | None -> attempt ~retry_stale:true
    | Some ms ->
        let* r = R.with_timeout_ms ms (fun () -> attempt ~retry_stale:true) in
        (match r with
         | Ok res -> return res
         | Error `Timeout ->
             Option.iter Cancel.cancel cancel;
             return (Error `Timeout))

  let with_response t ?policy ?cancel req f =
    let* res = request t ?policy ?cancel req in
    match res with
    | Error _ as e -> return e
    | Ok resp ->
        let* v = R.protect ~finally:(fun () -> Body_in.close resp.body) (fun () -> f resp) in
        return (Ok v)

  let close t =
    let h1s, h2s =
      R.Mutex.protect t.mu (fun () ->
        t.closed <- true;
        let h1s = ref [] and h2s = ref [] in
        Hashtbl.iter (fun _ hs ->
          while not (Stack.is_empty hs.h1_idle) do
            h1s := (Stack.pop hs.h1_idle).conn :: !h1s
          done;
          h2s := hs.h2_conns @ !h2s;
          hs.h2_conns <- []
        ) t.hosts;
        t.total_conns <- 0;
        (!h1s, !h2s))
    in
    List.iter (fun (c : h1_conn) -> c.shutdown ()) h1s;
    List.iter (fun (e : h2_entry) -> e.conn.shutdown ()) h2s;
    return ()
end
```

### Wiring Eio, Lwt, and Async Adapters

| Layer | Eio (`type 'a IO.t = 'a`) | Lwt (`type 'a IO.t = 'a Lwt.t`) | Async (`type 'a IO.t = 'a Deferred.t`) |
| :--- | :--- | :--- | :--- |
| **HTTP/1.1 & HTTP/2** | `httpun-eio` + `h2-eio` (`gluten-eio`) | `httpun-lwt-unix` + `h2-lwt-unix` (`gluten-lwt-unix`) | `httpun-async` + `h2-async` (`gluten-async`) |
| **TLS + ALPN** | `tls-eio` + `ca-certs` | `tls-lwt` + `happy-eyeballs-lwt` | `async_ssl` (OpenSSL; or `ocaml-tls` shim for zero-C) |
| **Synchronization** | `Eio.Mutex`, `Eio.Promise` | No-op `Mutex.protect` (single-domain), `Lwt.wait` | No-op `Mutex.protect` (single-domain), `Async.Ivar` |
| **Lifetime / Scope** | `{ sw; net; clock; authenticator }` | `{ he; authenticator }` | `{ ca_file }` |

### Production Checklist for the Pure-OCaml Backend

* **Redirects:** Wrap `request` in an outer redirect loop (draining/closing the `3xx` body, stripping `Authorization` on cross-origin hops, and converting `POST` to `GET` on `303`) so cross-host redirects (e.g., GitHub release assets to presigned object-storage URLs) reuse the host-keyed pool.
* **Future HTTP/3 integration:** `` `Auto_h3 `` currently negotiates `["h2"; "http/1.1"]`. When `ocaml-quic` / `h3` stabilizes, add `| H3 of h3_conn` to `Pure_runtime.dialed` without changing `Http_transport.S` or any SDK module.
* **Idle HTTP/2 keep-alives:** Cloud load balancers (GFE, Cloudflare) silently drop idle HTTP/2 TCP sockets after 60–300s. Periodically send `H2.Client_connection.ping` on idle `h2_conns` or evict connections with `active_streams = 0` once idle past `idle_timeout_s`.
* **Whole-transfer deadlines:** `with_timeout_ms` in the sketch bounds time-to-headers. For full-transfer deadlines across slow streaming bodies, arm a timer that calls `Cancel.cancel` and cancel that timer inside `on_eof_release`.