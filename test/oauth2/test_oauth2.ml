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

(* Whether the last request may be sent again ([Openapi_runtime.idempotent]). *)
let last_idempotent = ref None

(* The requests sent, and those whose bodies are marked as secrets
   ([Openapi_runtime.secret]), which the runners leave out of their
   logs. *)
let sent = ref 0
let secret = ref 0

module Runner = struct
  module Io = Io

  type client = unit

  let run () op =
    let base_url =
      Option.value ~default:"https://api.example.com"
        (Openapi_runtime.request_base_url
           ~default:(Some "https://api.example.com") op)
    in
    let r =
      Openapi_runner.to_http ~base_url ~auth:(Openapi_runner.Headers []) op
    in
    let headers = List.filter (fun (k, _) -> k <> "User-Agent") r.headers in
    last_idempotent := op.Openapi_runtime.idempotent;
    incr sent;
    if op.Openapi_runtime.secret then incr secret;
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
  let protect f = f ()
end

module M = O.Make (Runner) (Lock)

(* A clock that only moves when told. *)
let clock = ref (Option.get (Ptime.of_float_s 1_800_000_000.))
let now () = !clock

let advance s =
  clock := Option.get (Ptime.add_span !clock (Ptime.Span.of_int_s s))

let time t = Openapi_runtime.date_time_to_string t
let opt f = function Some x -> f x | None -> "-"

let pp_token (t : O.token) =
  Printf.printf
    "  token %s (%s), expires %s, refresh %s (expires %s), scope %s, id_token %s\n"
    t.access_token t.token_type (opt time t.expires_at)
    (opt Fun.id t.refresh_token)
    (opt time t.refresh_token_expires_at)
    (opt (Printf.sprintf "%S") t.scope)
    (opt Fun.id t.id_token)

let pp_result pp = function
  | Ok x -> pp x
  | Error e -> Format.printf "  error: %a@." O.pp_error e

let section s = Printf.printf "\n%s\n" s

(* GitHub's endpoints, with the test's clock, or the system's. *)
let github_with ?now () =
  O.client ~client_secret:"SECRET"
    ~authorization_endpoint:"https://github.com/login/oauth/authorize"
    ~device_authorization_endpoint:"https://github.com/login/device/code" ?now
    ~token_endpoint:"https://github.com/login/oauth/access_token" "Iv1.CLIENT"

let github = github_with ~now ()

let device_answer =
  {|{"device_code":"DEVICE","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}|}

let token_answer =
  {|{"access_token":"ghu_ACCESS","expires_in":28800,"refresh_token":"ghr_REFRESH","refresh_token_expires_in":15897600,"scope":"","token_type":"bearer"}|}

let sleeps = ref []
let sleep d = sleeps := d :: !sleeps

let device () =
  match M.device () github with
  | Ok d -> d
  | Error e -> Format.kasprintf failwith "%a" O.pp_error e

let () =
  section "Clients:";
  List.iter
    (fun url ->
      match O.client ~token_endpoint:url "id" with
      | _ -> Printf.printf "  %s: ok\n" url
      | exception Invalid_argument m -> Printf.printf "  %s: %s\n" url m)
    [
      "https://example.com/token";
      "https://example.com";
      "ftp://example.com/token";
      "https://example.com/t?x=1";
      "http://example.com/token";
      "http://127.0.0.1:8080/token";
      "http://localhost/token";
      "http://[::1]:8080/token";
      "http://127.0.0.1.example.com/token";
      "http://127.0.0.1:80@example.com/token";
    ];

  section "Device flow: the code, with the client secret:";
  script := [ (200, device_answer) ];
  let d = device () in
  Printf.printf "  user code %s at %s, expires %s\n" (O.user_code d)
    (O.verification_uri d)
    (time (O.device_expires_at d));

  section
    "Device flow: pending, slow_down, pending, then the token (GitHub's 200s):";
  script :=
    [
      ( 200,
        {|{"error":"authorization_pending","error_description":"The authorization request is still pending."}|}
      );
      ( 200,
        {|{"error":"slow_down","error_description":"Too many requests have been made in the same timeframe.","interval":10}|}
      );
      (200, {|{"error":"authorization_pending"}|});
      (200, token_answer);
    ];
  sleeps := [];
  pp_result pp_token (M.poll ~sleep () github d);
  Printf.printf "  slept %s\n"
    (String.concat ", " (List.rev_map (Printf.sprintf "%gs") !sleeps));

  section
    "Device flow: a null description, a 502 and a network-less 503, then the \
     token, at half the pace:";
  script :=
    [
      (200, {|{"error":"authorization_pending","error_description":null}|});
      (502, "Bad Gateway");
      (503, "");
      (200, token_answer);
    ];
  sleeps := [];
  verbose := false;
  pp_result pp_token (M.poll ~sleep () github d);
  verbose := true;
  Printf.printf "  slept %s\n"
    (String.concat ", " (List.rev_map (Printf.sprintf "%gs") !sleeps));

  section
    "Device flow: an interval that is no number of seconds, the default 5 s:";
  script :=
    [
      ( 200,
        {|{"device_code":"DEVICE","user_code":"WDJB-MJHT","verification_uri":"https://github.com/login/device","expires_in":900,"interval":"nan"}|}
      );
      (200, token_answer);
    ];
  verbose := false;
  let d' = device () in
  sleeps := [];
  ignore (M.poll ~sleep () github d');
  verbose := true;
  Printf.printf "  slept %s\n"
    (String.concat ", " (List.rev_map (Printf.sprintf "%gs") !sleeps));

  section "Device flow: the user said no (a 200):";
  script :=
    [
      ( 200,
        {|{"error":"access_denied","error_description":"The authorization request was denied."}|}
      );
    ];
  pp_result pp_token (M.poll ~sleep () github d);

  section "Device flow: an RFC server's 400:";
  script := [ (400, {|{"error":"expired_token"}|}) ];
  pp_result pp_token (M.poll ~sleep () github d);

  section "Device flow: an error that is not OAuth's, nor transient:";
  script := [ (403, {|{"message":"Forbidden"}|}) ];
  pp_result pp_token (M.poll ~sleep () github d);

  section "Device flow: a redirect is an answer, not followed:";
  script := [ (302, "") ];
  pp_result pp_token (M.poll ~sleep () github d);
  script := [ (302, "") ];
  next_headers := [ ("Location", "https://example.com/login") ];
  pp_result pp_token (M.poll ~sleep () github d);

  section "Device flow: the codes expire while the user waits:";
  script := [ (200, device_answer) ];
  let d = device () in
  script :=
    List.init 200 (fun _ -> (200, {|{"error":"authorization_pending"}|}));
  verbose := false;
  let n = ref 0 in
  let sleep s =
    incr n;
    advance (int_of_float s)
  in
  pp_result pp_token (M.poll ~sleep () github d);
  Printf.printf "  after %d requests\n" !n;
  verbose := true;
  script := [];

  section "Web flow: the authorization URL:";
  let counter = ref 0 in
  let random n =
    incr counter;
    String.make n (Char.chr (64 + !counter))
  in
  let s =
    O.start ~random ~redirect_uri:"http://127.0.0.1:4321/callback"
      ~params:[ ("login", "octocat") ]
      github
  in
  Printf.printf "  %s\n" (O.url s);
  (match
     O.start ~random ~redirect_uri:"x" ~params:[ ("state", "x") ] github
   with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  (match
     O.start ~random ~redirect_uri:"x"
       ~params:[ ("login", "a"); ("login", "b") ]
       github
   with
  | _ -> print_endline "  a parameter twice: accepted"
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  List.iter
    (fun scope ->
      match O.start ~random ~redirect_uri:"x" ~scope github with
      | _ ->
          Printf.printf "  scope [%s]: accepted\n"
            (String.concat "; " (List.map (Printf.sprintf "%S") scope))
      | exception Invalid_argument m -> Printf.printf "  %s\n" m)
    [ []; [ "repo"; "user" ]; [ "" ]; [ "repo user" ] ];
  Printf.printf "  client_id %s, client_secret %s, authorization_endpoint %s\n"
    (O.client_id github)
    (opt Fun.id (O.client_secret github))
    (opt Fun.id (O.authorization_endpoint github));
  (match
     O.start ~random:(fun n -> String.make n 'x') ~redirect_uri:"x" github
   with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  %s\n" m);
  Printf.printf
    "  challenge of RFC 7636 appendix B \
     (E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM): %s\n"
    (O.Pkce.challenge "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
  (* The challenge's SHA-256, written in OCaml, against digestif's, on
     messages of every length around the 64-byte blocks, with every byte. *)
  let base64url s =
    String.concat ""
      (List.filter_map
         (function
           | '+' -> Some "-"
           | '/' -> Some "_"
           | '=' -> None
           | c -> Some (String.make 1 c))
         (List.of_seq (String.to_seq (Openapi_runtime.base64_encode s))))
  in
  let agree = ref 0 in
  for n = 0 to 300 do
    let v = String.init n (fun i -> Char.chr (((i * 7) + n) land 255)) in
    if
      O.Pkce.challenge v
      = base64url Digestif.SHA256.(to_raw_string (digest_string v))
    then incr agree
  done;
  Printf.printf
    "  SHA-256 agrees with digestif on messages of 0 to 300 bytes: %d of 301\n"
    !agree;
  Printf.printf
    "  SHA-256 of a million a's (zcduXJkU-5KBocfihNc-Z_GAmkiklyAOBG05zMcRLNA): \
     %s\n"
    (O.Pkce.challenge (String.make 1_000_000 'a'));

  section "Web flow: redirects:";
  let state =
    (* The session's state, from its URL. *)
    let q = List.nth (String.split_on_char '?' (O.url s)) 1 in
    List.find_map
      (fun kv ->
        match String.split_on_char '=' kv with
        | [ "state"; v ] -> Some v
        | _ -> None)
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
      "error=access_denied&error_description=The+user+has+denied+your+application+access.&state="
      ^ state;
    ];

  section "Web flow: the exchange, with the verifier and the secret:";
  let code =
    match O.redirect s ("code=CODE&state=" ^ state) with
    | Some (Ok c) -> c
    | _ -> assert false
  in
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_ACCESS","expires_in":"28800","token_type":"Bearer","id_token":"ID"}|}
      );
    ];
  pp_result pp_token (M.exchange () s code);
  script :=
    [
      ( 200,
        {|{"error":"bad_verification_code","error_description":"The code passed is incorrect or expired."}|}
      );
    ];
  pp_result pp_token (M.exchange () s code);
  script := [ (200, {|{"access_token":"x","token_type":"mac"}|}) ];
  pp_result pp_token (M.exchange () s code);
  script := [ (200, {|{"token_type":"bearer"}|}) ];
  pp_result pp_token (M.exchange () s code);
  script := [ (200, "access_token=x&token_type=bearer") ];
  pp_result pp_token (M.exchange () s code);
  (* A token whose expires_in does not decode: the error must not hold it. *)
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_LEAKED","expires_in":"soon","token_type":"bearer"}|}
      );
    ];
  (match M.exchange () s code with
  | Ok _ -> print_endline "  a token"
  | Error e ->
      let body = function
        | O.Failed { error = Openapi_runner.Unexpected { body; _ }; _ } -> body
        | O.Failed _ | O.Refused _ | O.Invalid _ | O.Stopped _ -> ""
      in
      let contains s sub =
        let n = String.length sub in
        let rec go i =
          i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
        in
        go 0
      in
      Format.printf "  error: %a@.  the token in the error's body or text: %b@."
        O.pp_error e
        (contains (body e) "ghu_LEAKED"
        || contains (Format.asprintf "%a" O.pp_error e) "ghu_LEAKED"));

  section "The system's clock, the client's by default, in each mode:";
  script := [ (200, token_answer) ];
  verbose := false;
  let s_system =
    O.start ~random ~redirect_uri:"http://127.0.0.1:4321/callback"
      (github_with ())
  in
  (match M.exchange () s_system code with
  | Ok { expires_at = Some e; _ } ->
      Printf.printf "  expires after 2026: %b\n"
        (Ptime.is_later e ~than:(Option.get (Ptime.of_date (2026, 1, 1))))
  | _ -> print_endline "  no expiry");
  verbose := true;

  section "Refresh: a new refresh token, or the old one kept:";
  let t =
    match
      Openapi_runtime.decode_json O.token_jsont
        {|{"access_token":"ghu_OLD","token_type":"bearer","refresh_token":"ghr_OLD","expires_at":"2027-01-15T08:00:00Z"}|}
    with
    | Ok t -> t
    | Error e -> failwith e
  in
  script := [ (200, token_answer) ];
  pp_result pp_token (M.refresh () github t);
  script :=
    [
      ( 200,
        {|{"access_token":"ya29.NEW","expires_in":3599,"token_type":"Bearer"}|}
      );
    ];
  pp_result pp_token (M.refresh () github t);
  script :=
    [
      ( 200,
        {|{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}|}
      );
    ];
  pp_result pp_token (M.refresh () github t);
  pp_result pp_token (M.refresh () github { t with refresh_token = None });

  section
    "Refresh: null members, scopes as an array, durations that make no sense:";
  verbose := false;
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_NEW","token_type":"bearer","refresh_token":"ghr_NEW","scope":null,"id_token":null,"expires_in":null}|}
      );
    ];
  pp_result pp_token (M.refresh () github t);
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_NEW","token_type":"bearer","scope":["repo","user"]}|}
      );
    ];
  pp_result pp_token (M.refresh () github t);
  List.iter
    (fun e ->
      script :=
        [
          ( 200,
            Printf.sprintf
              {|{"access_token":"ghu_NEW","token_type":"bearer","expires_in":%s}|}
              e );
        ];
      Printf.printf "  expires_in %s:" e;
      pp_result pp_token (M.refresh () github t))
    [ {|"nan"|}; {|"inf"|}; "-60"; "1e300" ];

  section "Refresh: the scopes kept when the answer has none:";
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_NEW","expires_in":28800,"token_type":"bearer"}|}
      );
    ];
  pp_result pp_token (M.refresh () github { t with scope = Some "repo" });
  verbose := true;

  section "The JWT-bearer grant: no client_id nor secret, retried by default:";
  let token_endpoint = "https://oauth2.googleapis.com/token" in
  script :=
    [
      ( 200,
        {|{"access_token":"ya29.SA","expires_in":3599,"token_type":"Bearer"}|}
      );
    ];
  pp_result pp_token
    (M.jwt_bearer
       ~scope:[ "https://www.googleapis.com/auth/cloud-platform" ]
       ~now () ~token_endpoint ~assertion:"h.c.s");
  Printf.printf "  may be sent again: %s\n"
    (match !last_idempotent with Some b -> string_of_bool b | None -> "-");
  script :=
    [
      ( 200,
        {|{"access_token":"ya29.SA","expires_in":3599,"token_type":"Bearer"}|}
      );
    ];
  ignore (M.jwt_bearer ~retry:false ~now () ~token_endpoint ~assertion:"h.c.s");
  Printf.printf "  with ~retry:false: %s\n"
    (match !last_idempotent with Some b -> string_of_bool b | None -> "-");
  script :=
    [
      ( 400,
        {|{"error":"invalid_grant","error_description":"Invalid JWT Signature."}|}
      );
    ];
  pp_result pp_token (M.jwt_bearer ~now () ~token_endpoint ~assertion:"h.c.s");

  section "Tokens saved and read back:";
  (script := [ (200, token_answer) ];
   match M.refresh () github t with
   | Ok t -> (
       let json =
         match Jsont_bytesrw.encode_string O.token_jsont t with
         | Ok s -> s
         | Error e -> e
       in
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
  let creds = M.credentials ~on_refresh () github t0 in
  let show what h =
    Printf.printf "  %s: %s\n" what
      (String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ v) h))
  in
  show "fresh" (creds ());
  advance 3400;
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_TWO","expires_in":28800,"refresh_token":"ghr_TWO","token_type":"bearer"}|}
      );
    ];
  show "five minutes before it expires" (creds ());
  show "again" (creds ());
  show "an old token rejected"
    (creds ~rejected:[ ("Authorization", "Bearer ghu_ONE") ] ());
  script :=
    [
      ( 200,
        {|{"access_token":"ghu_THREE","expires_in":28800,"refresh_token":"ghr_THREE","token_type":"bearer"}|}
      );
    ];
  show "the current token rejected"
    (creds ~rejected:[ ("Authorization", "Bearer ghu_TWO") ] ());
  Printf.printf "  saved: %s\n" (String.concat ", " (List.rev !saved));
  script :=
    [
      ( 200,
        {|{"error":"bad_refresh_token","error_description":"The refresh token passed is incorrect or expired."}|}
      );
    ];
  (match creds ~rejected:[ ("Authorization", "Bearer ghu_THREE") ] () with
  | h -> show "refused" h
  | exception Openapi_runner.Error e ->
      Format.printf "  refused: %a@." Openapi_runner.pp_error e);
  let fixed =
    M.credentials () github { t0 with refresh_token = None; expires_at = None }
  in
  show "no refresh token, rejected"
    (fixed ~rejected:[ ("Authorization", "Bearer ghu_ONE") ] ());

  section "The JWT-bearer credentials provider: a new JWT for each new token:";
  verbose := false;
  let signed = ref 0 and signing = ref (Ok ()) in
  let assertion now =
    match !signing with
    | Error m -> Error m
    | Ok () ->
        incr signed;
        Printf.printf "    JWT %d signed, iat %s\n" !signed (time now);
        O.Jwt.encode
          (fun _ -> Ok "sig")
          (Jsont.Json.object'
             [
               Jsont.Json.mem (Jsont.Json.name "iat")
                 (Jsont.Json.number (Ptime.to_float_s now));
             ])
  in
  let token_endpoint = "https://oauth2.googleapis.com/token" in
  let creds = M.jwt_credentials ~now () ~token_endpoint ~assertion in
  let answer tok =
    script :=
      [
        ( 200,
          Printf.sprintf
            {|{"access_token":%S,"expires_in":3599,"token_type":"Bearer"}|} tok
        );
      ]
  in
  let try_ what f =
    let before = List.length !script in
    (match f () with
    | h -> show what h
    | exception Openapi_runner.Error e ->
        Format.printf "  %s: %a@." what Openapi_runner.pp_error e);
    Printf.printf "    requests: %d\n" (before - List.length !script);
    script := []
  in
  answer "ya29.ONE";
  try_ "first use" (fun () -> creds ());
  try_ "again" (fun () -> creds ());
  advance 3300;
  answer "ya29.TWO";
  try_ "five minutes before it expires" (fun () -> creds ());
  try_ "an old token rejected" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.ONE") ] ());
  answer "ya29.THREE";
  try_ "the current token rejected" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.TWO") ] ());
  signing := Error "the key service is down";
  answer "ya29.UNUSED";
  try_ "the signing fails" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.THREE") ] ());
  signing := Ok ();
  script :=
    [
      ( 400,
        {|{"error":"invalid_grant","error_description":"Invalid JWT Signature."}|}
      );
    ];
  try_ "the grant is refused" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.THREE") ] ());
  answer "ya29.FOUR";
  try_ "the next request tries again" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.THREE") ] ());
  let first = M.jwt_credentials ~now () ~token_endpoint ~assertion in
  answer "ya29.FIVE";
  try_ "no token yet, a token rejected" (fun () ->
      first ~rejected:[ ("Authorization", "Bearer ya29.FOUR") ] ());
  verbose := true;

  (* Shopify's answer, as its documentation shows it: no token_type, a
     day's expires_in, no refresh token. Its refusal's code is
     documented, the description is made up. *)
  section
    "The client credentials grant, and its provider with Shopify's header:";
  let shopify =
    O.client ~client_secret:"SHOPSECRET" ~now
      ~token_endpoint:"https://my-store.myshopify.com/admin/oauth/access_token"
      "shop-client-id"
  in
  let answer tok =
    script :=
      [
        ( 200,
          Printf.sprintf
            {|{"access_token":%S,"scope":"read_products","expires_in":86399}|}
            tok );
      ]
  in
  answer "TOKEN1";
  (match M.client_credentials () shopify with
  | Ok t ->
      Printf.printf
        "  token %s, type %s, expires %s, refresh token %s, scope %s\n"
        t.access_token t.token_type (opt time t.expires_at)
        (opt Fun.id t.refresh_token)
        (opt Fun.id t.scope)
  | Error e -> Format.printf "  %a@." O.pp_error e);
  Printf.printf "  may be sent again: %s\n"
    (opt string_of_bool !last_idempotent);
  verbose := false;
  let creds =
    M.grant_credentials
      ~headers:(fun t -> [ ("X-Shopify-Access-Token", t.access_token) ])
      shopify
      (fun () -> M.client_credentials () shopify)
  in
  answer "TOKEN2";
  try_ "first use" (fun () -> creds ());
  try_ "again" (fun () -> creds ());
  answer "TOKEN3";
  try_ "the current token rejected" (fun () ->
      creds ~rejected:[ ("X-Shopify-Access-Token", "TOKEN2") ] ());
  try_ "an old token rejected" (fun () ->
      creds ~rejected:[ ("x-shopify-access-token", "TOKEN2") ] ());
  advance 86100;
  answer "TOKEN4";
  try_ "five minutes before it expires" (fun () -> creds ());
  script :=
    [
      ( 400,
        {|{"error":"shop_not_permitted","error_description":"The app is not in the shop's organization."}|}
      );
    ];
  try_ "the grant is refused" (fun () ->
      creds ~rejected:[ ("X-Shopify-Access-Token", "TOKEN4") ] ());
  answer "TOKEN5";
  try_ "the next request tries again" (fun () ->
      creds ~rejected:[ ("X-Shopify-Access-Token", "TOKEN4") ] ());
  verbose := true;

  (* The token endpoint's, as gcloud recorded them, and the error object
     of Google's other credential endpoints (iamcredentials, sts). *)
  section "Google's errors: the RFC's with a 401, and its APIs' error object:";
  let google =
    O.client ~client_secret:"GSECRET"
      ~authorization_endpoint:"https://accounts.google.com/o/oauth2/v2/auth"
      ~now ~token_endpoint:"https://oauth2.googleapis.com/token"
      "1234.apps.googleusercontent.com"
  in
  verbose := false;
  let refused body status =
    script := [ (status, body) ];
    match M.refresh () google t with
    | Ok _ -> print_endline "  a token"
    | Error (O.Refused { error; status; endpoint; _ } as e) ->
        Format.printf "  %a@.    error %s, status %s, endpoint %s@." O.pp_error
          e error (opt string_of_int status) (opt Fun.id endpoint);
        Format.printf "    as a runner's error: %a@." Openapi_runner.pp_error
          (O.runner_error e)
    | Error e -> Format.printf "  %a@." O.pp_error e
  in
  refused
    {|{"error":"invalid_client","error_description":"The OAuth client was not found."}|}
    401;
  refused
    {|{"error":"invalid_grant","error_description":"Invalid grant: account not found"}|}
    400;
  refused
    {|{"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}}|}
    401;
  refused {|{"error":{"code":503,"message":"The service is unavailable."}}|} 503;
  refused {|{"error":{"message":"Nothing else."}}|} 400;
  verbose := true;

  section "Web flow: a redirect's text, printable and cut:";
  List.iter
    (fun q ->
      match O.redirect s (q ^ "&state=" ^ state) with
      | Some (Error (O.Refused { error; description; uri; _ } as e)) ->
          Format.printf
            "  %a@.    error %d characters, description %s, uri %s@." O.pp_error
            e (String.length error)
            (opt
               (fun d -> string_of_int (String.length d) ^ " characters")
               description)
            (opt Fun.id uri)
      | _ -> print_endline "  not an error")
    [
      "error=access%1B%5B31mdenied&error_description=Line%0AFeed&error_uri=https%3A%2F%2Fexample.com%2F%07";
      "error=" ^ String.make 100 'e' ^ "&error_description="
      ^ String.make 300 'd';
    ];

  section "Web flow: the scopes that the redirect grants:";
  verbose := false;
  let granted = "openid https://www.googleapis.com/auth/cloud-platform" in
  let code =
    match
      O.redirect s
        ("code=CODE&scope=openid+https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcloud-platform&state="
       ^ state)
    with
    | Some (Ok c) -> c
    | _ -> assert false
  in
  Printf.printf "  code_scope: %s\n" (opt Fun.id (O.code_scope code));
  script :=
    [
      ( 200,
        {|{"access_token":"ya29.A","expires_in":3599,"token_type":"Bearer"}|} );
    ];
  (match M.exchange () s code with
  | Ok tk ->
      Printf.printf "  a token without scope gets the redirect's: %b\n"
        (tk.scope = Some granted)
  | Error e -> Format.printf "  %a@." O.pp_error e);
  script :=
    [
      ( 200,
        {|{"access_token":"ya29.A","expires_in":3599,"token_type":"Bearer","scope":"openid"}|}
      );
    ];
  (match M.exchange () s code with
  | Ok tk ->
      Printf.printf "  a token with a scope keeps it: %s\n"
        (opt Fun.id tk.scope)
  | Error e -> Format.printf "  %a@." O.pp_error e);

  section "Refresh: retried only when asked:";
  let idem () =
    match !last_idempotent with Some b -> string_of_bool b | None -> "default"
  in
  script := [ (200, token_answer) ];
  ignore (M.refresh () github t);
  Printf.printf "  by default, may be sent again: %s\n" (idem ());
  script := [ (200, token_answer) ];
  ignore (M.refresh ~retry:true () google t);
  Printf.printf "  with ~retry:true: %s\n" (idem ());
  script := [ (200, token_answer) ];
  ignore (M.exchange () s code);
  Printf.printf "  an exchange: %s\n" (idem ());
  script := [ (200, token_answer) ];
  let creds =
    M.credentials ~retry:true () google { t0 with expires_at = Some (now ()) }
  in
  ignore (creds ());
  Printf.printf "  the provider's, with ~retry:true: %s\n" (idem ());

  section "A token that arrives expired:";
  List.iter
    (fun e ->
      script :=
        [
          ( 200,
            Printf.sprintf
              {|{"access_token":"ya29.X","token_type":"Bearer","expires_in":%s}|}
              e );
        ];
      match M.refresh ~retry:true () google t with
      | Ok tk ->
          Printf.printf "  expires_in %s: a token, expires %s\n" e
            (opt time tk.expires_at)
      | Error err -> Format.printf "  expires_in %s: %a@." e O.pp_error err)
    [ "-5"; {|"-1"|}; {|"nan"|}; "0"; "3599" ];

  section "The provider when a refresh fails: a valid token kept a while:";
  let in_ s = Ptime.add_span (now ()) (Ptime.Span.of_int_s s) in
  let show what h =
    Printf.printf "  %s: %s\n" what
      (String.concat "; " (List.map (fun (k, v) -> k ^ ": " ^ v) h))
  in
  let try_ what f =
    let before = !sent in
    (match f () with
    | h -> show what h
    | exception Openapi_runner.Error e ->
        Format.printf "  %s: %a@." what Openapi_runner.pp_error e);
    Printf.printf "    requests: %d\n" (!sent - before);
    script := []
  in
  let down = (503, {|{"error":{"code":503,"message":"Unavailable."}}|}) in
  let fresh name =
    ( 200,
      Printf.sprintf
        {|{"access_token":"%s","expires_in":3599,"token_type":"Bearer"}|} name
    )
  in
  let creds =
    M.credentials () google
      { t0 with access_token = "ya29.OLD"; expires_at = in_ 200 }
  in
  script := [ down ];
  try_ "due, the refresh fails" (fun () -> creds ());
  try_ "again, within the cooldown" (fun () -> creds ());
  advance 31;
  script := [ fresh "ya29.NEW" ];
  try_ "after 30 seconds" (fun () -> creds ());
  let creds =
    M.credentials ~cooldown:60. () google
      { t0 with access_token = "ya29.OLD"; expires_at = in_ 100 }
  in
  script := [ down ];
  try_ "due, the refresh fails" (fun () -> creds ());
  script := [ down ];
  try_ "rejected" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.OLD") ] ());
  advance 120;
  script := [ down ];
  try_ "expired" (fun () -> creds ());
  script := [ fresh "ya29.NEW" ];
  try_ "the next request" (fun () -> creds ());
  let grant =
    M.grant_credentials google (fun () ->
        M.client_credentials ~retry:false () google)
  in
  script := [ down ];
  try_ "a grant, the first token" (fun () -> grant ());
  script := [ fresh "ya29.G" ];
  try_ "a grant, the next request" (fun () -> grant ());
  advance 3400;
  script := [ down ];
  try_ "a grant, due, fails" (fun () -> grant ());
  try_ "a grant, within the cooldown" (fun () -> grant ());

  let creds =
    M.credentials () google
      { t0 with access_token = "ya29.OLD"; expires_at = in_ 200 }
  in
  let short =
    ( 200,
      {|{"access_token":"ya29.SHORT","expires_in":250,"token_type":"Bearer"}|}
    )
  in
  script := [ short ];
  try_ "a new token that is already due" (fun () -> creds ());
  try_ "again, within the cooldown" (fun () -> creds ());
  advance 31;
  script := [ short ];
  try_ "after 30 seconds" (fun () -> creds ());

  section "A grant that gives an expired token, or raises:";
  let next : (unit -> O.token) ref = ref (fun () -> assert false) in
  let grants = ref 0 in
  let tok name at : O.token =
    {
      access_token = name;
      token_type = "bearer";
      expires_at = at;
      refresh_token = None;
      refresh_token_expires_at = None;
      scope = None;
      id_token = None;
    }
  in
  let grant =
    M.grant_credentials google (fun () ->
        incr grants;
        Ok (!next ()))
  in
  let try_grant what =
    let before = !grants in
    (match grant () with
    | h -> show what h
    | exception Openapi_runner.Error e ->
        Format.printf "  %s: %a@." what Openapi_runner.pp_error e
    | exception Failure m -> Printf.printf "  %s: exception %s\n" what m);
    Printf.printf "    grants: %d\n" (!grants - before)
  in
  (next := fun () -> tok "ya29.ONE" (in_ 3600));
  try_grant "the first token";
  advance 3400;
  (next := fun () -> tok "ya29.PAST" (in_ (-10)));
  try_grant "due, the new one has expired";
  try_grant "again, within the cooldown";
  advance 31;
  (next := fun () -> failwith "the grant raised");
  try_grant "after 30 seconds, the grant raises";
  advance 200;
  try_grant "expired, the grant raises";
  (next := fun () -> tok "ya29.PAST" (in_ (-10)));
  try_grant "expired, the new one has expired too";
  (next := fun () -> tok "ya29.TWO" (in_ 3600));
  try_grant "the next request";

  section "A cache with the program's own errors and clock:";
  let renewals = ref 0 and outcome = ref (fun _ -> assert false) in
  let cache =
    M.Cache.make ~now ~expired:"already expired" (fun current ->
        incr renewals;
        !outcome current)
  in
  let show_token what r =
    (match r with
    | Ok (t : O.token) -> Printf.printf "  %s: %s" what t.access_token
    | Error e -> Printf.printf "  %s: error %s" what e);
    Printf.printf ", renewals: %d\n" !renewals
  in
  (outcome := fun _ -> Ok (tok "ya29.A" (in_ 3600)));
  show_token "the first token" (M.Cache.token cache);
  show_token "again" (M.Cache.token cache);
  M.Cache.invalidate cache (tok "ya29.OLDER" None);
  show_token "an older token invalidated" (M.Cache.token cache);
  (outcome :=
     fun current ->
       Ok
         (tok ("ya29.B, after " ^ (Option.get current).access_token) (in_ 3600)));
  M.Cache.invalidate cache (tok "ya29.A" None);
  show_token "the current token invalidated" (M.Cache.token cache);
  let creds =
    M.Cache.credentials ~error:(fun e -> Failure ("mine: " ^ e)) cache
  in
  let try_creds what f =
    match f () with
    | h -> show what h
    | exception Failure m -> Printf.printf "  %s: %s\n" what m
  in
  (outcome := fun _ -> Ok (tok "ya29.C" (in_ 3600)));
  try_creds "refused with other headers too" (fun () ->
      creds
        ~rejected:
          [
            ("authorization", "Bearer ya29.B, after ya29.A");
            ("x-goog-user-project", "p");
          ]
        ());
  try_creds "refused with an older token" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.A") ] ());
  (outcome := fun _ -> Error "down");
  try_creds "refused, and the renewal fails" (fun () ->
      creds ~rejected:[ ("Authorization", "Bearer ya29.C") ] ());
  Printf.printf "  current: %s\n"
    (opt (fun (t : O.token) -> t.access_token) (M.Cache.current cache));
  let static = M.Cache.static (tok "ya29.FIXED" None) in
  let fixed = M.Cache.credentials ~error:(fun e -> Failure e) static in
  try_creds "a static token" (fun () -> fixed ());
  try_creds "a static token, refused" (fun () ->
      fixed ~rejected:[ ("Authorization", "Bearer ya29.FIXED") ] ());
  script :=
    [
      ( 400,
        {|{"error":"invalid_grant","error_description":"Token has been expired or revoked."}|}
      );
    ];
  let own =
    M.credentials
      ~error:(fun e -> Failure (Format.asprintf "mine: %a" O.pp_error e))
      () google t0
  in
  try_creds "a provider's ?error" (fun () ->
      own ~rejected:[ ("Authorization", "Bearer ghu_ONE") ] ());

  section "The cache alone, without a runner, with a clock in seconds:";
  let module C = O.Cache (Io) (Lock) in
  let seconds = ref 1_800_000_000. and renewals = ref 0 in
  let alone =
    C.make
      ~now:(fun () -> O.time_of_seconds !seconds)
      ~expired:"already expired"
      (fun _ ->
        incr renewals;
        Ok
          (tok
             (Printf.sprintf "ya29.S%d" !renewals)
             (Some (O.time_of_seconds (!seconds +. 3600.)))))
  in
  let show_alone what =
    match C.token alone with
    | Ok (t : O.token) ->
        Printf.printf "  %s: %s, renewals: %d\n" what t.access_token !renewals
    | Error e -> Printf.printf "  %s: error %s\n" what e
  in
  show_alone "the first token";
  seconds := !seconds +. 3000.;
  show_alone "50 minutes later";
  seconds := !seconds +. 400.;
  show_alone "within the margin";
  List.iter
    (fun (what, s) ->
      let t = O.time_of_seconds s in
      Printf.printf "  time_of_seconds %s: %s\n" what
        (if Ptime.equal t Ptime.min then "the earliest"
         else if Ptime.equal t Ptime.max then "the latest"
         else Printf.sprintf "%.3f" (Ptime.to_float_s t)))
    [
      ("1.8e9", 1.8e9);
      ("0.25", 0.25);
      ("-1", -1.);
      ("1e12", 1e12);
      ("-1e12", -1e12);
      ("infinity", infinity);
      ("neg_infinity", neg_infinity);
      ("nan", nan);
    ];

  section "Revocation (RFC 7009):";
  let google_r =
    O.client ~client_secret:"GSECRET"
      ~revocation_endpoint:"https://oauth2.googleapis.com/revoke" ~now
      ~token_endpoint:"https://oauth2.googleapis.com/token"
      "1234.apps.googleusercontent.com"
  in
  let revoke what c tk answer =
    script := [ answer ];
    match M.revoke () c tk with
    | Ok () -> Printf.printf "  %s: revoked\n" what
    | Error e -> Format.printf "  %s: %a@." what O.pp_error e
  in
  verbose := true;
  revoke "a token with a refresh token" google_r t (200, "");
  verbose := false;
  Printf.printf "  may be sent again: %s\n" (idem ());
  revoke "an access token" google_r { t with refresh_token = None } (200, "{}");
  revoke "already revoked" google_r t
    ( 400,
      {|{"error":"invalid_token","error_description":"Token expired or revoked"}|}
    );
  revoke "an error with a 200" google_r t
    (200, {|{"error":"unsupported_token_type"}|});
  revoke "the server is down" google_r t (503, "Unavailable");
  revoke "no revocation endpoint" google t (200, "");
  script := [];
  verbose := true

(* ID tokens: their claims, read without the signature, and what check
   checks. *)
let () =
  print_endline "ID tokens:";
  let b64url s =
    String.concat ""
      (List.map
         (function '+' -> "-" | '/' -> "_" | '=' -> "" | c -> String.make 1 c)
         (List.of_seq (String.to_seq (Openapi_runtime.base64_encode s))))
  in
  let jwt payload =
    b64url {|{"alg":"RS256"}|} ^ "." ^ b64url payload ^ ".c2lnbmF0dXJl"
  in
  let now = Option.get (Ptime.of_float_s 1_700_000_000.) in
  let google = "https://accounts.google.com" and client_id = "client-1" in
  let token ?(iss = google) ?(aud = {|"client-1"|}) ?(exp = 1_700_003_600)
      ?(extra = "") () =
    jwt
      (Printf.sprintf
         {|{"iss":%S,"aud":%s,"sub":"1234","exp":%d,"iat":1699996400,"email":"a@example.com","email_verified":"true","hd":"example.com"%s}|}
         iss aud exp extra)
  in
  let show ?nonce name t =
    Printf.printf "  %s: %s\n" name
      (match O.Id_token.claims t with
      | Error m -> m
      | Ok c -> (
          match
            O.Id_token.check ?nonce
              ~issuers:[ google; "accounts.google.com" ]
              ~client_id ~now c
          with
          | Error m -> m
          | Ok () ->
              let hd =
                match c.json with
                | Jsont.Object (m, _) -> Jsont.Json.find_mem "hd" m
                | _ -> None
              in
              Printf.sprintf "ok, %s, %s, verified %s, hd %s" c.sub
                (Option.value c.email ~default:"-")
                (match c.email_verified with
                | Some b -> string_of_bool b
                | None -> "-")
                (match hd with Some (_, Jsont.String (s, _)) -> s | _ -> "-")))
  in
  show "Google's" (token ());
  show "several audiences, given to this client"
    (token ~aud:{|["client-1","client-2"]|} ~extra:{|,"azp":"client-1"|} ());
  show "several audiences, no azp" (token ~aud:{|["client-1","client-2"]|} ());
  show "one audience, given to another client"
    (token ~extra:{|,"azp":"client-2"|} ());
  show "an issuer with control characters"
    (jwt
       {|{"iss":"https://evil.example/\u001b[31m\nok","aud":"client-1","sub":"1234","exp":1700003600}|});
  show "another client's" (token ~aud:{|"client-2"|} ());
  show "another issuer's" (token ~iss:"https://evil.example" ());
  show "Google's other way of writing it" (token ~iss:"accounts.google.com" ());
  show "expired" (token ~exp:1_700_000_000 ());
  show ~nonce:"n-1" "the nonce of the request"
    (token ~extra:{|,"nonce":"n-1"|} ());
  show ~nonce:"n-1" "another nonce" (token ~extra:{|,"nonce":"n-2"|} ());
  show "no subject"
    (jwt
       {|{"iss":"https://accounts.google.com","aud":"client-1","exp":1700003600}|});
  show "not a JWT" "abc";
  show "claims not in base64url" "a.b*c.d";
  show "claims not an object" (jwt "[1]")

(* Every request of the flows above, and its response, holds secrets. *)
let () =
  Printf.printf "Requests whose bodies stay out of the logs: %d of %d\n" !secret
    !sent
