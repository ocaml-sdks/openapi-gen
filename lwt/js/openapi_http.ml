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
