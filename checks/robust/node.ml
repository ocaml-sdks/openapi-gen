(* node node.bc.js BASE_URL: the checks of check.ml with the fetch backend
   (openapi-lwt-js). *)
let now () =
  Js_of_ocaml.Js.to_float
    (Js_of_ocaml.Js.Unsafe.fun_call
       (Js_of_ocaml.Js.Unsafe.js_expr "Date.now")
       [||])
  /. 1000.

let () =
  let argv =
    Js_of_ocaml.Js.to_array (Js_of_ocaml.Js.Unsafe.js_expr "process.argv")
  in
  let base_url = Js_of_ocaml.Js.to_string argv.(2) in
  Lwt.async (fun () ->
      (* Flushed here: node exits when nothing is left to do, without
         OCaml's at_exit. *)
      Lwt.map
        (fun s ->
          print_string s;
          flush stdout)
        (Check.run ~now ~sleep:Js_of_ocaml_lwt.Lwt_js.sleep ~base_url))
