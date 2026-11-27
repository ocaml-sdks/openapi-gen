(** Run generated Cloudflare API operations with Lwt.

    The same API works natively (link with [cfgen.lwt.unix]) and in a
    Worker or browser compiled with js_of_ocaml or wasm_of_ocaml (link with
    [cfgen.lwt.js]). Failures are Lwt failures with exception {!Error}. *)

exception Error of Cloudflare_runtime.error
(** An API error, an undecodable response, a transport failure, or a
    failed Worker binding call. *)

val run : ?base_url:string -> auth:Cloudflare_runtime.auth -> 'a Cloudflare_runtime.op -> 'a Lwt.t
(** Send the request and decode the response. *)

val fold_pages :
  ?base_url:string ->
  auth:Cloudflare_runtime.auth ->
  ('acc -> 'a Cloudflare_runtime.page -> 'acc Lwt.t) ->
  'acc ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'acc Lwt.t
(** Fetch the pages of a paginated list one after the other. *)

val all : ?base_url:string -> auth:Cloudflare_runtime.auth -> 'a Cloudflare_runtime.page Cloudflare_runtime.op -> 'a list Lwt.t
(** All the items of a paginated list. *)
