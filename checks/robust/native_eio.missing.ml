(* Built when eio_main is not available. *)
let () =
  prerr_endline "native_eio: built without eio_main";
  exit 2
