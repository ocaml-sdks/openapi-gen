(** The web flow for programs that run on the user's machine: the
    redirect comes back to a listener on [127.0.0.1] (RFC 8252, 7.3).

    The listener is blocking and works with every runner. With a runner,
    call it in a thread of its own: [Lwt_preemptive.detach],
    [Eio_unix.run_in_systhread] or [Async.In_thread.run]. It serves no one
    else meanwhile, and stops at its deadline. Then exchange the code with
    the runner:

    {[
      let* r =
        Lwt_preemptive.detach
          (fun () ->
            Openapi_oauth2_loopback.authorize ~path:"/callback"
              ~show:(fun url -> print_endline url) client)
          ()
      in
      match r with
      | Error e -> ...
      | Ok (session, code) -> Oauth.exchange http session code
    ]}

    The server must accept the redirect URI,
    [http://127.0.0.1:PORT/PATH]. RFC 8252 asks servers to accept any port
    for a loopback address, and GitHub does: the redirect URI
    [http://127.0.0.1/callback] in an app's settings matches any port. A
    server that wants the exact port gets a fixed one:
    [~listener:(listen ~port:8765 ())], with
    [http://127.0.0.1:8765/callback] in the application's settings. *)

val random : int -> string
(** [random n] is [n] bytes from the system's cryptographically secure
    generator ([getrandom], [getentropy] or [BCryptGenRandom]), as
    {!Openapi_oauth2.start} takes them. *)

(** {1 The listener} *)

type listener
(** A TCP socket on [127.0.0.1], closed on [exec]. *)

val listen : ?port:int -> unit -> listener
(** [listen ()] is a listener on a port that the system chooses, or on
    [port]. *)

val port : listener -> int

val redirect_uri : ?path:string -> listener -> string
(** [redirect_uri ~path l] is [http://127.0.0.1:PORT/PATH], where [PORT]
    is the listener's. [path] is ["/"] by default. *)

val close : listener -> unit
(** [close l] closes the listener. It can be called more than once, from
    any thread. While a {!wait} runs in another thread, it stops that wait:
    the wait notices within 50 ms, returns {!Openapi_oauth2.Stopped}, and
    closes the socket itself, so the port is free once the wait has
    returned. *)

val wait :
  ?timeout:float ->
  ?read_timeout:float ->
  ?max_connections:int ->
  ?max_requests:int ->
  listener ->
  Openapi_oauth2.session ->
  (Openapi_oauth2.code, Openapi_oauth2.error) result
(** [wait l session] waits for the redirect of [session], whose redirect
    URI must be the listener's ({!redirect_uri}), and is its code or its
    error ({!Openapi_oauth2.redirect}).

    It accepts connections from loopback addresses only, at most
    [max_connections] (8 by default) at once, since browsers open idle
    ones. It reads the head of each request, at most 8 KiB, within
    [read_timeout] seconds (10 by default), answers it with a fixed page
    that repeats nothing of the request, and closes the connection. It
    ignores the requests for another path, with another [Host] than
    [127.0.0.1:PORT] (a web page that reaches the port through DNS
    rebinding), with another method than [GET], or without the session's
    [state] ({!Openapi_oauth2.redirect}): a web page's
    [<img src="http://127.0.0.1:PORT/callback?state=x">] cannot end the
    sign-in.
    It gives up with {!Openapi_oauth2.Stopped} after [timeout] seconds
    (300 by default), or after [max_requests] requests (64 by default)
    without the redirect.

    It runs in a thread of its own, which blocks [SIGPIPE], so that a
    browser that goes away while it answers does not kill the program.
    macOS raises [SIGPIPE] for the whole process instead: there, it is
    also ignored while each page is written, then set back as it was.
    The connections are closed when it returns; the listener is not,
    unless {!close} was called meanwhile.

    Raises [Invalid_argument] if the session's redirect URI is not the
    listener's, or if another [wait] on the listener is running. *)

val authorize :
  ?timeout:float ->
  ?random:(int -> string) ->
  ?listener:listener ->
  ?path:string ->
  ?scope:string list ->
  ?params:(string * string) list ->
  show:(string -> unit) ->
  Openapi_oauth2.client ->
  (Openapi_oauth2.session * Openapi_oauth2.code, Openapi_oauth2.error) result
(** [authorize ~show client] does the web flow up to the code: it
    listens, starts a session whose redirect URI is the listener's
    ({!Openapi_oauth2.start}), calls [show] with the authorization URL,
    waits for the redirect ({!wait}), and closes the listener. [show]
    prints the URL or opens it with {!open_browser}: that is the caller's
    choice. [random] is {!random} by default.

    [listener] is one of the caller's, so that another thread can stop
    the flow by closing it: the runner's cancellation. It is closed when
    [authorize] returns. *)

(** {1 Browsers} *)

val open_browser : ?allowed:string list -> string -> (unit, string) result
(** [open_browser url] opens the [https] URL [url] with [xdg-open], or
    [open] on macOS: the first one in [PATH], with the URL as its only
    argument, without a shell. It waits 2 seconds at most for the
    command, which may run the browser in the foreground. It is an
    [Error] elsewhere, as on Windows, or when the command fails: print the
    URL instead.

    With [allowed], it opens only a URL that is one of them once its
    query and fragment are removed: the same string, not one that starts
    with it. A program that opens only its authorization page gives
    [~allowed:[e]], where [e] is the client's
    {!Openapi_oauth2.authorization_endpoint}, so that a URL from
    elsewhere is not opened by mistake. *)

(** {1 Saved tokens} *)

val save : string -> Openapi_oauth2.token -> (unit, string) result
(** [save path token] writes [token] to the file [path], in JSON
    ({!Openapi_oauth2.token_jsont}), readable and writable by its owner
    only. On Windows, this library cannot restrict the file to its owner:
    it gets the permissions of its directory, so keep it in a directory
    of the user's own, such as one under [%LOCALAPPDATA%]. It writes a
    new file in the same directory, then renames it over [path], so that
    a reader never sees half a file, and an existing file with other
    permissions is replaced. Errors name the path, never the token. *)

val load : string -> (Openapi_oauth2.token, string) result
(** [load path] reads a token that {!save} wrote. The file must be a
    regular file of 64 KiB at most. *)

val save_string : string -> string -> (unit, string) result
(** [save_string path data] writes [data] as {!save} writes a token: to a
    new file readable and writable by its owner only, renamed over
    [path]. For credentials in another format, such as the
    [authorized_user] files of Google's tools. Errors name the path,
    never the data. *)

val load_string : string -> (string, string) result
(** [load_string path] reads the file [path] as {!load} does: a regular
    file of 64 KiB at most, opened without blocking, so that a FIFO is
    refused rather than waited on. *)

(**/**)

type outcome =
  | Ignored
  | Redirect of (Openapi_oauth2.code, Openapi_oauth2.error) result

val handle :
  Openapi_oauth2.session ->
  port:int ->
  path:string ->
  string ->
  outcome * string
(* What to do with a request's head, and the response to send. *)
