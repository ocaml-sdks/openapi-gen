// openapi-lwt's default backend, httpc, is native only: a program compiled
// with js_of_ocaml or wasm_of_ocaml links openapi-lwt-js instead. Without
// it, this stops the program at once, rather than letting httpc's
// dependencies fail later on primitives that JavaScript does not have.
throw new Error(
  "openapi-lwt: this program links its native backend, httpc; compiled " +
  "with js_of_ocaml or wasm_of_ocaml, it must link openapi-lwt-js");
