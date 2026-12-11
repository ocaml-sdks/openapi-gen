(* The web flow's I/O, blocking and runner-independent: run it in a thread
   of its own under Lwt, Eio or Async. Adapted from gcloud's consent
   listener (gcloud-auth-consent). *)

module O = Openapi_oauth2

let random n = Mirage_crypto_rng_unix.getrandom n

(* The pages *)

let page ~status ~reason body =
  let body =
    "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>" ^ reason
    ^ "</title></head><body><p>" ^ body ^ "</p></body></html>\n"
  in
  Printf.sprintf
    "HTTP/1.1 %d %s\r\n\
     Content-Type: text/html; charset=utf-8\r\n\
     Content-Length: %d\r\n\
     Cache-Control: no-store\r\n\
     Referrer-Policy: no-referrer\r\n\
     X-Content-Type-Options: nosniff\r\n\
     Connection: close\r\n\
     \r\n\
     %s"
    status reason (String.length body) body

let page_ok =
  page ~status:200 ~reason:"OK"
    "The authorization was received: you can close this window."

let page_failed =
  page ~status:400 ~reason:"Bad Request"
    "The authorization failed: see the program's messages."

let page_not_found = page ~status:404 ~reason:"Not Found" "Not found."
let page_bad_host = page ~status:400 ~reason:"Bad Request" "Bad request."

let page_bad_method =
  page ~status:405 ~reason:"Method Not Allowed" "Method not allowed."

let page_too_large =
  page ~status:431 ~reason:"Request Header Fields Too Large" "Too large."

let max_request = 8192

(* The redirect *)

type outcome = Ignored | Redirect of (O.code, O.error) result

let handle session ~port ~path head =
  let lines =
    List.map
      (fun l ->
        let n = String.length l in
        if n > 0 && l.[n - 1] = '\r' then String.sub l 0 (n - 1) else l)
      (String.split_on_char '\n' head)
  in
  let header name =
    List.find_map
      (fun l ->
        match String.index_opt l ':' with
        | Some i
          when String.lowercase_ascii (String.trim (String.sub l 0 i)) = name ->
            Some (String.trim (String.sub l (i + 1) (String.length l - i - 1)))
        | _ -> None)
      (match lines with _ :: r -> r | [] -> [])
  in
  match lines with
  | [] -> (Ignored, page_not_found)
  | request_line :: _ -> (
      match String.split_on_char ' ' request_line with
      | [ meth; target; version ]
        when String.starts_with ~prefix:"HTTP/1." version -> (
          let p, query =
            match String.index_opt target '?' with
            | Some i ->
                ( String.sub target 0 i,
                  String.sub target (i + 1) (String.length target - i - 1) )
            | None -> (target, "")
          in
          let host_ok =
            match header "host" with
            | Some h ->
                String.lowercase_ascii h = Printf.sprintf "127.0.0.1:%d" port
            | None -> false
          in
          if p <> path then (Ignored, page_not_found)
          else if not host_ok then (Ignored, page_bad_host)
          else if meth <> "GET" then (Ignored, page_bad_method)
          else
            match O.redirect session query with
            | None -> (Ignored, page_not_found)
            | Some (Ok _ as r) -> (Redirect r, page_ok)
            | Some (Error _ as r) -> (Redirect r, page_failed))
      | _ -> (Ignored, page_bad_method))

(* The listener *)

(* Who owns the socket: [Waiting], the thread in [wait], which closes it
   itself when [close] (from any thread) has made it [Closing]; otherwise
   [close]. It is never closed under a thread that uses it. *)
type state = Idle | Waiting | Closing | Closed
type listener = { fd : Unix.file_descr; port : int; state : state Atomic.t }

let listen ?(port = 0) () =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  match
    (* A fixed port can be listened on again at once, while the
       connections of the last flow, which the listener closed, wait. *)
    Unix.setsockopt fd Unix.SO_REUSEADDR true;
    Unix.bind fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
    Unix.listen fd 8;
    Unix.set_nonblock fd;
    Unix.getsockname fd
  with
  | Unix.ADDR_INET (_, port) -> { fd; port; state = Atomic.make Idle }
  | Unix.ADDR_UNIX _ ->
      Unix.close fd;
      failwith "Openapi_oauth2_loopback.listen: not an inet socket"
  | exception e ->
      Unix.close fd;
      raise e

let port l = l.port

let redirect_uri ?(path = "/") l =
  if not (String.starts_with ~prefix:"/" path) then
    invalid_arg "Openapi_oauth2_loopback.redirect_uri: a path without /";
  Printf.sprintf "http://127.0.0.1:%d%s" l.port path

let close_fd fd = try Unix.close fd with Unix.Unix_error _ -> ()

let rec close l =
  match Atomic.get l.state with
  | Idle ->
      if Atomic.compare_and_set l.state Idle Closed then close_fd l.fd
      else close l
  | Waiting ->
      if not (Atomic.compare_and_set l.state Waiting Closing) then close l
  | Closing | Closed -> ()

let closed l =
  match Atomic.get l.state with
  | Closing | Closed -> true
  | Idle | Waiting -> false

let cancelled = Error (O.Stopped "the listener was closed")

let is_loopback = function
  | Unix.ADDR_INET (a, _) ->
      String.starts_with ~prefix:"127." (Unix.string_of_inet_addr a)
  | Unix.ADDR_UNIX _ -> false

type conn = {
  cfd : Unix.file_descr;
  buf : Buffer.t;
  until : float;  (** Its read deadline. *)
}

(* No select(2), which cannot watch a descriptor numbered 1024 or more,
   nor poll(2), which OCaml's Unix lacks: nonblocking sockets tried in
   turn, and a pause when none had anything, from 1 ms after activity,
   doubled while idle, up to 50 ms. *)
let min_pause = 0.001
let max_pause = 0.05

let pause d =
  if d > 0. then
    try Unix.sleepf d with Unix.Unix_error (Unix.EINTR, _, _) -> ()

(* The whole page, or as much as the peer takes within [timeout]: a
   browser that went away is not an error. *)
let send fd page ~timeout =
  let until = Unix.gettimeofday () +. timeout in
  let rec go off p =
    if off < String.length page then
      match Unix.write_substring fd page off (String.length page - off) with
      | n -> go (off + n) min_pause
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> go off p
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
          let left = until -. Unix.gettimeofday () in
          if left > 0. then (
            pause (Float.min p left);
            go off (Float.min max_pause (2. *. p)))
      | exception Unix.Unix_error _ -> ()
  in
  go 0 min_pause

(* macOS raises SIGPIPE for the whole process, not for the writing
   thread (XNU's soo_write: psignal on the process), and a thread that
   does not block it, such as the program's main thread, takes it and
   dies. There, SIGPIPE is ignored while a page is written, and put back
   as it was once the last of the concurrent writes is done. Elsewhere,
   [while_writing f] is [f ()]. *)
let writing = Mutex.create ()
let writers = ref 0
let before = ref Sys.Signal_default

let locked f =
  Mutex.lock writing;
  Fun.protect ~finally:(fun () -> Mutex.unlock writing) f

let while_writing f =
  if not Loopback_system.macos then f ()
  else (
    locked (fun () ->
        if !writers = 0 then before := Sys.signal Sys.sigpipe Sys.Signal_ignore;
        incr writers);
    Fun.protect f ~finally:(fun () ->
        locked (fun () ->
            decr writers;
            if !writers = 0 then Sys.set_signal Sys.sigpipe !before)))

(* The head of a request, once its blank line has come. *)
let head b =
  let n = Buffer.length b in
  let rec go i =
    if i + 4 > n then if n > max_request then `Too_large else `Partial
    else if
      Buffer.nth b i = '\r'
      && Buffer.nth b (i + 1) = '\n'
      && Buffer.nth b (i + 2) = '\r'
      && Buffer.nth b (i + 3) = '\n'
    then if i > max_request then `Too_large else `Head (Buffer.sub b 0 i)
    else go (i + 1)
  in
  go 0

(* [f ()] in a thread of its own where SIGPIPE is blocked. A write to a
   peer that went away fails with EPIPE and, on Linux, raises SIGPIPE for
   the writing thread: blocked there, it stays pending on that thread,
   and is discarded when the thread ends. The process's disposition of
   SIGPIPE is left as it is. macOS raises it for the process instead:
   see [while_writing]. *)
let without_sigpipe f =
  let result = ref None in
  let run () =
    (try ignore (Thread.sigmask Unix.SIG_BLOCK [ Sys.sigpipe ])
     with Invalid_argument _ | Unix.Unix_error _ -> ());
    result :=
      Some
        (match f () with
        | v -> Ok v
        | exception e -> Error (e, Printexc.get_raw_backtrace ()))
  in
  Thread.join (Thread.create run ());
  match !result with
  | Some (Ok v) -> v
  | Some (Error (e, bt)) -> Printexc.raise_with_backtrace e bt
  | None -> failwith "Openapi_oauth2_loopback.wait: its thread ended early"

(* The path of the session's redirect URI, if it is the listener's. *)
let session_path l session =
  let prefix = Printf.sprintf "http://127.0.0.1:%d/" l.port in
  let uri = O.redirect_uri session in
  if
    String.starts_with ~prefix uri
    && not (String.contains uri '?' || String.contains uri '#')
  then
    Some
      (String.sub uri
         (String.length prefix - 1)
         (String.length uri - String.length prefix + 1))
  else None

let wait ?(timeout = 300.) ?(read_timeout = 10.) ?(max_connections = 8)
    ?(max_requests = 64) l session =
  let path =
    match session_path l session with
    | Some p -> p
    | None ->
        invalid_arg
          "Openapi_oauth2_loopback.wait: the session's redirect URI is not the \
           listener's"
  in
  if closed l then cancelled
  else if not (Atomic.compare_and_set l.state Idle Waiting) then
    if closed l then cancelled
    else invalid_arg "Openapi_oauth2_loopback.wait: already waiting"
  else
    let deadline = Unix.gettimeofday () +. timeout in
    let conns = ref [] and served = ref 0 in
    let drop c =
      close_fd c.cfd;
      conns := List.filter (fun x -> x != c) !conns
    in
    let close_all () =
      List.iter (fun c -> close_fd c.cfd) !conns;
      conns := []
    in
    (* A complete head, or one too large: answered, then closed. The
       outcome stands whether or not the page could be sent. *)
    let answer c head =
      let outcome, page =
        match head with
        | Some h -> handle session ~port:l.port ~path h
        | None -> (Ignored, page_too_large)
      in
      while_writing (fun () -> send c.cfd page ~timeout:read_timeout);
      drop c;
      incr served;
      outcome
    in
    let accept now =
      match Unix.accept ~cloexec:true l.fd with
      | cfd, peer when is_loopback peer -> (
          match Unix.set_nonblock cfd with
          | () ->
              conns :=
                { cfd; buf = Buffer.create 1024; until = now +. read_timeout }
                :: !conns;
              true
          | exception Unix.Unix_error _ ->
              close_fd cfd;
              true)
      | cfd, _ ->
          close_fd cfd;
          true
      | exception Unix.Unix_error _ -> false
    in
    let chunk = Bytes.create 2048 in
    let read c =
      match Unix.read c.cfd chunk 0 2048 with
      | 0 ->
          drop c;
          `Busy
      | n -> (
          Buffer.add_subbytes c.buf chunk 0 n;
          match head c.buf with
          | `Head h -> (
              match answer c (Some h) with
              | Ignored -> `Busy
              | Redirect r -> `Done r)
          | `Too_large ->
              ignore (answer c None);
              `Busy
          | `Partial -> `Busy)
      | exception
          Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _)
        ->
          `Idle
      | exception Unix.Unix_error _ ->
          drop c;
          `Busy
    in
    let rec loop p =
      let now = Unix.gettimeofday () in
      if Atomic.get l.state <> Waiting then cancelled
      else if now >= deadline then
        Error
          (O.Stopped
             (Printf.sprintf "no redirect reached the listener within %gs"
                timeout))
      else if !served >= max_requests then
        Error
          (O.Stopped
             (Printf.sprintf
                "%d requests reached the listener, none the redirect" !served))
      else (
        List.iter (fun c -> if now >= c.until then drop c) !conns;
        let accepted = List.length !conns < max_connections && accept now in
        let rec read_all busy = function
          | [] -> `Next busy
          | c :: rest -> (
              match read c with
              | `Done r -> `Done r
              | `Busy -> read_all true rest
              | `Idle -> read_all busy rest)
        in
        match read_all accepted (List.rev !conns) with
        | `Done r -> r
        | `Next true -> loop min_pause
        | `Next false ->
            let wake =
              List.fold_left (fun m c -> Float.min m c.until) deadline !conns
            in
            pause (Float.min p (wake -. now));
            loop (Float.min max_pause (2. *. p)))
    in
    (* Back to [Idle], or, if [close] came meanwhile, closed here. *)
    let release () =
      if not (Atomic.compare_and_set l.state Waiting Idle) then (
        Atomic.set l.state Closed;
        close_fd l.fd)
    in
    Fun.protect ~finally:release (fun () ->
        without_sigpipe (fun () ->
            Fun.protect ~finally:close_all (fun () -> loop min_pause)))

let authorize ?timeout ?(random = random) ?listener ?path ?scope ?params ~show
    client =
  let l = match listener with Some l -> l | None -> listen () in
  Fun.protect
    ~finally:(fun () -> close l)
    (fun () ->
      if closed l then cancelled
      else
        let session =
          O.start ~random ~redirect_uri:(redirect_uri ?path l) ?scope ?params
            client
        in
        show (O.url session);
        Result.map (fun code -> (session, code)) (wait ?timeout l session))

(* Browsers *)

let executable f =
  match Unix.stat f with
  | { Unix.st_kind = Unix.S_REG; _ } -> (
      match Unix.access f [ Unix.X_OK ] with
      | () -> true
      | exception Unix.Unix_error _ -> false)
  | _ -> false
  | exception Unix.Unix_error _ -> false

(* A command still running when open_browser returns is reaped when it
   exits, by a thread that waits for it. *)
let reap_later pid =
  let rec go () =
    match Unix.waitpid [] pid with
    | _ -> ()
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> go ()
    | exception Unix.Unix_error _ -> ()
  in
  ignore (Thread.create go ())

let in_path prog =
  match Sys.getenv_opt "PATH" with
  | None -> None
  | Some p ->
      List.find_map
        (fun d ->
          let f = Filename.concat d prog in
          if d <> "" && executable f then Some f else None)
        (String.split_on_char ':' p)

(* The URL without its query and fragment is one of [allowed]: the same
   string, not a prefix, so that https://host.example.org does not allow
   https://host.example.org.evil.com. *)
let allowed_url allowed url =
  let cut =
    match String.index_opt url '?' with
    | Some i -> i
    | None -> String.length url
  in
  let cut =
    match String.index_opt url '#' with Some i when i < cut -> i | _ -> cut
  in
  List.mem (String.sub url 0 cut) allowed

let open_browser ?allowed url =
  if not (String.starts_with ~prefix:"https://" url) then
    Error "Openapi_oauth2_loopback.open_browser: not an https URL"
  else if String.exists (fun c -> c <= ' ' || c > '~') url then
    Error "Openapi_oauth2_loopback.open_browser: not a URL"
  else if match allowed with Some l -> not (allowed_url l url) | None -> false
  then Error "Openapi_oauth2_loopback.open_browser: not an allowed URL"
  else
    match
      if Sys.os_type <> "Unix" then None
      else
        match in_path "xdg-open" with
        | Some p -> Some p
        | None -> in_path "open"
    with
    | None -> Error "no xdg-open or open: open the URL yourself"
    | Some prog -> (
        let null =
          Unix.openfile "/dev/null" [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0
        in
        match
          Fun.protect
            ~finally:(fun () -> close_fd null)
            (fun () -> Unix.create_process prog [| prog; url |] null null null)
        with
        | exception Unix.Unix_error (e, _, _) ->
            Error (prog ^ ": " ^ Unix.error_message e)
        | pid ->
            (* xdg-open returns at once when a browser is running, but may
               run one in the foreground: 2 s at most, then the listener
               must be served. *)
            let rec poll n =
              match Unix.waitpid [ Unix.WNOHANG ] pid with
              | 0, _ when n = 0 ->
                  reap_later pid;
                  Ok ()
              | 0, _ ->
                  Unix.sleepf 0.05;
                  poll (n - 1)
              | _, Unix.WEXITED 0 -> Ok ()
              | _, Unix.WEXITED n ->
                  Error (Printf.sprintf "%s exited with %d" prog n)
              | _, _ -> Error (prog ^ " was killed")
              | exception Unix.Unix_error (Unix.EINTR, _, _) -> poll n
              | exception Unix.Unix_error (e, _, _) ->
                  Error (prog ^ ": " ^ Unix.error_message e)
            in
            poll 40)

(* Saved tokens *)

let hex s =
  String.concat ""
    (List.init (String.length s) (fun i ->
         Printf.sprintf "%02x" (Char.code s.[i])))

let save_string path data =
  let dir = Filename.dirname path and base = Filename.basename path in
  let rec create n =
    let tmp =
      Filename.concat dir (Printf.sprintf ".%s.%s.tmp" base (hex (random 6)))
    in
    match
      Unix.openfile tmp
        [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC ]
        0o600
    with
    | fd -> Ok (tmp, fd)
    | exception Unix.Unix_error (Unix.EEXIST, _, _) when n < 10 -> create (n + 1)
    | exception Unix.Unix_error (e, _, _) ->
        Error (Printf.sprintf "%s: %s" dir (Unix.error_message e))
  in
  match create 0 with
  | Error _ as e -> e
  | Ok (tmp, fd) -> (
      match
        Fun.protect
          ~finally:(fun () -> close_fd fd)
          (fun () ->
            (* Exactly 0600, whatever the umask. *)
            (* Windows has no fchmod: there, the file's permissions
               are its directory's. *)
            (try Unix.fchmod fd 0o600
             with Unix.Unix_error (Unix.ENOSYS, _, _) | Invalid_argument _ ->
               ());
            let rec write off =
              if off < String.length data then
                write
                  (off
                  + Unix.write_substring fd data off (String.length data - off)
                  )
            in
            write 0;
            try Unix.fsync fd with Unix.Unix_error (Unix.EINVAL, _, _) -> ());
        Unix.rename tmp path
      with
      | () -> Ok ()
      | exception Unix.Unix_error (e, _, _) ->
          (try Unix.unlink tmp with Unix.Unix_error _ -> ());
          Error (Printf.sprintf "%s: %s" path (Unix.error_message e)))

let save path token =
  match Jsont_bytesrw.encode_string O.token_jsont token with
  | Error _ -> Error (path ^ ": the token cannot be written in JSON")
  | Ok data -> save_string path data

let max_file = 65536

let load_string path =
  let err m = Error (path ^ ": " ^ m) in
  match
    Unix.openfile path [ Unix.O_RDONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC ] 0
  with
  | exception Unix.Unix_error (e, _, _) -> err (Unix.error_message e)
  | fd ->
      Fun.protect
        ~finally:(fun () -> close_fd fd)
        (fun () ->
          match Unix.fstat fd with
          | exception Unix.Unix_error (e, _, _) -> err (Unix.error_message e)
          | { Unix.st_kind = Unix.S_REG; st_size; _ } when st_size > max_file ->
              err (Printf.sprintf "larger than %d bytes" max_file)
          | { Unix.st_kind = Unix.S_REG; _ } -> (
              let b = Bytes.create (max_file + 1) in
              let rec go off =
                if off > max_file then Ok off
                else
                  match Unix.read fd b off (max_file + 1 - off) with
                  | 0 -> Ok off
                  | n -> go (off + n)
                  | exception Unix.Unix_error (Unix.EINTR, _, _) -> go off
                  | exception Unix.Unix_error (e, _, _) ->
                      Error (Unix.error_message e)
              in
              match go 0 with
              | Error m -> err m
              | Ok n when n > max_file ->
                  err (Printf.sprintf "larger than %d bytes" max_file)
              | Ok n -> Ok (Bytes.sub_string b 0 n))
          | _ -> err "not a regular file")

let load path =
  match load_string path with
  | Error _ as e -> e
  | Ok s -> (
      (* Not the decoder's message, which may quote the file. *)
      match Openapi_runtime.decode_json O.token_jsont s with
      | Ok t -> Ok t
      | Error _ -> Error (path ^ ": not a saved token"))
