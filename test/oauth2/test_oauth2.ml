(* Openapi_oauth2 with a scripted runner: each request is printed as
   Openapi_runner.to_http makes it, and answered with a status and a body
   through Openapi_runner.of_http, as a runner does. Secrets, codes and
   tokens are made up. *)
module O = Openapi_oauth2

module Io = struct
  type 'a t = 'a

  let return x = x
  let bind x f = f x
  let map f x = f x
  let fail e = raise e
  let catch f h = try f () with e -> h e
end

(* The answers to come, in order. *)
let script : (int * string) list ref = ref []

(* The headers of the next answer, none by default. *)
let next_headers : (string * string) list ref = ref []

(* Whether to print the requests. *)
let verbose = ref true

module Runner = struct
  module Io = Io

  type client = unit

  let run () op =
    let base_url =
      Option.value ~default:"https://api.example.com"
        (Openapi_runtime.request_base_url ~default:(Some "https://api.example.com") op)
    in
    let r = Openapi_runner.to_http ~base_url ~auth:(Openapi_runner.Headers []) op in
    let headers = List.filter (fun (k, _) -> k <> "User-Agent") r.headers in
    if !verbose then (
    Printf.printf "  > %s %s\n" r.meth r.url;
    List.iter (fun (k, v) -> Printf.printf "    %s: %s\n" k v) headers;
    Option.iter (Printf.printf "    %s\n") r.body);
    match !script with
    | (status, body) :: rest ->
        script := rest;
        let headers = !next_headers in
        next_headers := [];
        Openapi_runner.of_http ~headers op ~status body
    | [] -> failwith "no answer left in the script"
end

module Lock = struct
  type t = unit

  let create () = ()
  let with_lock () f = f ()
end

module M = O.Make (Runner) (Lock)

(* A clock that only moves when told. *)
let clock = ref (Option.get (Ptime.of_float_s 1_800_000_000.))
let now () = !clock
let advance s = clock := Option.get (Ptime.add_span !clock (Ptime.Span.of_int_s s))
let time t = Openapi_runtime.date_time_to_string t
let opt f = function Some x -> f x | None -> "-"

let pp_token (t : O.token) =
  Printf.printf "  token %s (%s), expires %s, refresh %s (expires %s), scope %s, id_token %s\n" t.access_token
    t.token_type (opt time t.expires_at) (opt Fun.id t.refresh_token)
    (opt time t.refresh_token_expires_at)
    (opt (Printf.sprintf "%S") t.scope)
    (opt Fun.id t.id_token)

let pp_result pp = function Ok x -> pp x | Error e -> Format.printf "  error: %a@." O.pp_error e
let section s = Printf.printf "\n%s\n" s

let github =
  O.client ~client_secret:"SECRET" ~authorization_endpoint:"https://github.com/login/oauth/authorize"
    ~device_authorization_endpoint:"https://github.com/login/device/code"
    ~token_endpoint:"https://github.com/login/oauth/access_token" "Iv1.CLIENT"

let device_answer =
  {|{"device_code":"DEVICE","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}|}

let token_answer =
  {|{"access_token":"ghu_ACCESS","expires_in":28800,"refresh_token":"ghr_REFRESH","refresh_token_expires_in":15897600,"scope":"","token_type":"bearer"}|}

let sleeps = ref []
let sleep d = sleeps := d :: !sleeps

let device () =
  match M.device ~now () github with
  | Ok d -> d
  | Error e -> Format.kasprintf failwith "%a" O.pp_error e

let () =
  section "Clients:";
  List.iter
    (fun url ->
      match O.client ~token_endpoint:url "id" with
      | _ -> Printf.printf "  %s: ok\n" url
      | exception Invalid_argument m -> Printf.printf "  %s: %s\n" url m)
    [ "https://example.com/token"; "https://example.com"; "ftp://example.com/token"; "https://example.com/t?x=1" ];

  section "Device flow: the code, without the client secret:";
  script := [ (200, device_answer) ];
  let d = device () in
  Printf.printf "  user code %s at %s, expires %s\n" (O.user_code d) (O.verification_uri d)
    (time (O.device_expires_at d));

  section "Device flow: pending, slow_down, pending, then the token (GitHub's 200s):";
  script :=
    [
      (200, {|{"error":"authorization_pending","error_description":"The authorization request is still pending."}|});
      (200, {|{"error":"slow_down","error_description":"Too many requests have been made in the same timeframe.","interval":10}|});
      (200, {|{"error":"authorization_pending"}|});
      (200, token_answer);
    ];
  sleeps := [];
  pp_result pp_token (M.poll ~now ~sleep () github d);
  Printf.printf "  slept %s\n" (String.concat ", " (List.rev_map (Printf.sprintf "%gs") !sleeps));

  section "Device flow: the user said no (a 200):";
  script := [ (200, {|{"error":"access_denied","error_description":"The authorization request was denied."}|}) ];
  pp_result pp_token (M.poll ~now ~sleep () github d);

  section "Device flow: an RFC server's 400:";
  script := [ (400, {|{"error":"expired_token"}|}) ];
  pp_result pp_token (M.poll ~now ~sleep () github d);

  section "Device flow: a server error, not OAuth's:";
  script := [ (502, {|{"message":"Bad gateway"}|}) ];
  pp_result pp_token (M.poll ~now ~sleep () github d);

  section "Device flow: a redirect is an answer, not followed:";
  script := [ (302, "") ];
  pp_result pp_token (M.poll ~now ~sleep () github d);
  script := [ (302, "") ];
  next_headers := [ ("Location", "https://example.com/login") ];
  pp_result pp_token (M.poll ~now ~sleep () github d);

  section "Device flow: the codes expire while the user waits:";
  script := [ (200, device_answer) ];
  let d = device () in
  script := List.init 200 (fun _ -> (200, {|{"error":"authorization_pending"}|}));
  verbose := false;
  let n = ref 0 in
  let sleep s =
    incr n;
    advance (int_of_float s)
  in
  pp_result pp_token (M.poll ~now ~sleep () github d);
  Printf.printf "  after %d requests\n" !n;
  verbose := true;
  script := [];

  section "Web flow: the authorization URL:";
  let counter = ref 0 in
  let random n =
    incr counter;
    String.make n (Char.chr (64 + !counter))
  in
  let s = O.start ~random ~redirect_uri:"http://127.0.0.1:4321/callback" ~params:[ ("login", "octocat") ] github in
  Printf.printf "  %s\n" (O.url s);
  (match O.start ~random ~redirect_uri:"x" ~params:[ ("state", "x") ] github with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  (match O.start ~random:(fun n -> String.make n 'x') ~redirect_uri:"x" github with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  Printf.printf "  challenge of RFC 7636 appendix B (E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM): %s\n"
    (O.Pkce.challenge "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");

  section "Web flow: redirects:";
  let state =
    (* The session's state, from its URL. *)
    let q = List.nth (String.split_on_char '?' (O.url s)) 1 in
    List.find_map
      (fun kv -> match String.split_on_char '=' kv with [ "state"; v ] -> Some v | _ -> None)
      (String.split_on_char '&' q)
    |> Option.get
  in
  List.iter
    (fun q ->
      Printf.printf "  ?%s:\n" q;
      match O.redirect s q with
      | None -> print_endline "    not a redirect"
      | Some (Ok _) -> print_endline "    a code"
      | Some (Error e) -> Format.printf "    %a@." O.pp_error e)
    [
      "";
      "foo=bar";
      "code=CODE";
      "code=CODE&state=" ^ String.make 43 'Z';
      "code=CODE&state=" ^ state;
      "code=CODE&code=CODE2&state=" ^ state;
      "state=" ^ state;
      "error=access_denied&error_description=The+user+has+denied+your+application+access.&state=" ^ state;
    ];

  section "Web flow: the exchange, with the verifier and the secret:";
  let code = match O.redirect s ("code=CODE&state=" ^ state) with Some (Ok c) -> c | _ -> assert false in
  script := [ (200, {|{"access_token":"ghu_ACCESS","expires_in":"28800","token_type":"Bearer","id_token":"ID"}|}) ];
  pp_result pp_token (M.exchange ~now () s code);
  script := [ (200, {|{"error":"bad_verification_code","error_description":"The code passed is incorrect or expired."}|}) ];
  pp_result pp_token (M.exchange ~now () s code);
  script := [ (200, {|{"access_token":"x","token_type":"mac"}|}) ];
  pp_result pp_token (M.exchange ~now () s code);
  script := [ (200, {|{"token_type":"bearer"}|}) ];
  pp_result pp_token (M.exchange ~now () s code);
  script := [ (200, "access_token=x&token_type=bearer") ];
  pp_result pp_token (M.exchange ~now () s code);

  section "The system's clock, the default ~now, in each mode:";
  script := [ (200, token_answer) ];
  verbose := false;
  (match M.exchange () s code with
  | Ok { expires_at = Some e; _ } ->
      Printf.printf "  expires after 2026: %b\n" (Ptime.is_later e ~than:(Option.get (Ptime.of_date (2026, 1, 1))))
  | _ -> print_endline "  no expiry");
  verbose := true;

  section "Refresh: a new refresh token, or the old one kept:";
  let t =
    match Openapi_runtime.decode_json O.token_jsont {|{"access_token":"ghu_OLD","token_type":"bearer","refresh_token":"ghr_OLD","expires_at":"2027-01-15T08:00:00Z"}|} with
    | Ok t -> t
    | Error e -> failwith e
  in
  script := [ (200, token_answer) ];
  pp_result pp_token (M.refresh ~now () github t);
  script := [ (200, {|{"access_token":"ya29.NEW","expires_in":3599,"token_type":"Bearer"}|}) ];
  pp_result pp_token (M.refresh ~now () github t);
  script := [ (200, {|{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}|}) ];
  pp_result pp_token (M.refresh ~now () github t);
  pp_result pp_token (M.refresh ~now () github { t with refresh_token = None });

  section "Tokens saved and read back:";
  (script := [ (200, token_answer) ];
   match M.refresh ~now () github t with
   | Ok t -> (
       let json = match Jsont_bytesrw.encode_string O.token_jsont t with Ok s -> s | Error e -> e in
       Printf.printf "  %s\n" json;
       match Openapi_runtime.decode_json O.token_jsont json with
       | Ok t' -> Printf.printf "  the same back: %b\n" (t = t')
       | Error e -> print_endline e)
   | Error _ -> ());

  section "The credentials provider:";
  let saved = ref [] in
  let on_refresh (t : O.token) = saved := t.access_token :: !saved in
  let t0 : O.token =
    {
      access_token = "ghu_ONE";
      token_type = "bearer";
      expires_at = Ptime.add_span (now ()) (Ptime.Span.of_int_s 3600);
      refresh_token = Some "ghr_ONE";
      refresh_token_expires_at = None;
      scope = None;
      id_token = None;
    }
  in
  let creds = M.credentials ~now ~on_refresh () github t0 in
  let show what h = Printf.printf "  %s: %s\n" what (String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ v) h)) in
  show "fresh" (creds ());
  advance 3400;
  script := [ (200, {|{"access_token":"ghu_TWO","expires_in":28800,"refresh_token":"ghr_TWO","token_type":"bearer"}|}) ];
  show "five minutes before it expires" (creds ());
  show "again" (creds ());
  show "an old token rejected" (creds ~rejected:[ ("Authorization", "Bearer ghu_ONE") ] ());
  script := [ (200, {|{"access_token":"ghu_THREE","expires_in":28800,"refresh_token":"ghr_THREE","token_type":"bearer"}|}) ];
  show "the current token rejected" (creds ~rejected:[ ("Authorization", "Bearer ghu_TWO") ] ());
  Printf.printf "  saved: %s\n" (String.concat ", " (List.rev !saved));
  script := [ (200, {|{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}|}) ];
  (match creds ~rejected:[ ("Authorization", "Bearer ghu_THREE") ] () with
  | h -> show "refused" h
  | exception Openapi_runner.Error e -> Format.printf "  refused: %a@." Openapi_runner.pp_error e);
  let fixed = M.credentials ~now () github { t0 with refresh_token = None; expires_at = None } in
  show "no refresh token, rejected" (fixed ~rejected:[ ("Authorization", "Bearer ghu_ONE") ] ())
