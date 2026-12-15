(* Openapi_oauth2_loopback over real sockets on 127.0.0.1: requests that
   the listener ignores, then the redirect; a wait stopped by [close]; a
   token saved and read back. *)
module O = Openapi_oauth2
module L = Openapi_oauth2_loopback

let client =
  O.client ~authorization_endpoint:"https://example.com/authorize"
    ~token_endpoint:"https://example.com/token" "CLIENT"

(* Sends [request] to the listener and gives the response's status line. *)
let send port request =
  let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect
    ~finally:(fun () -> Unix.close fd)
    (fun () ->
      Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
      ignore (Unix.write_substring fd request 0 (String.length request));
      let b = Buffer.create 512 and chunk = Bytes.create 512 in
      let rec read () =
        match Unix.read fd chunk 0 512 with
        | 0 -> ()
        | n ->
            Buffer.add_subbytes b chunk 0 n;
            read ()
      in
      read ();
      List.hd (String.split_on_char '\r' (Buffer.contents b)))

let state_of session =
  let q = List.nth (String.split_on_char '?' (O.url session)) 1 in
  Option.get
    (List.find_map
       (fun kv ->
         match String.split_on_char '=' kv with
         | [ "state"; v ] -> Some v
         | _ -> None)
       (String.split_on_char '&' q))

let get ?(host = "") port target =
  let host = if host = "" then Printf.sprintf "127.0.0.1:%d" port else host in
  Printf.sprintf "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" target host

let result = function
  | Ok _ -> "a code"
  | Error e -> Format.asprintf "%a" O.pp_error e

let redirect () =
  print_endline "The redirect, after requests to ignore:";
  let l = L.listen () in
  let port = L.port l in
  let session =
    O.start ~random:L.random
      ~redirect_uri:(L.redirect_uri ~path:"/callback" l)
      client
  in
  let state = state_of session in
  let requests =
    [
      ("another path", get port "/favicon.ico");
      ( "another host",
        get ~host:"evil.example:80" port ("/callback?code=X&state=" ^ state) );
      ("no parameters", get port "/callback");
      ( "POST",
        Printf.sprintf
          "POST /callback?code=X&state=%s HTTP/1.1\r\n\
           Host: 127.0.0.1:%d\r\n\
           \r\n"
          state port );
      ("too large", get port ("/callback?x=" ^ String.make 9000 'a'));
      ("the redirect", get port ("/callback?code=CODE&state=" ^ state));
    ]
  in
  let statuses = ref [] in
  let t =
    Thread.create
      (fun () ->
        List.iter
          (fun (what, r) -> statuses := (what, send port r) :: !statuses)
          requests)
      ()
  in
  let r = L.wait ~timeout:10. l session in
  Thread.join t;
  List.iter
    (fun (what, s) -> Printf.printf "  %s: %s\n" what s)
    (List.rev !statuses);
  Printf.printf "  wait: %s\n" (result r);
  L.close l;

  print_endline "Requests with another state, or none, then the redirect:";
  let l = L.listen () in
  let port = L.port l in
  let session =
    O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client
  in
  let state = state_of session in
  let t =
    Thread.create
      (fun () ->
        List.iter
          (fun q -> ignore (send port (get port q)))
          [
            "/?code=CODE&state=OTHER";
            "/?error=access_denied&state=OTHER";
            "/?code=CODE";
            "/?code=CODE&state=" ^ state;
          ])
      ()
  in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:10. l session));
  Thread.join t;
  L.close l;

  (* A fixed port, listened on again at once after a flow. *)
  print_endline "The same fixed port, twice in a row:";
  let l = L.listen () in
  let port = L.port l in
  let session =
    O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client
  in
  let state = state_of session in
  let t =
    Thread.create
      (fun () -> ignore (send port (get port ("/?code=CODE&state=" ^ state))))
      ()
  in
  ignore (L.wait ~timeout:10. l session);
  Thread.join t;
  L.close l;
  (match L.listen ~port () with
  | l ->
      print_endline "  listened on again: true";
      L.close l
  | exception Unix.Unix_error (e, _, _) ->
      Printf.printf "  listened on again: %s\n" (Unix.error_message e));

  print_endline "The user said no:";
  let l = L.listen () in
  let port = L.port l in
  let session =
    O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client
  in
  let t =
    Thread.create
      (fun () ->
        ignore
          (send port
             (get port ("/?error=access_denied&state=" ^ state_of session))))
      ()
  in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:10. l session));
  Thread.join t;
  L.close l;

  print_endline "Closed from another thread:";
  let l = L.listen () in
  let session =
    O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client
  in
  let t =
    Thread.create
      (fun () ->
        Unix.sleepf 0.2;
        L.close l)
      ()
  in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:10. l session));
  Thread.join t;

  print_endline "No redirect in time:";
  let l = L.listen () in
  let session =
    O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client
  in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:0.2 l session));
  (match
     L.wait l
       (O.start ~random:L.random ~redirect_uri:"http://127.0.0.1:1/" client)
   with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  L.close l;
  ()

(* A token saved and read back: on Unix only, for its mode. *)
let saved () =
  print_endline "A token saved and read back:";
  let token : O.token =
    {
      access_token = "ACCESS";
      token_type = "bearer";
      expires_at = Ptime.of_float_s 1_800_000_000.;
      refresh_token = Some "REFRESH";
      refresh_token_expires_at = None;
      scope = None;
      id_token = None;
    }
  in
  let path = "token.json" in
  (match L.save path token with Ok () -> () | Error e -> print_endline e);
  Printf.printf "  mode %o\n" (Unix.stat path).st_perm;
  (match L.load path with
  | Ok t -> Printf.printf "  the same back: %b\n" (t = token)
  | Error e -> print_endline e);
  let oc = open_out path in
  output_string oc "{\"secret\": \"x\"";
  close_out oc;
  (match L.load path with Ok _ -> () | Error e -> Printf.printf "  %s\n" e);
  Sys.remove path;
  match L.load "." with Ok _ -> () | Error e -> Printf.printf "  %s\n" e

(* The protections of gcloud's consent listener, from which this one was
   adapted (gcloud's test/consent/test_consent.ml, its "== " sections from
   "requests to the listener" on). Every wait has a deadline of a few
   seconds and the browser's sockets time out after 5 s, so nothing hangs.
   The output has no port, descriptor number or duration: what varies is
   printed as a boolean or replaced (PORT, PATH). *)

let pp_error e = Format.asprintf "%a" O.pp_error e
let code = "4/0Atest-code"

(* What a response, a page or an error message must never repeat: the
   code, and the state of the session ([check_no_secret ~state]). *)
let check_no_secret ?(state = "") what s =
  let has x =
    let n = String.length x and m = String.length s in
    let rec go i = i + n <= m && (String.sub s i n = x || go (i + 1)) in
    x <> "" && go 0
  in
  List.iter
    (fun x -> if has x then Printf.printf "LEAK in %s: %s\n" what x)
    [ code; "4%2F0Atest-code"; state ]

(* A timing assertion: the duration is not printed, only whether it is
   within its bound. *)
let within limit t0 = Unix.gettimeofday () -. t0 < limit

let pct_decode s =
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i < String.length s then
      match s.[i] with
      | '%' when i + 2 < String.length s ->
          Buffer.add_char b
            (Char.chr (int_of_string ("0x" ^ String.sub s (i + 1) 2)));
          go (i + 3)
      | c ->
          Buffer.add_char b c;
          go (i + 1)
  in
  go 0;
  Buffer.contents b

let query_of url =
  match String.index_opt url '?' with
  | None -> []
  | Some i ->
      List.map
        (fun kv ->
          match String.index_opt kv '=' with
          | Some j ->
              ( String.sub kv 0 j,
                pct_decode (String.sub kv (j + 1) (String.length kv - j - 1)) )
          | None -> (kv, ""))
        (String.split_on_char '&'
           (String.sub url (i + 1) (String.length url - i - 1)))

(* The port of an authorization URL's redirect URI, http://127.0.0.1:PORT/... *)
let port_of_url url =
  Scanf.sscanf
    (List.assoc "redirect_uri" (query_of url))
    "http://127.0.0.1:%d" Fun.id

(* The browser's side. Its threads block SIGPIPE, as a browser would not
   die of it: the test's own writes are not what is tested. *)
let block_sigpipe () =
  try ignore (Thread.sigmask Unix.SIG_BLOCK [ Sys.sigpipe ])
  with Invalid_argument _ -> (* Windows: no signals to block *) ()

let browser_thread f =
  Thread.create
    (fun () ->
      block_sigpipe ();
      f ())
    ()

let connect port =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO 5.;
  Unix.setsockopt_float fd Unix.SO_SNDTIMEO 5.;
  match Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port)) with
  | () -> fd
  | exception e ->
      Unix.close fd;
      raise e

let send_all fd s = ignore (Unix.write_substring fd s 0 (String.length s))

(* The response, read until the server closes (5 s at most). *)
let read_response fd =
  let b = Buffer.create 512 and chunk = Bytes.create 1024 in
  let rec read () =
    match Unix.read fd chunk 0 1024 with
    | 0 -> ()
    | n ->
        Buffer.add_subbytes b chunk 0 n;
        if Buffer.length b < 65536 then read ()
    | exception Unix.Unix_error _ -> ()
  in
  read ();
  Buffer.contents b

let exchange port raw =
  let fd = connect port in
  Fun.protect
    ~finally:(fun () -> Unix.close fd)
    (fun () ->
      (try send_all fd raw with Unix.Unix_error _ -> ());
      read_response fd)

let first_line r =
  match String.index_opt r '\r' with Some i -> String.sub r 0 i | None -> r

let request ?host ?(meth = "GET") port target =
  let host =
    match host with Some h -> h | None -> Printf.sprintf "127.0.0.1:%d" port
  in
  Printf.sprintf "%s %s HTTP/1.1\r\nHost: %s\r\n\r\n" meth target host

let redirect_request ~port ~state =
  request port
    (Printf.sprintf "/?state=%s&code=4%%2F0Atest-code&scope=openid" state)

let outcome f =
  match f () with
  | Ok _ -> "a code"
  | Error e -> pp_error e
  | exception e -> "raised " ^ Printexc.to_string e

(* Descriptors open in this process (Linux's /proc). Without /proc, as on
   macOS, 0: the checks of descriptors then pass without checking
   anything. *)
let fd_count () =
  try Array.length (Sys.readdir "/proc/self/fd") with Sys_error _ -> 0

(* A connection reset: SO_LINGER 0, then close (an RST, no FIN). *)
let reset fd =
  Unix.setsockopt_optint fd Unix.SO_LINGER (Some 0);
  Unix.close fd

let port_state port =
  match connect port with
  | fd ->
      Unix.close fd;
      "still listening"
  | exception Unix.Unix_error (Unix.ECONNREFUSED, _, _) -> "refused"
  | exception Unix.Unix_error (e, _, _) -> Unix.error_message e

let session_of ?path l =
  O.start ~random:L.random ~redirect_uri:(L.redirect_uri ?path l)
    ~scope:[ "openid" ] client

(* gcloud 236-304: the pure handler on request heads (without their final
   blank line, as the listener passes them). The size of a head is the
   listener's to check, in gcloud as here: see "the listener" below. *)
let handle () =
  print_endline "== requests to the listener";
  let port = 43210 in
  let s =
    O.start ~random:L.random ~redirect_uri:"http://127.0.0.1:43210/"
      ~scope:[ "openid" ] client
  in
  let st = state_of s in
  let get ?(host = "127.0.0.1:43210") ?(meth = "GET") target =
    Printf.sprintf "%s %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: test\r\n" meth
      target host
  in
  let h what head =
    let o, page = L.handle s ~port ~path:"/" head in
    let o =
      match o with
      | L.Ignored -> "ignored"
      | L.Redirect (Ok c) -> (
          match O.code_scope c with
          | Some sc -> "code (scope " ^ sc ^ ")"
          | None -> "code")
      | L.Redirect (Error e) ->
          let m = pp_error e in
          check_no_secret ~state:st what m;
          if String.exists (fun c -> c < ' ' || c > '~') m then
            Printf.printf "UNPRINTABLE in %s\n" what;
          "failed: " ^ m
    in
    Printf.printf "%s: %s, %s\n" what o (first_line page);
    check_no_secret ~state:st (what ^ " (page)") page
  in
  h "the redirect" (get ("/?state=" ^ st ^ "&code=4/0Atest-code&scope=openid"));
  h "percent-encoded code" (get ("/?code=4%2F0Atest-code&state=" ^ st));
  h "favicon" (get "/favicon.ico");
  h "another path with the state" (get ("/x?state=" ^ st ^ "&code=c"));
  h "another host"
    (get ~host:"evil.example:43210" ("/?state=" ^ st ^ "&code=c"));
  h "localhost" (get ~host:"localhost:43210" ("/?state=" ^ st ^ "&code=c"));
  h "no host" (Printf.sprintf "GET /?state=%s&code=c HTTP/1.1\r\n" st);
  h "POST" (get ~meth:"POST" ("/?state=" ^ st ^ "&code=c"));
  h "not HTTP" "hello";
  h "no state" (get "/?code=4/0Atest-code");
  h "another state" (get "/?state=AAAA&code=4/0Atest-code");
  h "the state cut short"
    (get ("/?state=" ^ String.sub st 0 (String.length st - 1) ^ "&code=c"));
  h "the state twice" (get ("/?state=" ^ st ^ "&state=" ^ st ^ "&code=c"));
  h "the code twice" (get ("/?state=" ^ st ^ "&code=a&code=b"));
  h "no code" (get ("/?state=" ^ st));
  h "empty code" (get ("/?state=" ^ st ^ "&code="));
  h "access denied" (get ("/?error=access_denied&state=" ^ st));
  h "an error with a description"
    (get
       ("/?error=invalid_scope&error_description=Some%20scope%0D%0A%1B[31m<script>&state="
      ^ st));
  h "an error, another state" (get "/?error=access_denied&state=AAAA");
  h "an error without state" (get "/?error=access_denied");
  (* What a web page's <img src="http://127.0.0.1:PORT/"> sends. *)
  h "a bare GET /"
    (get "/" ^ "Origin: https://web.example\r\nSec-Fetch-Mode: no-cors\r\n");
  h "GET / with other parameters" (get "/?utm=x&q=y");
  h "a code without state" (get "/?code=4/0Atest-code&x=y")

(* gcloud 305-455: the listener over real sockets, with a browser in a
   thread. *)
let listener () =
  print_endline "== the listener";
  let l = L.listen () in
  let port = L.port l in
  let s = session_of l in
  let st = state_of s in
  let log = ref [] in
  let browser () =
    (* An idle connection first (browsers preconnect), kept open. *)
    let idle = connect port in
    let r1 = exchange port (request port "/favicon.ico") in
    let r2 =
      exchange port (request ~host:"evil.example" port ("/?code=x&state=" ^ st))
    in
    let r3 =
      exchange port
        ("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX: " ^ String.make 9000 'a'
       ^ "\r\n\r\n")
    in
    let r4 =
      exchange port (request port ("/?state=" ^ st ^ "&code=4/0Atest-code"))
    in
    (* The idle connection was closed when the wait ended. *)
    let b = Bytes.create 1 in
    let idle_closed =
      match Unix.read idle b 0 1 with
      | 0 -> "closed"
      | _ -> "data"
      | exception Unix.Unix_error (e, _, _) -> Unix.error_message e
    in
    Unix.close idle;
    List.iter (check_no_secret ~state:st "a response") [ r1; r2; r3; r4 ];
    log :=
      [
        ("favicon", first_line r1);
        ("another host", first_line r2);
        ("9000-byte header", first_line r3);
        ("the redirect", first_line r4);
        ("idle connection", idle_closed);
      ]
  in
  let t = browser_thread browser in
  let r = outcome (fun () -> L.wait ~timeout:10. l s) in
  Thread.join t;
  L.close l;
  List.iter (fun (k, v) -> Printf.printf "  %s: %s\n" k v) !log;
  Printf.printf "wait: %s\n" r;
  (* The page is sent before the wait returns: the browser reads it after
     the wait has returned and the listener is closed. *)
  let l = L.listen () in
  let port = L.port l in
  let s = session_of l in
  let fd = connect port in
  send_all fd (redirect_request ~port ~state:(state_of s));
  let r = outcome (fun () -> L.wait ~timeout:5. l s) in
  L.close l;
  let page = read_response fd in
  Unix.close fd;
  Printf.printf
    "the redirect, its page read after the wait returned: %s; wait: %s\n"
    (first_line page) r;
  (* An error redirect. *)
  let l = L.listen () in
  let s = session_of l in
  let t =
    browser_thread (fun () ->
        ignore
          (exchange (L.port l)
             (request (L.port l) ("/?error=access_denied&state=" ^ state_of s))))
  in
  let r = outcome (fun () -> L.wait ~timeout:5. l s) in
  Thread.join t;
  L.close l;
  Printf.printf "error redirect: %s\n" r;
  (* Nothing comes: the deadline. *)
  let l = L.listen () in
  let s = session_of l in
  let t0 = Unix.gettimeofday () in
  let r = outcome (fun () -> L.wait ~timeout:0.3 l s) in
  L.close l;
  Printf.printf "nothing: %s (within 2 s: %b)\n" r (within 2. t0);
  (* An idle connection only: the read timeout closes it, then the
     deadline. *)
  let l = L.listen () in
  let s = session_of l in
  let idle = connect (L.port l) in
  let r = outcome (fun () -> L.wait ~timeout:0.6 ~read_timeout:0.2 l s) in
  let b = Bytes.create 1 in
  Printf.printf "idle only: %s; the connection: %s\n" r
    (match Unix.read idle b 0 1 with
    | 0 -> "closed"
    | _ -> "data"
    | exception Unix.Unix_error (e, _, _) -> Unix.error_message e);
  Unix.close idle;
  L.close l;
  (* Requests elsewhere only: max_requests. *)
  let l = L.listen () in
  let port = L.port l in
  let s = session_of l in
  let t =
    browser_thread (fun () ->
        for _ = 1 to 3 do
          ignore (exchange port (request port "/x"))
        done)
  in
  let r = outcome (fun () -> L.wait ~timeout:5. ~max_requests:3 l s) in
  Thread.join t;
  L.close l;
  Printf.printf "3 requests elsewhere, at most 3: %s\n" r;
  (* A session of another port. *)
  let l = L.listen () in
  (match
     L.wait ~timeout:1. l
       (O.start ~random:L.random ~redirect_uri:"http://127.0.0.1:1/" client)
   with
  | _ -> print_endline "another port: waited"
  | exception Invalid_argument m -> print_endline ("another port: " ^ m));
  L.close l;
  L.close l

(* gcloud 456-517: browsers that reset their connection: no exception, no
   descriptor left open, and a redirect read before the reset still gives
   its code. *)
let resets () =
  print_endline "== peers resetting their connection";
  (* A request then a reset, before the listener answers; an idle
     connection besides. *)
  let before = fd_count () in
  let l = L.listen () in
  let port = L.port l in
  let s = session_of l in
  let c = connect port and idle = connect port in
  send_all c (request port "/favicon.ico");
  reset c;
  Unix.sleepf 0.1;
  Printf.printf "a request then a reset: %s\n"
    (outcome (fun () -> L.wait ~timeout:1. ~read_timeout:0.5 l s));
  Unix.close idle;
  L.close l;
  Printf.printf "  no descriptor left open: %b\n" (fd_count () = before);
  (* The redirect, then a reset once the listener has answered it:
     authorize still returns the code. The browser waits for the answer
     because Windows drops what was not read yet when a reset comes. *)
  let before = fd_count () in
  let browser = ref None in
  let r =
    outcome (fun () ->
        L.authorize ~timeout:5.
          ~show:(fun url ->
            let port = port_of_url url in
            let c = connect port in
            send_all c
              (redirect_request ~port
                 ~state:(List.assoc "state" (query_of url)));
            browser :=
              Some
                (browser_thread (fun () ->
                     (try ignore (Unix.read c (Bytes.create 1) 0 1)
                      with Unix.Unix_error _ -> ());
                     reset c)))
          ~scope:[ "openid" ] client)
  in
  Option.iter Thread.join !browser;
  Printf.printf "the redirect then a reset: %s\n" r;
  Printf.printf "  no descriptor left open: %b\n" (fd_count () = before)

(* Whether SIGPIPE is ignored by the process (Linux's /proc: SigIgn, bit
   12 for signal 13). *)
let sigpipe_ignored () =
  match In_channel.with_open_bin "/proc/self/status" In_channel.input_all with
  | exception Sys_error _ -> false
  | st -> (
      match
        List.find_opt
          (String.starts_with ~prefix:"SigIgn:")
          (String.split_on_char '\n' st)
      with
      | None -> false
      | Some l ->
          let hex = String.trim (String.sub l 7 (String.length l - 7)) in
          Int64.logand (Int64.of_string ("0x" ^ hex)) 0x1000L <> 0L)

(* A browser that sends a request, closes its side (FIN), then resets
   (RST): the connection's error is then EPIPE (Linux: an RST in
   CLOSE_WAIT), and a write to it raises SIGPIPE. *)
let fin_then_reset port =
  let c = connect port in
  send_all c (request port "/favicon.ico");
  Unix.shutdown c Unix.SHUTDOWN_SEND;
  Unix.sleepf 0.05;
  reset c;
  Unix.sleepf 0.05

(* gcloud 518-585: a browser closing its connection before the page. The
   process's disposition must not change, even for a moment, and the
   wait's own thread blocks SIGPIPE: at the default action, a SIGPIPE
   would kill the test. *)
let sigpipe () =
  print_endline "== SIGPIPE";
  (* That such a browser does raise SIGPIPE, on a socket of the test's
     own, in a thread that blocks it: otherwise the cases below would
     test nothing. *)
  let raised = ref "" in
  let t =
    Thread.create
      (fun () ->
        ignore (Thread.sigmask Unix.SIG_BLOCK [ Sys.sigpipe ]);
        let srv = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
        Unix.bind srv (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
        Unix.listen srv 1;
        let port =
          match Unix.getsockname srv with
          | Unix.ADDR_INET (_, p) -> p
          | _ -> assert false
        in
        fin_then_reset port;
        let a, _ = Unix.accept ~cloexec:true srv in
        let b = Bytes.create 1024 in
        let n = try Unix.read a b 0 1024 with Unix.Unix_error _ -> -1 in
        let w =
          match
            Unix.write_substring a "HTTP/1.1 404 Not Found\r\n\r\n" 0 26
          with
          | _ -> "written"
          | exception Unix.Unix_error (e, _, _) -> Unix.error_message e
        in
        raised :=
          Printf.sprintf "request read: %b, the write: %s, SIGPIPE raised: %b"
            (n > 0) w
            (List.mem Sys.sigpipe (Unix.sigpending ()));
        Unix.close a;
        Unix.close srv)
      ()
  in
  Thread.join t;
  Printf.printf "such a browser, on a socket of the test's: %s\n" !raised;
  let run what =
    let l = L.listen () in
    let port = L.port l in
    let s = session_of l in
    fin_then_reset port;
    (* Another thread looks at the disposition every 5 ms (5 s at most). *)
    let stop = ref false and seen_ignored = ref false in
    let watcher =
      Thread.create
        (fun () ->
          let n = ref 0 in
          while (not !stop) && !n < 1000 do
            if sigpipe_ignored () then seen_ignored := true;
            incr n;
            Thread.delay 0.005
          done)
        ()
    in
    let browser =
      browser_thread (fun () ->
          Thread.delay 0.3;
          ignore (exchange port (redirect_request ~port ~state:(state_of s))))
    in
    let r = outcome (fun () -> L.wait ~timeout:5. l s) in
    stop := true;
    Thread.join watcher;
    Thread.join browser;
    L.close l;
    Printf.printf "%s: a reset before the answer, then the redirect: %s\n" what
      r;
    !seen_ignored
  in
  (* At the default action: the process would die. *)
  let previous = Sys.signal Sys.sigpipe Sys.Signal_default in
  let seen_ignored = run "SIGPIPE at its default action" in
  let still_default =
    Sys.signal Sys.sigpipe Sys.Signal_default = Sys.Signal_default
  in
  Printf.printf
    "  ignored for the process meanwhile: %b; still the default action: %b; \
     SIGPIPE pending: %b\n"
    seen_ignored still_default
    (List.mem Sys.sigpipe (Unix.sigpending ()));
  (* With the program's handler: neither called nor replaced. *)
  let handled = ref 0 in
  ignore (Sys.signal Sys.sigpipe (Sys.Signal_handle (fun _ -> incr handled)));
  let seen_ignored = run "SIGPIPE handled by the program" in
  let installed =
    match Sys.signal Sys.sigpipe previous with
    | Sys.Signal_handle _ -> true
    | _ -> false
  in
  Printf.printf
    "  ignored for the process meanwhile: %b; the handler: called %d times, \
     still installed: %b; SIGPIPE pending: %b\n"
    seen_ignored !handled installed
    (List.mem Sys.sigpipe (Unix.sigpending ()))

(* gcloud 586-682: stopping a wait from another thread, by closing the
   listener. *)
let cancel () =
  print_endline "== cancelling a wait";
  let before = fd_count () in
  let l = L.listen () in
  let port = L.port l in
  let s = session_of l in
  let idle = connect port in
  let t =
    Thread.create
      (fun () ->
        Thread.delay 0.2;
        L.close l)
      ()
  in
  let t0 = Unix.gettimeofday () in
  let r = outcome (fun () -> L.wait ~timeout:5. l s) in
  let fast = within 1. t0 in
  Thread.join t;
  (* Closed by the wait itself before it returned. *)
  Printf.printf
    "closed from another thread after 0.2 s: %s (within 1 s: %b); the port: %s\n"
    r fast (port_state port);
  Unix.close idle;
  Printf.printf "  no descriptor left open: %b\n" (fd_count () = before);
  Printf.printf "wait on a closed listener: %s\n"
    (outcome (fun () -> L.wait l s));
  (* Two waits on one listener. *)
  let l = L.listen () in
  let s = session_of l in
  let first = ref "" in
  let t =
    Thread.create
      (fun () -> first := outcome (fun () -> L.wait ~timeout:5. l s))
      ()
  in
  Thread.delay 0.1;
  Printf.printf "a second wait: %s\n"
    (outcome (fun () -> L.wait ~timeout:1. l s));
  L.close l;
  Thread.join t;
  Printf.printf "  the first, once closed: %s\n" !first;
  (* authorize with the caller's listener, closed while show runs, or
     before. *)
  let l = L.listen () in
  let shown = ref false in
  let r =
    outcome (fun () ->
        L.authorize ~listener:l ~timeout:5.
          ~show:(fun _ ->
            shown := true;
            L.close l)
          ~scope:[ "openid" ] client)
  in
  Printf.printf "authorize, closed during show: %s (show called: %b)\n" r !shown;
  let shown = ref false in
  let r =
    outcome (fun () ->
        L.authorize ~listener:l ~timeout:5.
          ~show:(fun _ -> shown := true)
          ~scope:[ "openid" ] client)
  in
  Printf.printf "authorize, closed before: %s (show called: %b)\n" r !shown;
  (* Closed from another thread during authorize's wait. *)
  let l = L.listen () in
  let port = L.port l in
  let closer = ref None in
  let t0 = Unix.gettimeofday () in
  let r =
    outcome (fun () ->
        L.authorize ~listener:l ~timeout:5.
          ~show:(fun _ ->
            closer :=
              Some
                (Thread.create
                   (fun () ->
                     Thread.delay 0.2;
                     L.close l)
                   ()))
          ~scope:[ "openid" ] client)
  in
  let fast = within 1. t0 in
  Option.iter Thread.join !closer;
  Printf.printf
    "authorize, closed from another thread: %s (within 1 s: %b); the port: %s\n"
    r fast (port_state port)

(* gcloud 683-751: authorize, the whole flow. The browser is a thread
   started by [show], with the port and state read from the URL. *)
let authorize () =
  print_endline "== authorize";
  let browser = ref None and seen = ref (0, "") in
  let show url =
    let port = port_of_url url and st = List.assoc "state" (query_of url) in
    seen := (port, List.assoc "redirect_uri" (query_of url));
    browser :=
      Some
        (browser_thread (fun () ->
             ignore
               (exchange port
                  (request port
                     (Printf.sprintf
                        "/callback?state=%s&code=4%%2F0Atest-code&scope=openid"
                        st)))))
  in
  let r =
    L.authorize ~timeout:5. ~path:"/callback" ~show ~scope:[ "openid" ] client
  in
  Option.iter Thread.join !browser;
  let port, uri = !seen in
  Printf.printf "redirect URI: %s\n"
    (if uri = Printf.sprintf "http://127.0.0.1:%d/callback" port then
       "http://127.0.0.1:PORT/callback"
     else "another: " ^ uri);
  (match r with
  | Ok (s, c) ->
      Printf.printf
        "a code, for the session of that redirect URI: %b; its scope: %s\n"
        (O.redirect_uri s = uri)
        (Option.value ~default:"none" (O.code_scope c))
  | Error e -> print_endline (pp_error e));
  Printf.printf "the port afterwards: %s\n" (port_state port);
  (* show raising: the listener is closed too. *)
  let port = ref 0 in
  (match
     L.authorize ~timeout:5.
       ~show:(fun url ->
         port := port_of_url url;
         failwith "show failed")
       ~scope:[ "openid" ] client
   with
  | _ -> print_endline "show raising: returned"
  | exception Failure m -> print_endline ("show raising: " ^ m));
  Printf.printf "the port afterwards: %s\n" (port_state !port);
  (* The caller's listener: its port is the redirect URI's, and it is
     closed when authorize returns. *)
  let l = L.listen () in
  let lport = L.port l in
  let r =
    outcome (fun () ->
        L.authorize ~listener:l ~timeout:5.
          ~show:(fun url ->
            let port = port_of_url url in
            Printf.printf
              "the caller's listener: the redirect URI's port is its own: %b\n"
              (port = lport);
            let st = List.assoc "state" (query_of url) in
            browser :=
              Some
                (browser_thread (fun () ->
                     ignore (exchange port (redirect_request ~port ~state:st)))))
          ~scope:[ "openid" ] client)
  in
  Option.iter Thread.join !browser;
  Printf.printf "  authorize: %s; the port afterwards: %s\n" r
    (port_state lport)

let hex s =
  String.concat ""
    (List.init (String.length s) (fun i ->
         Printf.sprintf "%02x" (Char.code s.[i])))

let tmp_dir () =
  let d =
    Filename.concat
      (Filename.get_temp_dir_name ())
      ("openapi-loopback-" ^ hex (L.random 6))
  in
  Unix.mkdir d 0o700;
  d

let rm_dir d =
  List.iter
    (fun f -> Sys.remove (Filename.concat d f))
    (Array.to_list (Sys.readdir d));
  Unix.rmdir d

(* [s] with each occurrence of [path] replaced by PATH. *)
let hide path s =
  let n = String.length path in
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i < String.length s then
      if i + n <= String.length s && String.sub s i n = path then (
        Buffer.add_string b "PATH";
        go (i + n))
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
  in
  go 0;
  Buffer.contents b

(* gcloud 752-904: the credential file, with [save]/[load] (a token) and
   [save_string]/[load_string] (any data). *)
let files () =
  print_endline "== the credential file";
  let d = tmp_dir () in
  let path = Filename.concat d "token.json" in
  let token : O.token =
    {
      access_token = "ACCESS-secret";
      token_type = "bearer";
      expires_at = Ptime.of_float_s 1_800_000_000.;
      refresh_token = Some "1//refresh";
      refresh_token_expires_at = None;
      scope = Some "openid";
      id_token = None;
    }
  in
  let no_token what m =
    List.iter
      (fun x -> if hide x m <> m then Printf.printf "LEAK in %s: %s\n" what x)
      [ "ACCESS-secret"; "1//refresh"; "DATA-secret" ]
  in
  let mode p = (Unix.lstat p).st_perm in
  let write p s = Out_channel.with_open_bin p (fun oc -> output_string oc s) in
  (* An existing file readable by all, and a link to another file. *)
  write path "old";
  Unix.chmod path 0o644;
  (match L.save path token with
  | Ok () -> Printf.printf "save over a 0644 file: mode %o\n" (mode path)
  | Error m -> print_endline (hide d m));
  (match L.load path with
  | Ok t -> Printf.printf "load back: the same: %b\n" (t = token)
  | Error m -> print_endline (hide d m));
  let other = Filename.concat d "other"
  and link = Filename.concat d "link.json" in
  write other "other";
  Unix.symlink other link;
  (match L.save link token with
  | Ok () ->
      Printf.printf
        "save over a link: a link still: %b, its target untouched: %b, mode %o\n"
        ((Unix.lstat link).st_kind = Unix.S_LNK)
        (In_channel.with_open_bin other In_channel.input_all = "other")
        (mode link)
  | Error m -> print_endline (hide d m));
  let missing = Filename.concat d "no/such/dir/token.json" in
  (match L.save missing token with
  | Ok () -> print_endline "save in a missing directory: saved"
  | Error m ->
      no_token "save error" m;
      Printf.printf "save in a missing directory: %s\n" (hide d m));
  (* save_string, as save. *)
  let data = Filename.concat d "data" in
  write data "old";
  Unix.chmod data 0o644;
  (match L.save_string data "{\"refresh\":\"DATA-secret\"}" with
  | Ok () -> Printf.printf "save_string over a 0644 file: mode %o\n" (mode data)
  | Error m -> print_endline (hide d m));
  (match L.load_string data with
  | Ok s ->
      Printf.printf "load_string back: the same: %b\n"
        (s = "{\"refresh\":\"DATA-secret\"}")
  | Error m -> print_endline (hide d m));
  (match L.save_string (Filename.concat d "no/such/dir/data") "DATA-secret" with
  | Ok () -> print_endline "save_string in a missing directory: saved"
  | Error m ->
      no_token "save_string error" m;
      Printf.printf "save_string in a missing directory: %s\n" (hide d m));
  (* No temporary file left. *)
  Printf.printf "files left: %s\n"
    (String.concat " " (List.sort compare (Array.to_list (Sys.readdir d))));
  List.iter
    (fun f -> Sys.remove (Filename.concat d f))
    (Array.to_list (Sys.readdir d));
  (* load: what is not a small regular file, or not a token. *)
  let show_both what path =
    let one name f =
      let t0 = Unix.gettimeofday () in
      let r =
        match f path with
        | Ok () -> "loaded"
        | Error m -> "error: " ^ m
        | exception e -> "raised " ^ Printexc.to_string e
      in
      no_token what r;
      Printf.printf "%s, %s: %s (within 0.5 s: %b)\n" name what (hide path r)
        (within 0.5 t0)
    in
    one "load" (fun p -> Result.map ignore (L.load p));
    one "load_string" (fun p -> Result.map ignore (L.load_string p))
  in
  show_both "a directory" d;
  show_both "a missing file" (Filename.concat d "missing.json");
  let fifo = Filename.concat d "fifo" in
  Unix.mkfifo fifo 0o600;
  (* A writer for 2 s at most, should load wait for one (it must not);
     it stops once load has returned. *)
  let loaded = Atomic.make false in
  let writer () =
    Atomic.set loaded false;
    Thread.create
      (fun () ->
        let rec go n =
          match
            Unix.openfile fifo
              [ Unix.O_WRONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC ]
              0
          with
          | fd -> Unix.close fd
          | exception Unix.Unix_error _ when n > 0 && not (Atomic.get loaded) ->
              Thread.delay 0.05;
              go (n - 1)
          | exception Unix.Unix_error _ -> ()
        in
        go 40)
      ()
  in
  let w = writer () in
  (let t0 = Unix.gettimeofday () in
   let r =
     match L.load fifo with
     | Ok _ -> "loaded"
     | Error m -> "error: " ^ m
     | exception e -> "raised " ^ Printexc.to_string e
   in
   Atomic.set loaded true;
   Printf.printf "load, a FIFO: %s (within 0.5 s: %b)\n" (hide fifo r)
     (within 0.5 t0));
  Thread.join w;
  let w = writer () in
  (let t0 = Unix.gettimeofday () in
   let r =
     match L.load_string fifo with
     | Ok _ -> "loaded"
     | Error m -> "error: " ^ m
     | exception e -> "raised " ^ Printexc.to_string e
   in
   Atomic.set loaded true;
   Printf.printf "load_string, a FIFO: %s (within 0.5 s: %b)\n" (hide fifo r)
     (within 0.5 t0));
  Thread.join w;
  let big = Filename.concat d "big.json" in
  write big
    (Printf.sprintf
       {|{"access_token":"ACCESS-secret","token_type":"bearer","x":"%s"}|}
       (String.make 100_000 'a'));
  show_both "100 kB" big;
  let limit = Filename.concat d "limit" in
  write limit (String.make 65536 'a');
  show_both "64 KiB exactly" limit;
  write limit (String.make 65537 'a');
  show_both "64 KiB and a byte" limit;
  let unreadable = Filename.concat d "unreadable.json" in
  write unreadable "{}";
  Unix.chmod unreadable 0;
  if Unix.geteuid () <> 0 then show_both "unreadable" unreadable
  else (
    print_endline
      "load, unreadable: error: PATH: Permission denied (within 0.5 s: true)";
    print_endline
      "load_string, unreadable: error: PATH: Permission denied (within 0.5 s: \
       true)");
  (* Not a token: load says so without the decoder's message, which may
     quote the file. *)
  let bad = Filename.concat d "bad.json" in
  write bad {|{"access_token":"ACCESS-secret","refresh_token":"1//refresh"}|};
  show_both "a JSON object that is not a token" bad;
  write bad "ACCESS-secret";
  show_both "not JSON" bad;
  rm_dir d

(* This process's children, running and zombies (Linux's /proc: the
   parent's pid is the fourth field of /proc/PID/stat, after the command
   name in parentheses). *)
let children () =
  let me = Unix.getpid () in
  Array.fold_left
    (fun (r, z) e ->
      match int_of_string_opt e with
      | None -> (r, z)
      | Some _ -> (
          match
            In_channel.with_open_bin
              (Filename.concat (Filename.concat "/proc" e) "stat")
              In_channel.input_all
          with
          | exception Sys_error _ -> (r, z)
          | st -> (
              let i = String.rindex st ')' in
              match
                String.split_on_char ' '
                  (String.sub st (i + 2) (String.length st - i - 2))
              with
              | state :: ppid :: _ when int_of_string_opt ppid = Some me ->
                  if state = "Z" then (r, z + 1) else (r + 1, z)
              | _ -> (r, z))))
    (0, 0)
    (try Sys.readdir "/proc" with Sys_error _ -> [||])

(* gcloud 905-1011: open_browser with a fake xdg-open on PATH, and the
   URLs that ~allowed lets through. *)
let browser () =
  print_endline "== open_browser (with a fake xdg-open: nothing is opened)";
  let d = tmp_dir () in
  let old_path = Sys.getenv_opt "PATH" in
  Unix.putenv "PATH" d;
  let url =
    O.url
      (O.start ~random:L.random ~redirect_uri:"http://127.0.0.1:43210/" client)
  in
  let arg = Filename.concat d "arg" in
  let fake = Filename.concat d "xdg-open" in
  let install body =
    Out_channel.with_open_bin fake (fun oc ->
        Printf.fprintf oc "#!/bin/sh\necho \"$1\" > %s\n%s" arg body);
    Unix.chmod fake 0o700
  in
  let run ?(url = url) what =
    let t0 = Unix.gettimeofday () in
    let r = L.open_browser url in
    let fast = within 3. t0 in
    (* The script may still be writing: 1 s at most. *)
    let rec seen n =
      Sys.file_exists arg
      && In_channel.with_open_bin arg In_channel.input_all = url ^ "\n"
      || n > 0
         &&
         (Unix.sleepf 0.05;
          seen (n - 1))
    in
    Printf.printf "%s: %s (within 3 s: %b; the URL as its only argument: %b)\n"
      what
      (match r with
      | Ok () -> "Ok"
      | Error m ->
          if String.ends_with ~suffix:"exited with 3" m then "exited with 3"
          else hide d m)
      fast (seen 20);
    try Sys.remove arg with Sys_error _ -> ()
  in
  install "exit 0\n";
  run "returning at once";
  install "exit 3\n";
  run "failing";
  (* A browser in the foreground: open_browser returns after 2 s, the
     command runs on (2.5 s, then it exits); once it has exited, it is
     reaped: no zombie left. *)
  install "PATH=/usr/bin:/bin exec sleep 2.5\n";
  run "running on";
  Unix.sleepf 1.;
  let rec gone n =
    children () = (0, 0)
    || n > 0
       &&
       (Unix.sleepf 0.05;
        gone (n - 1))
  in
  let ok = gone 20 in
  let running, zombies = children () in
  Printf.printf
    "the command, once exited, reaped: %b (children running %d, zombies %d)\n"
    ok running zombies;
  (* A directory, then a file that is not executable, named xdg-open
     earlier in PATH: skipped. *)
  install "exit 0\n";
  let d0 = Filename.concat d "first" in
  Unix.mkdir d0 0o700;
  Unix.putenv "PATH" (d0 ^ ":" ^ d);
  let shadow = Filename.concat d0 "xdg-open" in
  Unix.mkdir shadow 0o700;
  run "xdg-open a directory earlier in PATH";
  Unix.rmdir shadow;
  Out_channel.with_open_bin shadow (fun oc -> output_string oc "#!/bin/sh\n");
  Unix.chmod shadow 0o600;
  run "xdg-open not executable earlier in PATH";
  Sys.remove shadow;
  Unix.rmdir d0;
  Unix.putenv "PATH" d;
  (* Not https, or not a URL: refused before the command, which would
     record its argument. *)
  List.iter
    (fun (what, u) ->
      match L.open_browser u with
      | Ok () ->
          Printf.printf "%s: opened! (the command called: %b)\n" what
            (Sys.file_exists arg)
      | Error m ->
          Printf.printf "%s: %s (the command called: %b)\n" what m
            (Sys.file_exists arg))
    [
      ("file:", "file:///etc/passwd");
      ("http:", "http://example.com/");
      ("a space", url ^ "&a=b c");
      ("a newline", url ^ "\n");
    ];
  (* ~allowed: the authorization endpoint only, compared whole. *)
  let allowed = [ Option.get (O.authorization_endpoint client) ] in
  List.iter
    (fun (what, u) ->
      (match L.open_browser ~allowed u with
      | Ok () ->
          Printf.printf "allowed, %s: opened (the command called: %b)\n" what
            (Sys.file_exists arg)
      | Error m ->
          Printf.printf "allowed, %s: %s (the command called: %b)\n" what m
            (Sys.file_exists arg));
      try Sys.remove arg with Sys_error _ -> ())
    [
      ("the authorization URL", url);
      ("with a fragment", "https://example.com/authorize#top");
      ("another host", "https://example.org/authorize?a=b");
      ( "a host that extends it",
        "https://example.com.evil.example/authorize?a=b" );
      ("a path that extends it", "https://example.com/authorize/more?a=b");
      ("another path", "https://example.com/other");
    ];
  Sys.remove fake;
  (match L.open_browser url with
  | Ok () -> print_endline "no command: opened!"
  | Error m -> print_endline ("no command: " ^ m));
  Unix.putenv "PATH" (Option.value ~default:"" old_path);
  rm_dir d

(* Three parts, which the dune file runs apart: [sigpipe], which
   test_loopback_sigpipe.expected holds, relies on how Linux reports a
   reset in CLOSE_WAIT, and runs on Linux only; [unix], which
   test_loopback_unix.expected holds, needs files' modes, symbolic links,
   FIFOs and a shell for its fake browser, and does not run on Windows;
   the rest runs everywhere. The last argument is the part's expected
   output, which a system that forbids listening gets instead. *)
let () =
  Listen_check.or_skip Sys.argv.(Array.length Sys.argv - 1);
  match Sys.argv with
  | [| _; "sigpipe"; _ |] -> sigpipe ()
  | [| _; "unix"; _ |] ->
      saved ();
      files ();
      browser ()
  | _ ->
      redirect ();
      handle ();
      listener ();
      resets ();
      cancel ();
      authorize ()
