(** Run generated Cloudflare API operations with Lwt.

    The same API works natively (link with [cloudflare-api-lwt-curl] or
    [cloudflare-api-lwt-cohttp]) and in a Worker or browser compiled with
    js_of_ocaml or wasm_of_ocaml (link with [cloudflare-api-lwt-js]).
    Failures are Lwt failures with exception {!Error}.

    Requests are retried on transport errors (including timeouts) and on
    HTTP statuses 408, 409, 429 and 5xx, with exponential backoff and
    jitter, honouring [Retry-After] (as Cloudflare's official SDKs do). *)

exception Error of Cloudflare_runtime.error
(** An API error, an undecodable response, a transport failure (including a
    timeout), or a failed Worker binding call. *)

type retry = {
  max_retries : int;  (** Retries after the first attempt. *)
  initial_delay : float;  (** Seconds before the first retry. *)
  max_delay : float;  (** Cap on the delay between attempts, and on [Retry-After]. *)
}

val default_retry : retry
(** 2 retries, 0.5 s doubling up to 8 s. *)

val no_retry : retry

val run :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  'a Cloudflare_runtime.op ->
  'a Lwt.t
(** Send the request and decode the response.
    [timeout]: per attempt, in seconds (default 60).
    [on_retry]: called before each retry with the attempt number (from 1),
    the delay, and the error that caused it (e.g. for logging). *)

val fold_pages :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  ('acc -> 'a Cloudflare_runtime.page -> 'acc Lwt.t) ->
  'acc ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'acc Lwt.t
(** Fetch the pages of a paginated list one after the other. *)

val all :
  ?base_url:string ->
  ?timeout:float ->
  ?retry:retry ->
  ?on_retry:(attempt:int -> delay:float -> Cloudflare_runtime.error -> unit) ->
  auth:Cloudflare_runtime.auth ->
  'a Cloudflare_runtime.page Cloudflare_runtime.op ->
  'a list Lwt.t
(** All the items of a paginated list. *)
