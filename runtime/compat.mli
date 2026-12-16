(* What differs between OCaml 5 and OCaml 4.14. dune copies
   compat.ocaml5.ml or compat.ocaml4.ml to compat.ml, by the compiler's
   version. *)

(* A value per domain, made on first use in each domain. On OCaml 4.14,
   which has one domain, a single value, made on first use. *)
type 'a key

val new_key : (unit -> 'a) -> 'a key
val get : 'a key -> 'a

(* A lock around [f]: a mutex on OCaml 5. On OCaml 4.14 there is none:
   Mutex belongs to the threads library there, which js_of_ocaml and
   wasm_of_ocaml programs cannot link. What it protects, the response
   cache, is then used from one thread: the runners use it from their
   scheduler's thread, to which the libcurl worker thread hands its events
   back. *)
type lock

val lock : unit -> lock
val locked : lock -> (unit -> 'a) -> 'a

(* A hint to the processor that the program waits for another domain:
   [Domain.cpu_relax] on OCaml 5, nothing on OCaml 4.14. *)
val cpu_relax : unit -> unit
