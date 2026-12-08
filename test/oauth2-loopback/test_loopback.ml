(* Openapi_oauth2_loopback over real sockets on 127.0.0.1: requests that
   the listener ignores, then the redirect; a wait stopped by [close]; a
   token saved and read back. *)
module O = Openapi_oauth2
module L = Openapi_oauth2_loopback

let client =
  O.client ~authorization_endpoint:"https://example.com/authorize" ~token_endpoint:"https://example.com/token" "CLIENT"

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
       (fun kv -> match String.split_on_char '=' kv with [ "state"; v ] -> Some v | _ -> None)
       (String.split_on_char '&' q))

let get ?(host = "") port target =
  let host = if host = "" then Printf.sprintf "127.0.0.1:%d" port else host in
  Printf.sprintf "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" target host

let result = function
  | Ok _ -> "a code"
  | Error e -> Format.asprintf "%a" O.pp_error e

let () =
  print_endline "The redirect, after requests to ignore:";
  let l = L.listen () in
  let port = L.port l in
  let session = O.start ~random:L.random ~redirect_uri:(L.redirect_uri ~path:"/callback" l) client in
  let state = state_of session in
  let requests =
    [
      ("another path", get port "/favicon.ico");
      ("another host", get ~host:"evil.example:80" port ("/callback?code=X&state=" ^ state));
      ("no parameters", get port "/callback");
      ("POST", Printf.sprintf "POST /callback?code=X&state=%s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n\r\n" state port);
      ("too large", get port ("/callback?x=" ^ String.make 9000 'a'));
      ("the redirect", get port ("/callback?code=CODE&state=" ^ state));
    ]
  in
  let statuses = ref [] in
  let t =
    Thread.create
      (fun () -> List.iter (fun (what, r) -> statuses := (what, send port r) :: !statuses) requests)
      ()
  in
  let r = L.wait ~timeout:10. l session in
  Thread.join t;
  List.iter (fun (what, s) -> Printf.printf "  %s: %s\n" what s) (List.rev !statuses);
  Printf.printf "  wait: %s\n" (result r);
  L.close l;

  print_endline "A redirect with another state:";
  let l = L.listen () in
  let port = L.port l in
  let session = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
  let t = Thread.create (fun () -> ignore (send port (get port "/?code=CODE&state=OTHER"))) () in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:10. l session));
  Thread.join t;
  L.close l;

  print_endline "The user said no:";
  let l = L.listen () in
  let port = L.port l in
  let session = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
  let t =
    Thread.create
      (fun () -> ignore (send port (get port ("/?error=access_denied&state=" ^ state_of session))))
      ()
  in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:10. l session));
  Thread.join t;
  L.close l;

  print_endline "Closed from another thread:";
  let l = L.listen () in
  let session = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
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
  let session = O.start ~random:L.random ~redirect_uri:(L.redirect_uri l) client in
  Printf.printf "  wait: %s\n" (result (L.wait ~timeout:0.2 l session));
  (match L.wait l (O.start ~random:L.random ~redirect_uri:"http://127.0.0.1:1/" client) with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  L.close l;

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
  Printf.printf "  mode %o\n" ((Unix.stat path).st_perm);
  (match L.load path with Ok t -> Printf.printf "  the same back: %b\n" (t = token) | Error e -> print_endline e);
  let oc = open_out path in
  output_string oc "{\"secret\": \"x\"";
  close_out oc;
  (match L.load path with Ok _ -> () | Error e -> Printf.printf "  %s\n" e);
  Sys.remove path;
  match L.load "." with Ok _ -> () | Error e -> Printf.printf "  %s\n" e
