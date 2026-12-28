(* The JavaScript fetch API, through Js_of_ocaml.Fetch; promises become Lwt
   threads with Js_of_ocaml_lwt.Promise.to_lwt. *)

open Js_of_ocaml
open Js_of_ocaml_lwt

exception Not_sent = Openapi_lwt_transport.Not_sent
exception Unsendable = Openapi_lwt_transport.Unsendable

type response = Openapi_lwt_transport.response = {
  status : int;
  headers : (string * string) list;
  body : string;
}

let headers_of (h : Fetch.headers Js.t) =
  let l = ref [] in
  h##forEach
    (Js.wrap_callback (fun v k _ -> l := (Js.to_string k, Js.to_string v) :: !l));
  List.rev !l

let js_error_message err =
  let a = Promise.error_to_any err in
  if Js.Unsafe.equals a Js.null || Js.Unsafe.equals a Js.undefined then
    "fetch failed"
  else if Js.to_string (Js.typeof a) = "string" then
    Js.to_string (Js.Unsafe.coerce a)
  else
    let m = Js.Unsafe.get a "message" in
    if Js.to_string (Js.typeof m) = "string" then
      Js.to_string (Js.Unsafe.coerce m)
    else "fetch failed"

let make_abort_controller () =
  let ctor = Js.Unsafe.get Js.Unsafe.global "AbortController" in
  if Js.Unsafe.equals ctor Js.undefined then None
  else Some (Js.Unsafe.new_obj ctor [||])

let abort_controller = function
  | None -> ()
  | Some c -> ( try ignore (Js.Unsafe.meth_call c "abort" [||]) with _ -> ())

let with_abort ?(ctrl = make_abort_controller ()) init f =
  Option.iter
    (fun c -> Js.Unsafe.set init "signal" (Js.Unsafe.get c "signal"))
    ctrl;
  let p, w = Lwt.task () in
  Lwt.on_cancel p (fun () -> abort_controller ctrl);
  Lwt.async (fun () ->
      Lwt.bind
        (Lwt.catch
           (fun () -> Lwt.map (fun v -> `Ok v) (f ()))
           (function
             | Lwt.Canceled -> Lwt.return `Canceled
             | Promise.Rejected err ->
                 Lwt.return (`Ok (Error (js_error_message err)))
             | e -> Lwt.return (`Ok (Error (Printexc.to_string e)))))
        (fun r ->
          (if Lwt.state p = Lwt.Sleep then
             match r with
             | `Ok v -> Lwt.wakeup_later w v
             | `Canceled -> Lwt.wakeup_later_exn w Lwt.Canceled);
          Lwt.return ()));
  p

(* fetch decodes a body with a Content-Encoding (gzip), but its
   Content-Length is the encoded size: nothing here compares the two. A
   body cut short fails the read (node: "terminated").

   With [redirect: "manual"], browsers hide redirects: an opaque response
   of status 0 (node and Workers give the 3xx itself, which the runner
   follows). *)
let opaque_redirect resp =
  Js.to_string (Js.Unsafe.get resp "type") = "opaqueredirect"

let opaque_redirect_error =
  Error
    "fetch: a redirect, hidden by the browser (opaqueredirect); it cannot be \
     followed"

let times_attempts = false

let send ?idempotent:_ ?decode:_ ?timeout:_ (r : Openapi_runner.http_request) =
  let init = Fetch.empty_request_init () in
  init##._method := Js.string r.meth;
  init##.headers := Fetch.headers_of_list r.headers;
  Js.Unsafe.set init "redirect" (Js.string "manual");
  (* Bodies are bytes: going through JS strings (Js.string, .text()) would
     decode them as UTF-8 and corrupt binary data. *)
  Option.iter
    (fun b ->
      init##.body :=
        Js.Unsafe.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string b)))
    r.body;
  with_abort init (fun () ->
      Lwt.bind
        (Promise.to_lwt (Fetch.fetch_with_init (Js.string r.url) init))
        (fun resp ->
          if opaque_redirect resp then Lwt.return opaque_redirect_error
          else
            Lwt.map
              (fun buf ->
                Ok
                  {
                    status = resp##.status;
                    headers = headers_of resp##.headers;
                    body = Typed_array.String.of_arrayBuffer buf;
                  })
              (Promise.to_lwt resp##arrayBuffer)))

let sleep = Js_of_ocaml_lwt.Lwt_js.sleep

type stream_response = Openapi_lwt_transport.stream_response = {
  s_status : int;
  s_headers : (string * string) list;
  chunks : string Lwt_stream.t;
  abort : unit -> unit;
}

(* A JS ReadableStream (bytes) from an Lwt stream, pulled on demand. *)
let readable_of_lwt_stream (s : string Lwt_stream.t) =
  let cancelled = ref false in
  let pull controller =
    Promise.to_any
      (Promise.of_lwt
         (Lwt.map
            (function
              | _ when !cancelled -> ()
              | Some c ->
                  ignore
                    (Js.Unsafe.meth_call controller "enqueue"
                       [|
                         Js.Unsafe.inject
                           (Typed_array.Bytes.to_uint8Array (Bytes.of_string c));
                       |])
              | None -> ignore (Js.Unsafe.meth_call controller "close" [||]))
            (Lwt_stream.get s)))
  in
  let cancel _reason = cancelled := true in
  Js.Unsafe.new_obj
    (Js.Unsafe.get Js.Unsafe.global "ReadableStream")
    [|
      Js.Unsafe.inject
        (Js.Unsafe.obj
           [|
             ("pull", Js.Unsafe.inject (Js.wrap_callback pull));
             ("cancel", Js.Unsafe.inject (Js.wrap_callback cancel));
           |]);
    |]

(* An Lwt stream from a JS ReadableStream, read on demand. *)
let lwt_stream_of_readable rs =
  if Js.Unsafe.equals rs Js.null || Js.Unsafe.equals rs Js.undefined then
    Lwt_stream.of_list []
  else
    let reader = Js.Unsafe.meth_call rs "getReader" [||] in
    let release () =
      try ignore (Js.Unsafe.meth_call reader "releaseLock" [||]) with _ -> ()
    in
    Lwt_stream.from (fun () ->
        Lwt.catch
          (fun () ->
            Lwt.map
              (fun r ->
                if Js.to_bool (Js.Unsafe.get r "done") then (
                  release ();
                  None)
                else
                  Some
                    (Typed_array.String.of_uint8Array
                       (Js.Unsafe.coerce (Js.Unsafe.get r "value"))))
              (Promise.to_lwt
                 (Promise.of_any (Js.Unsafe.meth_call reader "read" [||]))))
          (function
            | Lwt.Canceled ->
                release ();
                Lwt.fail Lwt.Canceled
            | Promise.Rejected err ->
                release ();
                Lwt.fail (Failure (js_error_message err))
            | e ->
                release ();
                Lwt.fail e))

let send_stream ?idempotent:_ ?timeout:_ ?body (r : Openapi_runner.http_request)
    =
  let init = Fetch.empty_request_init () in
  init##._method := Js.string r.meth;
  Js.Unsafe.set init "redirect" (Js.string "manual");
  (match body with
  | Some (length, chunks) ->
      let headers =
        match length with
        | Some n ->
            ("Content-Length", string_of_int n)
            :: List.filter
                 (fun (k, _) -> String.lowercase_ascii k <> "content-length")
                 r.headers
        | None -> r.headers
      in
      init##.headers := Fetch.headers_of_list headers;
      init##.body := Js.Unsafe.inject (readable_of_lwt_stream chunks);
      (* Needed by fetch implementations for streamed request bodies. *)
      Js.Unsafe.set init "duplex" (Js.string "half")
  | None ->
      init##.headers := Fetch.headers_of_list r.headers;
      Option.iter
        (fun b ->
          init##.body :=
            Js.Unsafe.inject
              (Typed_array.Bytes.to_uint8Array (Bytes.of_string b)))
        r.body);
  (* The controller also aborts the response body: its reads then fail. *)
  let ctrl = make_abort_controller () in
  with_abort ~ctrl init (fun () ->
      Lwt.map
        (fun resp ->
          if opaque_redirect resp then opaque_redirect_error
          else
            Ok
              {
                s_status = resp##.status;
                s_headers = headers_of resp##.headers;
                chunks = lwt_stream_of_readable (Js.Unsafe.get resp "body");
                abort = (fun () -> abort_controller ctrl);
              })
        (Promise.to_lwt (Fetch.fetch_with_init (Js.string r.url) init)))

let now () =
  Js.to_float
    (Js.Unsafe.meth_call (Js.Unsafe.get Js.Unsafe.global "Date") "now" [||])
  /. 1000.
