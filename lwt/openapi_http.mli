(** HTTP backend of {!Cloudflare_lwt} (virtual module): one implementation
    per environment. *)

type response = { status : int; headers : (string * string) list; body : string }

val send : Cloudflare_runtime.http_request -> (response, string) result Lwt.t
(** [send r] performs [r], or returns [Error] when no response was
    received. *)

val sleep : float -> unit Lwt.t
(** [sleep s] waits for [s] seconds. *)
