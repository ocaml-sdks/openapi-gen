(* What differs between OCaml 5 and OCaml 4.14 (dune picks
   compat.ocaml5.ml or compat.ocaml4.ml by the compiler's version). *)

(* A value per domain, made on first use in each domain. On OCaml 4.14
   (one domain), a single value, made on first use. *)
type 'a key

val new_key : (unit -> 'a) -> 'a key
val get : 'a key -> 'a

(* A lock around [f]: a mutex on OCaml 5. None on OCaml 4.14, where Mutex
   belongs to the threads library, which js_of_ocaml and wasm_of_ocaml
   programs cannot link (no caml_thread_initialize). What it protects (the
   response cache) is then assumed to be used from one thread: the Lwt
   runners use it from the Lwt thread (the curl backend's worker thread
   hands its events back to that thread). *)
type lock

val lock : unit -> lock
val locked : lock -> (unit -> 'a) -> 'a
