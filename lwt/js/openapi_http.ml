(* The JavaScript fetch API, through Js_of_ocaml.Fetch; promises become Lwt
   threads with Js_of_ocaml_lwt.Promise.to_lwt. *)

open Js_of_ocaml
open Js_of_ocaml_lwt

type response = { status : int; headers : (string * string) list; body : string }

let headers_of (h : Fetch.headers Js.t) =
  let l = ref [] in
  h##forEach (Js.wrap_callback (fun v k _ -> l := (Js.to_string k, Js.to_string v) :: !l));
  List.rev !l

let send (r : Cloudflare_runtime.http_request) =
  let init = Fetch.empty_request_init () in
  init##._method := Js.string r.meth;
  init##.headers := Fetch.headers_of_list r.headers;
  (* Bodies are bytes: going through JS strings (Js.string, .text()) would
     decode them as UTF-8 and corrupt binary data. *)
  Option.iter
    (fun b -> init##.body := Js.Unsafe.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string b)))
    r.body;
  let response = Promise.to_lwt (Fetch.fetch_with_init (Js.string r.url) init) in
  Lwt.catch
    (fun () ->
      Lwt.bind response (fun resp ->
          Lwt.map
            (fun buf ->
              Ok { status = resp##.status; headers = headers_of resp##.headers; body = Typed_array.String.of_arrayBuffer buf })
            (Promise.to_lwt resp##arrayBuffer)))
    (function
      | Promise.Rejected err ->
          (* The JS error's message, e.g. "Network connection lost." *)
          let m = Js.Unsafe.get (Promise.error_to_any err) "message" in
          Lwt.return (Error (if Js.Unsafe.equals m Js.null then "fetch failed" else Js.to_string m))
      | e -> Lwt.return (Error (Printexc.to_string e)))

let sleep = Js_of_ocaml_lwt.Lwt_js.sleep

type stream_response = { s_status : int; s_headers : (string * string) list; chunks : string Lwt_stream.t }

(* A JS ReadableStream (bytes) from an Lwt stream, pulled on demand. *)
let readable_of_lwt_stream (s : string Lwt_stream.t) =
  let pull controller =
    Promise.to_any
      (Promise.of_lwt
         (Lwt.map
            (function
              | Some c ->
                  ignore
                    (Js.Unsafe.meth_call controller "enqueue"
                       [| Js.Unsafe.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string c)) |])
              | None -> ignore (Js.Unsafe.meth_call controller "close" [||]))
            (Lwt_stream.get s)))
  in
  Js.Unsafe.new_obj (Js.Unsafe.get Js.Unsafe.global "ReadableStream")
    [| Js.Unsafe.inject (Js.Unsafe.obj [| ("pull", Js.Unsafe.inject (Js.wrap_callback pull)) |]) |]

(* An Lwt stream from a JS ReadableStream, read on demand. *)
let lwt_stream_of_readable rs =
  if Js.Unsafe.equals rs Js.null then Lwt_stream.of_list []
  else
    let reader = Js.Unsafe.meth_call rs "getReader" [||] in
    Lwt_stream.from (fun () ->
        Lwt.map
          (fun r ->
            if Js.to_bool (Js.Unsafe.get r "done") then None
            else Some (Typed_array.String.of_uint8Array (Js.Unsafe.coerce (Js.Unsafe.get r "value"))))
          (Promise.to_lwt (Promise.of_any (Js.Unsafe.meth_call reader "read" [||]))))

let send_stream ?body (r : Cloudflare_runtime.http_request) =
  let init = Fetch.empty_request_init () in
  init##._method := Js.string r.meth;
  (match body with
  | Some (length, chunks) ->
      let headers =
        match length with Some n -> ("Content-Length", string_of_int n) :: r.headers | None -> r.headers
      in
      init##.headers := Fetch.headers_of_list headers;
      init##.body := Js.Unsafe.inject (readable_of_lwt_stream chunks);
      (* Needed by fetch implementations for streamed request bodies. *)
      Js.Unsafe.set init "duplex" (Js.string "half")
  | None ->
      init##.headers := Fetch.headers_of_list r.headers;
      Option.iter
        (fun b -> init##.body := Js.Unsafe.inject (Typed_array.Bytes.to_uint8Array (Bytes.of_string b)))
        r.body);
  Lwt.catch
    (fun () ->
      Lwt.map
        (fun resp ->
          Ok
            {
              s_status = resp##.status;
              s_headers = headers_of resp##.headers;
              chunks = lwt_stream_of_readable (Js.Unsafe.get resp "body");
            })
        (Promise.to_lwt (Fetch.fetch_with_init (Js.string r.url) init)))
    (function
      | Promise.Rejected err ->
          let m = Js.Unsafe.get (Promise.error_to_any err) "message" in
          Lwt.return (Error (if Js.Unsafe.equals m Js.null then "fetch failed" else Js.to_string m))
      | e -> Lwt.return (Error (Printexc.to_string e)))

let now () = Js_of_ocaml.Js.to_float (Js_of_ocaml.Js.Unsafe.meth_call (Js_of_ocaml.Js.Unsafe.get Js_of_ocaml.Js.Unsafe.global "Date") "now" [||]) /. 1000.
