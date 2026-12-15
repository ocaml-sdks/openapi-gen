(* The loopback listener in a process with more than 1024 open descriptors
   (ported from gcloud's test/consent/test_consent_fds.ml): its socket and
   the connections it accepts are numbered above FD_SETSIZE, which
   select(2) cannot watch. Run by the dune rule with a soft limit of at
   least 2048 descriptors (raised there if the hard limit allows; skipped
   otherwise). Bounded: 1100 descriptors, the listener's deadlines, socket
   timeouts on the browser's side. *)

module O = Openapi_oauth2
module L = Openapi_oauth2_loopback

let client =
  O.client ~authorization_endpoint:"https://example.com/authorize"
    ~token_endpoint:"https://example.com/token" "CLIENT"

(* On Unix a descriptor is its number. *)
let number (fd : Unix.file_descr) : int = Obj.magic fd

let connect port =
  let fd = Unix.socket ~cloexec:true Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt_float fd Unix.SO_RCVTIMEO 5.;
  Unix.setsockopt_float fd Unix.SO_SNDTIMEO 5.;
  Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
  fd

let exchange port raw =
  let fd = connect port in
  Fun.protect
    ~finally:(fun () -> Unix.close fd)
    (fun () ->
      (try ignore (Unix.write_substring fd raw 0 (String.length raw))
       with Unix.Unix_error _ -> ());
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
      let r = Buffer.contents b in
      match String.index_opt r '\r' with
      | Some i -> String.sub r 0 i
      | None -> r)

let state s =
  let q = List.nth (String.split_on_char '?' (O.url s)) 1 in
  List.find_map
    (fun kv ->
      match String.split_on_char '=' kv with
      | [ "state"; v ] -> Some v
      | _ -> None)
    (String.split_on_char '&' q)
  |> Option.get

let result f =
  match f () with
  | Ok _ -> "a code"
  | Error e -> Format.asprintf "%a" O.pp_error e
  | exception e -> "raised " ^ Printexc.to_string e

let () =
  Listen_check.or_skip Sys.argv.(1);
  let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  let held = ref [] in
  (try
     while number null + List.length !held < 1100 do
       held := Unix.dup ~cloexec:true null :: !held
     done
   with Unix.Unix_error (e, _, _) ->
     Printf.eprintf "test_loopback_fds: dup: %s\n" (Unix.error_message e);
     exit 2);
  let probe = Unix.dup null in
  Printf.printf "the next descriptor is above 1024: %b\n" (number probe > 1024);
  Unix.close probe;
  (* A browser: an idle preconnect, a request elsewhere, the redirect. Its
     thread blocks SIGPIPE: the test's own writes are not what is tested. *)
  let l = L.listen () in
  let port = L.port l in
  let s = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
  let log = ref [] in
  let browser () =
    (try ignore (Thread.sigmask Unix.SIG_BLOCK [ Sys.sigpipe ])
     with Invalid_argument _ -> ());
    let idle = connect port in
    let req target =
      Printf.sprintf "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" target port
    in
    let r1 = exchange port (req "/favicon.ico") in
    let r2 = exchange port (req ("/?state=" ^ state s ^ "&code=4/0Atest")) in
    Unix.close idle;
    log := [ ("favicon", r1); ("the redirect", r2) ]
  in
  let t = Thread.create browser () in
  let r = result (fun () -> L.wait ~timeout:10. l s) in
  Thread.join t;
  L.close l;
  List.iter (fun (k, v) -> Printf.printf "  %s: %s\n" k v) !log;
  Printf.printf "wait: %s\n" r;
  (* Nothing comes: the deadline. *)
  let l = L.listen () in
  let s = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
  let t0 = Unix.gettimeofday () in
  let r = result (fun () -> L.wait ~timeout:0.3 l s) in
  L.close l;
  Printf.printf "nothing: %s (within 2 s: %b)\n" r
    (Unix.gettimeofday () -. t0 < 2.);
  List.iter Unix.close !held;
  Unix.close null
