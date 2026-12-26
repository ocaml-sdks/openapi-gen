(* Clients *)

type endpoint = { base : string; path : string }

type client = {
  client_id : string;
  client_secret : string option;
  authorization_endpoint : string option;
  device_authorization_endpoint : string option;
  token_endpoint : endpoint;
  revocation_endpoint : endpoint option;
  now : unit -> Ptime.t;  (** The clock of the flows of this client. *)
}

(* An endpoint's origin and path: an operation's base URL and path. *)
let endpoint what url =
  let fail m =
    invalid_arg (Printf.sprintf "Openapi_oauth2.client: %s: %s" what m)
  in
  let rest =
    if String.starts_with ~prefix:"https://" url then 8
    else if String.starts_with ~prefix:"http://" url then 7
    else fail "not an https or http URL"
  in
  if String.contains url '?' || String.contains url '#' then
    fail "a URL with a query or a fragment";
  (* Plain HTTP would carry the client secret and the tokens in clear:
     only to this machine, as a test server is. *)
  (if rest = 7 then
     let authority =
       match String.index_from_opt url rest '/' with
       | Some i -> String.sub url rest (i - rest)
       | None -> String.sub url rest (String.length url - rest)
     in
     (* The host follows the user information, if any. *)
     let authority =
       match String.rindex_opt authority '@' with
       | Some i -> String.sub authority (i + 1) (String.length authority - i - 1)
       | None -> authority
     in
     let host =
       match String.index_opt authority ']' with
       | Some i when String.starts_with ~prefix:"[" authority ->
           String.sub authority 0 (i + 1)
       | _ -> (
           match String.index_opt authority ':' with
           | Some i -> String.sub authority 0 i
           | None -> authority)
     in
     if
       not
         (List.mem
            (String.lowercase_ascii host)
            [ "127.0.0.1"; "localhost"; "[::1]" ])
     then
       fail
         "an http URL to another host than this machine (127.0.0.1, localhost \
          or [::1]): https is needed");
  match String.index_from_opt url rest '/' with
  | None -> { base = url; path = "/" }
  | Some i ->
      {
        base = String.sub url 0 i;
        path = String.sub url i (String.length url - i);
      }

(* The system's time. Not ptime.clock, which has no implementation for
   wasm_of_ocaml: js_of_ocaml and wasm_of_ocaml both implement
   Unix.gettimeofday. *)
let time_of_seconds s =
  match Ptime.of_float_s s with
  | Some t -> t
  | None -> if s < 0. then Ptime.min else Ptime.max

let system_now () = time_of_seconds (Unix.gettimeofday ())

let client ?client_secret ?authorization_endpoint ?device_authorization_endpoint
    ?revocation_endpoint ?(now = system_now) ~token_endpoint client_id =
  let check what = Option.iter (fun u -> ignore (endpoint what u)) in
  check "authorization_endpoint" authorization_endpoint;
  check "device_authorization_endpoint" device_authorization_endpoint;
  {
    client_id;
    client_secret;
    authorization_endpoint;
    device_authorization_endpoint;
    token_endpoint = endpoint "token_endpoint" token_endpoint;
    revocation_endpoint =
      Option.map (endpoint "revocation_endpoint") revocation_endpoint;
    now;
  }

let client_id c = c.client_id
let now c = c.now ()
let client_secret c = c.client_secret
let authorization_endpoint c = c.authorization_endpoint

(* Tokens *)

type token = {
  access_token : string;
  token_type : string;
  expires_at : Ptime.t option;
  refresh_token : string option;
  refresh_token_expires_at : Ptime.t option;
  scope : string option;
  id_token : string option;
}

let headers t = [ ("Authorization", "Bearer " ^ t.access_token) ]

let token_jsont =
  let time = Openapi_runtime.date_time in
  Jsont.Object.map ~kind:"OAuth token"
    (fun
      access_token
      token_type
      expires_at
      refresh_token
      refresh_token_expires_at
      scope
      id_token
    ->
      {
        access_token;
        token_type;
        expires_at;
        refresh_token;
        refresh_token_expires_at;
        scope;
        id_token;
      })
  |> Jsont.Object.mem "access_token" Jsont.string ~enc:(fun t -> t.access_token)
  |> Jsont.Object.mem "token_type" Jsont.string ~enc:(fun t -> t.token_type)
  |> Jsont.Object.opt_mem "expires_at" time ~enc:(fun t -> t.expires_at)
  |> Jsont.Object.opt_mem "refresh_token" Jsont.string ~enc:(fun t ->
      t.refresh_token)
  |> Jsont.Object.opt_mem "refresh_token_expires_at" time ~enc:(fun t ->
      t.refresh_token_expires_at)
  |> Jsont.Object.opt_mem "scope" Jsont.string ~enc:(fun t -> t.scope)
  |> Jsont.Object.opt_mem "id_token" Jsont.string ~enc:(fun t -> t.id_token)
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

(* Errors *)

type error =
  | Refused of {
      error : string;
      description : string option;
      uri : string option;
      status : int option;
      endpoint : string option;
    }
  | Failed of { error : Openapi_runner.error; endpoint : string }
  | Invalid of string
  | Stopped of string

(* Printable ASCII. *)
let printable s =
  String.map (fun c -> if c >= ' ' && c <= '~' then c else '?') s

(* Text of the server's, or of a redirect's query: printable ASCII, cut. *)
let sanitize ?(max = 200) s =
  printable (if String.length s > max then String.sub s 0 max ^ "..." else s)

(* Every [Refused] of this library: its text sanitized. *)
let refused_error ?status ?endpoint ~description ~uri error =
  let opt = Option.map (fun s -> sanitize s) in
  Refused
    {
      error = sanitize ~max:64 error;
      description = opt description;
      uri = opt uri;
      status;
      endpoint;
    }

let pp_error ppf = function
  | Refused { error; description; status; endpoint; uri = _ } ->
      Format.fprintf ppf "OAuth error %s" (printable error);
      (match (status, endpoint) with
      | Some s, Some e ->
          Format.fprintf ppf " (HTTP %d from %s)" s (printable e)
      | Some s, None -> Format.fprintf ppf " (HTTP %d)" s
      | None, Some e -> Format.fprintf ppf " (from %s)" (printable e)
      | None, None -> ());
      Option.iter
        (fun d -> if d <> "" then Format.fprintf ppf ": %s" (printable d))
        description
  | Failed { error; endpoint } ->
      Format.fprintf ppf "%a (from %s)" Openapi_runner.pp_error error
        (printable endpoint)
  | Invalid m | Stopped m -> Format.fprintf ppf "OAuth: %s" m

let runner_error = function
  | Failed { error; _ } -> error
  | Refused { error; status; _ } as e ->
      Openapi_runner.Status
        {
          status = (match status with Some s when s >= 400 -> s | _ -> 400);
          kind = None;
          message = Format.asprintf "%a" pp_error e;
          code = Some error;
          param = None;
          details = [];
          body = "";
        }
  | Invalid m | Stopped m ->
      Openapi_runner.Status
        {
          status = 400;
          kind = None;
          message = "OAuth: " ^ m;
          code = None;
          param = None;
          details = [];
          body = "";
        }

(* Encodings *)

let base64url s =
  let e = Openapi_runtime.base64_encode s in
  let b = Buffer.create (String.length e) in
  String.iter
    (function
      | '+' -> Buffer.add_char b '-'
      | '/' -> Buffer.add_char b '_'
      | '=' -> ()
      | c -> Buffer.add_char b c)
    e;
  Buffer.contents b

let pct_encode s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | ('A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~') as c ->
          Buffer.add_char b c
      | c -> Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents b

let form_encode fields =
  String.concat "&"
    (List.map (fun (k, v) -> pct_encode k ^ "=" ^ pct_encode v) fields)

let constant_time_equal a b =
  String.length a = String.length b
  &&
  let d = ref 0 in
  String.iteri (fun i c -> d := !d lor (Char.code c lxor Char.code b.[i])) a;
  !d = 0

(* The web flow *)

let random_bytes ~random n =
  let s = random n in
  if String.length s <> n then
    invalid_arg
      (Printf.sprintf "Openapi_oauth2: ~random gave %d bytes, not %d"
         (String.length s) n);
  s

module Jwt = struct
  type signer = string -> (string, string) result

  let base64url s =
    let e = Openapi_runtime.base64_encode s in
    let b = Buffer.create (String.length e) in
    String.iter
      (function
        | '+' -> Buffer.add_char b '-'
        | '/' -> Buffer.add_char b '_'
        | '=' -> ()
        | c -> Buffer.add_char b c)
      e;
    Buffer.contents b

  let base64url_decode s =
    let s = String.map (function '-' -> '+' | '_' -> '/' | c -> c) s in
    let s = s ^ String.make ((4 - (String.length s mod 4)) mod 4) '=' in
    Result.map_error
      (fun _ -> "not base64url")
      (Jsont.Json.decode Openapi_runtime.base64 (Jsont.Json.string s))

  let json j =
    match Jsont_bytesrw.encode_string Jsont.json j with
    | Ok s -> s
    | Error e -> invalid_arg ("Openapi_oauth2.Jwt: " ^ e)

  let input ?(alg = "RS256") ?kid claims =
    match claims with
    | Jsont.Object _ ->
        let mem n v =
          Jsont.Json.mem (Jsont.Json.name n) (Jsont.Json.string v)
        in
        let header =
          Jsont.Json.object'
            ([ mem "alg" alg; mem "typ" "JWT" ]
            @ match kid with Some k -> [ mem "kid" k ] | None -> [])
        in
        Ok (base64url (json header) ^ "." ^ base64url (json claims))
    | _ -> Error "the claims are not a JSON object"

  let signed input ~signature = input ^ "." ^ base64url signature

  let encode ?alg ?kid signer claims =
    Result.bind (input ?alg ?kid claims) (fun input ->
        Result.map (fun signature -> signed input ~signature) (signer input))

  let claims jwt =
    match String.split_on_char '.' jwt with
    | [ _; payload; _ ] -> (
        match base64url_decode payload with
        | Error _ -> Error "its claims are not in base64url"
        | Ok bytes -> (
            match Openapi_runtime.decode_json Jsont.json bytes with
            | Error _ -> Error "its claims are not JSON"
            | Ok (Jsont.Object _ as json) -> Ok json
            | Ok _ -> Error "its claims are not a JSON object"))
    | _ -> Error "not a JWT (three parts separated by dots)"

  let expiry jwt =
    Result.bind (claims jwt) (function
      | Jsont.Object (mems, _) -> (
          match Jsont.Json.find_mem "exp" mems with
          | Some (_, Jsont.Number (f, _)) -> (
              match Ptime.of_float_s f with
              | Some t -> Ok t
              | None -> Error "its expiry (exp) is not a time")
          | _ -> Error "no expiry (exp)")
      | _ -> Error "its claims are not a JSON object")
end

module Id_token = struct
  type claims = {
    iss : string;
    sub : string;
    aud : string list;
    azp : string option;
    exp : Ptime.t;
    iat : Ptime.t option;
    nonce : string option;
    email : string option;
    email_verified : bool option;
    name : string option;
    json : Jsont.json;
  }

  let claims jwt =
    let fail m = Error ("ID token: " ^ m) in
    match Jwt.claims jwt with
    | Error m -> fail m
    | Ok json -> (
        match json with
        | Jsont.Object (mems, _) -> (
            let find n = Option.map snd (Jsont.Json.find_mem n mems) in
            let str n =
              match find n with
              | Some (Jsont.String (s, _)) -> Some s
              | _ -> None
            in
            let time n =
              match find n with
              | Some (Jsont.Number (f, _)) -> Ptime.of_float_s f
              | _ -> None
            in
            let aud =
              match find "aud" with
              | Some (Jsont.String (s, _)) -> [ s ]
              | Some (Jsont.Array (l, _)) ->
                  List.filter_map
                    (function Jsont.String (s, _) -> Some s | _ -> None)
                    l
              | _ -> []
            in
            let email_verified =
              (* A boolean, or with some providers the string "true". *)
              match find "email_verified" with
              | Some (Jsont.Bool (b, _)) -> Some b
              | Some (Jsont.String (s, _)) ->
                  Some (String.lowercase_ascii s = "true")
              | _ -> None
            in
            match (str "iss", str "sub", time "exp") with
            | None, _, _ -> fail "no issuer (iss)"
            | _, None, _ -> fail "no subject (sub)"
            | _, _, None -> fail "no expiry (exp)"
            | Some iss, Some sub, Some exp ->
                Ok
                  {
                    iss;
                    sub;
                    aud;
                    azp = str "azp";
                    exp;
                    iat = time "iat";
                    nonce = str "nonce";
                    email = str "email";
                    email_verified;
                    name = str "name";
                    json;
                  })
        | _ -> fail "its claims are not a JSON object")

  let check ?nonce ~issuers ~client_id ~now c =
    if not (List.mem c.iss issuers) then
      Error
        (Printf.sprintf "ID token: issued by %s, not %s" (sanitize c.iss)
           (String.concat " nor " issuers))
    else if not (List.mem client_id c.aud) then
      Error "ID token: not for this client (aud)"
    else if List.length c.aud > 1 && c.azp <> Some client_id then
      Error "ID token: several audiences, and azp is not this client"
    else if c.azp <> None && c.azp <> Some client_id then
      Error "ID token: given to another client (azp)"
    else if not (Ptime.is_later c.exp ~than:now) then
      Error "ID token: expired (exp)"
    else
      match nonce with
      | Some n when c.nonce <> Some n ->
          Error "ID token: not the nonce of this request"
      | _ -> Ok ()
end

module Pkce = struct
  let verifier ~random = base64url (random_bytes ~random 32)
  let challenge v = base64url (Openapi_runtime.Sha256.digest v)
end

type session = {
  client : client;
  redirect_uri : string;
  state : string;
  verifier : string;
  url : string;
}

let reserved =
  [
    "response_type";
    "client_id";
    "redirect_uri";
    "scope";
    "state";
    "code_challenge";
    "code_challenge_method";
    "client_secret";
    "response_mode";
  ]

(* A scope is a token without spaces (RFC 6749, 3.3): an empty one, or
   one with spaces, would change the list that the server reads. *)
let check_scope fn scope =
  List.iter
    (fun sc ->
      if sc = "" || String.exists (fun c -> c = ' ') sc then
        invalid_arg
          (Printf.sprintf "Openapi_oauth2.%s: ~scope has %S, not a scope" fn sc))
    scope

let start ~random ~redirect_uri ?(scope = []) ?(params = []) client =
  let endpoint =
    match client.authorization_endpoint with
    | Some e -> e
    | None ->
        invalid_arg
          "Openapi_oauth2.start: the client has no authorization endpoint"
  in
  List.iter
    (fun (k, _) ->
      if List.mem k reserved then
        invalid_arg ("Openapi_oauth2.start: ~params sets " ^ k))
    params;
  List.iteri
    (fun i (k, _) ->
      if
        List.exists
          (fun (k', _) -> k' = k)
          (List.filteri (fun j _ -> j < i) params)
      then invalid_arg ("Openapi_oauth2.start: ~params sets " ^ k ^ " twice"))
    params;
  check_scope "start" scope;
  let state = base64url (random_bytes ~random 32) in
  let verifier = Pkce.verifier ~random in
  if String.equal state verifier then
    invalid_arg
      "Openapi_oauth2.start: ~random gave the same bytes twice (not a random \
       source)";
  let query =
    [
      ("response_type", "code");
      ("client_id", client.client_id);
      ("redirect_uri", redirect_uri);
    ]
    @ (match scope with [] -> [] | s -> [ ("scope", String.concat " " s) ])
    @ [
        ("state", state);
        ("code_challenge", Pkce.challenge verifier);
        ("code_challenge_method", "S256");
      ]
    @ params
  in
  {
    client;
    redirect_uri;
    state;
    verifier;
    url = endpoint ^ "?" ^ form_encode query;
  }

let url s = s.url
let redirect_uri s = s.redirect_uri
let session_client s = s.client

type code = { code : string; scope : string option }

let code_scope c = c.scope

let pct_decode s =
  let n = String.length s in
  let b = Buffer.create n in
  let hex c =
    match c with
    | '0' .. '9' -> Some (Char.code c - 48)
    | 'a' .. 'f' -> Some (Char.code c - 87)
    | 'A' .. 'F' -> Some (Char.code c - 55)
    | _ -> None
  in
  let rec go i =
    if i < n then
      match s.[i] with
      | '+' ->
          Buffer.add_char b ' ';
          go (i + 1)
      | '%' when i + 2 < n -> (
          match (hex s.[i + 1], hex s.[i + 2]) with
          | Some h, Some l ->
              Buffer.add_char b (Char.chr ((h * 16) + l));
              go (i + 3)
          | _ ->
              Buffer.add_char b '%';
              go (i + 1))
      | c ->
          Buffer.add_char b c;
          go (i + 1)
  in
  go 0;
  Buffer.contents b

let redirect s query =
  let params =
    List.filter_map
      (fun kv ->
        if kv = "" then None
        else
          match String.index_opt kv '=' with
          | Some i ->
              Some
                ( pct_decode (String.sub kv 0 i),
                  pct_decode (String.sub kv (i + 1) (String.length kv - i - 1))
                )
          | None -> Some (pct_decode kv, ""))
      (String.split_on_char '&' query)
  in
  let one k =
    match List.filter (fun (n, _) -> n = k) params with
    | [] -> Ok None
    | [ (_, v) ] -> Ok (Some v)
    | _ -> Error k
  in
  let invalid m = Some (Error (Invalid m)) in
  (* Without this session's state, a request is not its redirect: anyone
     can send one, and it must not end the wait for the real one. *)
  match (one "state", one "code", one "error") with
  | (Error _ | Ok None), _, _ -> None
  | Ok (Some st), _, _ when not (constant_time_equal st s.state) -> None
  | _, Error k, _ | _, _, Error k ->
      invalid ("the redirect has several " ^ k ^ " parameters")
  | Ok (Some _), _, Ok (Some error) ->
      let opt k =
        match one k with Ok (Some v) when v <> "" -> Some v | _ -> None
      in
      Some
        (Error
           (refused_error ~description:(opt "error_description")
              ~uri:(opt "error_uri") error))
  | Ok (Some _), Ok (Some code), Ok None when code <> "" ->
      (* Google's redirect gives the scopes granted, which may be fewer
         than those asked for. *)
      let scope =
        match one "scope" with Ok (Some v) when v <> "" -> Some v | _ -> None
      in
      Some (Ok { code; scope })
  | Ok (Some _), _, Ok None -> invalid "the redirect has no code"

(* The device flow *)

type device = {
  device_code : string;
  user_code : string;
  verification_uri : string;
  verification_uri_complete : string option;
  expires_at : Ptime.t;
  interval : float;
}

let user_code d = d.user_code
let verification_uri d = d.verification_uri
let verification_uri_complete d = d.verification_uri_complete
let device_expires_at d = d.expires_at

(* Answers of the token and device endpoints *)

(* A duration in seconds: a number, or a string of one, as some servers
   send. *)
let seconds =
  Jsont.any ~kind:"seconds" ~dec_number:Jsont.number
    ~dec_string:
      (Jsont.map
         ~dec:(fun s ->
           match float_of_string_opt (String.trim s) with
           | Some f -> f
           | None -> Jsont.Error.msg Jsont.Meta.none "not a number of seconds")
         Jsont.string)
    ()

type answer = {
  error : string option;
  error_description : string option;
  error_uri : string option;
  access_token : string option;
  token_type : string option;
  expires_in : float option;
  refresh_token : string option;
  refresh_token_expires_in : float option;
  scope : string option;
  id_token : string option;
  device_code : string option;
  user_code : string option;
  verification_uri : string option;
  verification_uri_complete : string option;
  interval : float option;
}

(* An answer's [error]: the RFC's code, or the object of Google's APIs,
   [{"code": 400, "message": "...", "status": "INVALID_ARGUMENT"}], as
   its status and its message. An object without a status is no OAuth
   error: the response stays a failure, with its body. *)
let error_member =
  let obj =
    Jsont.Object.map ~kind:"error object" (fun status message ->
        match status with
        | Some s when s <> "" -> (Some s, message)
        | _ -> (None, None))
    |> Jsont.Object.opt_mem "status" Jsont.string
    |> Jsont.Object.opt_mem "message" Jsont.string
    |> Jsont.Object.skip_unknown |> Jsont.Object.finish
  in
  Jsont.any ~kind:"OAuth error"
    ~dec_string:(Jsont.map ~dec:(fun e -> (Some e, None)) Jsont.string)
    ~dec_object:obj ()

(* [scope]: a string, or an array of strings, as some servers send. *)
let scope_jsont =
  Jsont.any ~kind:"scope" ~dec_string:Jsont.string
    ~dec_array:(Jsont.map ~dec:(String.concat " ") (Jsont.list Jsont.string))
    ()

(* A member that may be absent or null: [None] either way. A server that
   writes ["refresh_token": null] must not make its answer unreadable,
   which would lose a new refresh token. *)
let nullable name c = Jsont.Object.mem name (Jsont.option c) ~dec_absent:None

(* A duration that makes sense: finite and not negative. *)
let duration d =
  Option.bind d (fun s -> if Float.is_finite s && s >= 0. then Some s else None)

let answer_jsont =
  let str name = nullable name Jsont.string in
  Jsont.Object.map ~kind:"OAuth answer"
    (fun
      error
      error_description
      error_uri
      access_token
      token_type
      expires_in
      refresh_token
      refresh_token_expires_in
      scope
      id_token
      device_code
      user_code
      verification_uri
      verification_url
      verification_uri_complete
      interval
    ->
      {
        error = Option.bind error fst;
        error_description =
          (match error_description with
          | Some _ -> error_description
          | None -> Option.bind error snd);
        error_uri;
        access_token;
        token_type;
        expires_in;
        refresh_token;
        refresh_token_expires_in = duration refresh_token_expires_in;
        scope;
        id_token;
        device_code;
        user_code;
        verification_uri =
          (match verification_uri with
          | Some _ -> verification_uri
          | None -> verification_url);
        verification_uri_complete;
        interval = duration interval;
      })
  |> nullable "error" error_member
  |> str "error_description" |> str "error_uri" |> str "access_token"
  |> str "token_type"
  |> nullable "expires_in" seconds
  |> str "refresh_token"
  |> nullable "refresh_token_expires_in" seconds
  |> nullable "scope" scope_jsont
  |> str "id_token" |> str "device_code" |> str "user_code"
  |> str "verification_uri"
  (* Google's device endpoint says verification_url. *)
  |> str "verification_url"
  |> str "verification_uri_complete"
  |> nullable "interval" seconds
  |> Jsont.Object.skip_unknown |> Jsont.Object.finish

let decode_answer body =
  match Openapi_runtime.decode_json answer_jsont body with
  | Ok a -> Some a
  | Error _ -> None

let refused ~status ~endpoint (a : answer) =
  match a.error with
  | Some error ->
      Some
        (refused_error ?status ~endpoint ~description:a.error_description
           ~uri:a.error_uri error)
  | None -> None

let rec error_status = function
  | Openapi_runner.Status { status; _ }
  | Unexpected { status; _ }
  | Redirected { status; _ } ->
      Some status
  | Rate_limited { error; _ } -> error_status error
  | Api _ | Transport _ | Not_sent _ | Unsendable _ | Runtime _ | Page_cycle _
  | Poll_timeout _ | Deadline _ ->
      None

(* A failure that may not happen again: no response, a 408, a 429 or a
   5xx. *)
let transient = function
  | Openapi_runner.Transport _ | Not_sent _ -> true
  | e -> (
      match error_status e with
      | Some s -> s = 408 || s = 429 || s >= 500
      | None -> false)

(* The answer of a 2xx response, or the OAuth error of another one: the
   RFC's 400 and 401 come as a runner's error with the body. *)
let classify ~endpoint r =
  match r with
  | Ok (raw : Openapi_runtime.raw) -> (
      match decode_answer raw.body with
      | Some a -> (
          match refused ~status:(Some raw.status) ~endpoint a with
          | Some e -> Error e
          | None -> Ok a)
      | None -> (
          let body =
            if String.length raw.body > Openapi_runner.max_error_body then
              String.sub raw.body 0 Openapi_runner.max_error_body
            else raw.body
          in
          match (raw.status, List.assoc_opt "location" raw.headers) with
          | (301 | 302 | 303 | 307 | 308), Some location ->
              Error
                (Failed
                   {
                     error =
                       Openapi_runner.Redirected
                         { status = raw.status; location; body };
                     endpoint;
                   })
          | _ when raw.status >= 300 ->
              Error
                (Failed
                   {
                     error =
                       Openapi_runner.Unexpected
                         {
                           status = raw.status;
                           reason = "a redirect, not an OAuth answer";
                           body;
                         };
                     endpoint;
                   })
          | _ ->
              (* A success that does not decode may still hold tokens, such
                 as an access token with an expires_in that is not a
                 number: its body is left out of the error, which may be
                 printed or logged. *)
              Error
                (Failed
                   {
                     error =
                       Openapi_runner.Unexpected
                         {
                           status = raw.status;
                           reason =
                             "not an OAuth answer in JSON (its body is left \
                              out: it may hold tokens)";
                           body = "";
                         };
                     endpoint;
                   })))
  | Error e -> (
      let rec body = function
        | Openapi_runner.Status { body; _ } | Unexpected { body; _ } ->
            Some body
        | Rate_limited { error; _ } -> body error
        | Api _ | Redirected _ | Transport _ | Not_sent _ | Unsendable _
        | Runtime _ | Page_cycle _ | Poll_timeout _ | Deadline _ ->
            None
      in
      match Option.bind (body e) decode_answer with
      | Some a -> (
          match refused ~status:(error_status e) ~endpoint a with
          | Some r -> Error r
          | None -> Error (Failed { error = e; endpoint }))
      | None -> Error (Failed { error = e; endpoint }))

(* [now] plus [s] seconds, finite and not negative: past the end of time,
   the end of time. *)
let add_seconds now s =
  match Option.bind (Ptime.Span.of_float_s s) (Ptime.add_span now) with
  | Some t -> t
  | None -> Ptime.max

let token_of_answer ~now (a : answer) =
  match a.access_token with
  | None | Some "" -> Error (Invalid "the token response has no access_token")
  | Some access_token -> (
      let token_type = Option.value a.token_type ~default:"bearer" in
      if String.lowercase_ascii token_type <> "bearer" then
        Error
          (Invalid
             (Printf.sprintf "a token of type %s, not bearer"
                (sanitize ~max:32 token_type)))
      else
        match a.expires_in with
        | Some s when Float.is_nan s ->
            Error (Invalid "a token response whose expires_in is not a number")
        | Some s when s < 0. ->
            (* A token that expired before it came would fail every
               request, and a credentials provider would ask for another
               one at each. 0 is taken as unknown, as Go's oauth2 package
               takes it. *)
            Error
              (Invalid
                 (Printf.sprintf
                    "a token that has already expired (expires_in %g)" s))
        | _ ->
            let at d = Option.map (add_seconds now) (duration d) in
            Ok
              {
                access_token;
                token_type;
                expires_at =
                  (match a.expires_in with Some 0. -> None | e -> at e);
                refresh_token =
                  (match a.refresh_token with Some "" -> None | r -> r);
                refresh_token_expires_at = at a.refresh_token_expires_in;
                scope = a.scope;
                id_token = a.id_token;
              })

(* An operation, and its endpoint's URL for errors. Its bodies hold the
   client secret, refresh tokens, assertions and the tokens of the
   response: they stay out of the log events. *)
let request ?(client_auth = true) ?(idempotent = false) client endpoint fields =
  let fields =
    if not client_auth then fields
    else
      fields
      @ [ ("client_id", client.client_id) ]
      @
      match client.client_secret with
      | Some s -> [ ("client_secret", s) ]
      | _ -> []
  in
  ( endpoint.base ^ endpoint.path,
    Openapi_runtime.make ~meth:`POST ~base_url:endpoint.base ~path:endpoint.path
      ~headers:[ ("Accept", "application/json") ]
      ~body:(Form_body fields) ~idempotent ~secret:true ~response:Raw () )

(* Requests *)

module type IO = sig
  type 'a t

  val return : 'a -> 'a t
  val bind : 'a t -> ('a -> 'b t) -> 'b t
  val map : ('a -> 'b) -> 'a t -> 'b t
  val fail : exn -> 'a t
  val catch : (unit -> 'a t) -> (exn -> 'a t) -> 'a t
end

module type RUNNER = sig
  module Io : IO

  type client

  val run :
    client -> 'a Openapi_runtime.op -> ('a, Openapi_runner.error) result Io.t
end

module type LOCK = sig
  type 'a io
  type t

  val create : unit -> t
  val with_lock : t -> (unit -> 'a io) -> 'a io
  val protect : (unit -> 'a io) -> 'a io
end

module type CACHE = sig
  type 'a io

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list io

  type 'e t

  val make :
    ?margin:float ->
    ?cooldown:float ->
    ?now:(unit -> Ptime.t) ->
    ?on_renewal:(token -> unit io) ->
    ?token:token ->
    expired:'e ->
    (token option -> (token, 'e) result io) ->
    'e t

  val static : token -> 'e t
  val token : 'e t -> (token, 'e) result io
  val current : 'e t -> token option
  val invalidate : 'e t -> token -> unit

  val credentials :
    ?headers:(token -> (string * string) list) ->
    error:('e -> exn) ->
    'e t ->
    credentials
end

module Cache (Io : IO) (L : LOCK with type 'a io := 'a Io.t) = struct
  let ( let* ) = Io.bind

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list Io.t

  (* One renewal at a time: the requests that wait find the token that the
     first one got, as [f] checks again. A failure leaves the lock as a
     result, and is raised once it is released: Eio's mutexes and Async's
     sequencers stop working when an exception crosses them. *)
  let one_at_a_time lock f =
    let* r =
      L.with_lock lock (fun () ->
          Io.catch
            (fun () -> Io.map (fun h -> Ok h) (f ()))
            (fun e -> Io.return (Error e)))
    in
    match r with Ok h -> Io.return h | Error e -> Io.fail e

  (* Whether the headers [mine] are among [sent], names in any case. *)
  let among mine sent =
    let norm (k, v) = (String.lowercase_ascii k, v) in
    let sent = List.map norm sent in
    mine <> [] && List.for_all (fun h -> List.mem (norm h) sent) mine

  type 'e failure = Failed of 'e | Raised of exn

  type 'e t = {
    now : unit -> Ptime.t;
    margin : float;
    cooldown : float;
    renew : ('e * (token option -> (token, 'e) result Io.t)) option;
        (** The error of a new token that has already expired, and the
            renewal; none for a token that is never renewed. *)
    on_renewal : (token -> unit Io.t) option;
    lock : L.t;
    mutable current : token option;
    mutable invalid : bool;  (** The server refused [current]. *)
    mutable until : Ptime.t option;
        (** The end of a cooldown, when a token that is still valid is
            sent without trying to renew it. *)
    mutable renewals : int;  (** The renewals that ended. *)
    mutable failure : 'e failure option;
        (** The last renewal's, if it failed with no token to send. *)
  }

  let make ?(margin = 300.) ?(cooldown = 30.) ?(now = system_now) ?on_renewal
      ?token ~expired renew =
    {
      now;
      margin;
      cooldown;
      renew = Some (expired, renew);
      on_renewal;
      lock = L.create ();
      current = token;
      invalid = false;
      until = None;
      renewals = 0;
      failure = None;
    }

  let static token =
    {
      now = system_now;
      margin = 0.;
      cooldown = 0.;
      renew = None;
      on_renewal = None;
      lock = L.create ();
      current = Some token;
      invalid = false;
      until = None;
      renewals = 0;
      failure = None;
    }

  let current c = c.current

  let invalidate c (t : token) =
    match c.current with
    | Some cur when cur.access_token = t.access_token -> c.invalid <- true
    | _ -> ()

  (* Whether [t] has more than [margin] seconds left. *)
  let lasts c ~margin (t : token) =
    match t.expires_at with
    | Some e -> Ptime.Span.to_float_s (Ptime.diff e (c.now ())) > margin
    | None -> true

  let cooling c =
    match c.until with
    | Some u -> Ptime.is_later u ~than:(c.now ())
    | None -> false

  let cool_down c =
    c.until <- Some (add_seconds (c.now ()) (Float.max 0. c.cooldown))

  (* The current token, if it can be sent without a renewal. *)
  let ready c =
    match c.current with
    | Some t when (not c.invalid) && lasts c ~margin:c.margin t -> Some t
    | Some t when (not c.invalid) && cooling c && lasts c ~margin:0. t -> Some t
    | _ -> None

  let save c t = match c.on_renewal with None -> Io.return () | Some f -> f t

  (* A renewal that failed: the current token while it is valid, and the
     server did not refuse it, for [cooldown] seconds; or else the
     failure, for this request and those that waited for the renewal. *)
  let failed c f =
    match c.current with
    | Some t when (not c.invalid) && lasts c ~margin:0. t ->
        cool_down c;
        Io.return (Ok t)
    | _ -> (
        c.failure <- Some f;
        match f with Failed e -> Io.return (Error e) | Raised x -> Io.fail x)

  let renew_now c (expired, renew) =
    let* r =
      Io.catch
        (fun () -> Io.map (fun r -> Ok r) (renew c.current))
        (fun x -> Io.return (Error x))
    in
    c.renewals <- c.renewals + 1;
    c.failure <- None;
    match r with
    | Ok (Ok n) when lasts c ~margin:0. n ->
        c.current <- Some n;
        c.invalid <- false;
        if lasts c ~margin:c.margin n then c.until <- None else cool_down c;
        let* () = save c n in
        Io.return (Ok n)
    | Ok (Ok n) ->
        (* A token that has already expired, by the cache's clock, as a
           grant of the program's may give: a failure, which leaves the
           current token in place. A new refresh token, which may have
           replaced the old one, is kept, and saved. *)
        let* () =
          match (c.current, n.refresh_token) with
          | Some t, Some _ when n.refresh_token <> t.refresh_token ->
              let t =
                {
                  t with
                  refresh_token = n.refresh_token;
                  refresh_token_expires_at = n.refresh_token_expires_at;
                }
              in
              c.current <- Some t;
              save c t
          | _ -> Io.return ()
        in
        failed c (Failed expired)
    | Ok (Error e) -> failed c (Failed e)
    | Error x -> failed c (Raised x)

  let token c =
    match (ready c, c.renew, c.current) with
    | Some t, _, _ -> Io.return (Ok t)
    | None, None, Some t -> Io.return (Ok t)
    | None, None, None -> assert false
    | None, Some renew, _ ->
        let seen = c.renewals in
        one_at_a_time c.lock (fun () ->
            match (ready c, c.failure) with
            | Some t, _ -> Io.return (Ok t)
            | None, Some (Failed e) when c.renewals > seen ->
                (* A renewal failed while this request waited. *)
                Io.return (Error e)
            | None, Some (Raised x) when c.renewals > seen -> Io.fail x
            | None, _ ->
                (* The renewal, and the saving of its token, go on if the
                   request that started it is cancelled: the server may
                   have replaced the refresh token already. *)
                L.protect (fun () -> renew_now c renew))

  let credentials ?(headers = headers) ~error c : credentials =
   fun ?rejected () ->
    (* The token whose headers the server refused, if it is the current
       one: it is renewed, once for all the requests refused with it. *)
    let refused =
      match (rejected, c.current) with
      | Some sent, Some t when among (headers t) sent ->
          invalidate c t;
          true
      | _ -> false
    in
    match (c.renew, rejected) with
    | None, Some sent when refused ->
        (* Nothing to renew it with: the rejected headers as they were,
           and the request fails with its 401. *)
        Io.return sent
    | _ -> (
        let* r = token c in
        match r with
        | Ok t -> Io.return (headers t)
        | Error e -> Io.fail (error e))
end

(* Make's result, documented in the interface. *)
module type S = sig
  type 'a io
  type http

  val exchange : http -> session -> code -> (token, error) result io
  val device : ?scope:string list -> http -> client -> (device, error) result io

  val poll :
    sleep:(float -> unit io) ->
    http ->
    client ->
    device ->
    (token, error) result io

  val refresh :
    ?retry:bool ->
    ?scope:string list ->
    http ->
    client ->
    token ->
    (token, error) result io

  val jwt_bearer :
    ?retry:bool ->
    ?scope:string list ->
    ?now:(unit -> Ptime.t) ->
    http ->
    token_endpoint:string ->
    assertion:string ->
    (token, error) result io

  val client_credentials :
    ?retry:bool ->
    ?scope:string list ->
    http ->
    client ->
    (token, error) result io

  val revoke : ?retry:bool -> http -> client -> token -> (unit, error) result io

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list io

  module Cache :
    CACHE with type 'a io := 'a io and type credentials := credentials

  val credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?retry:bool ->
    ?on_refresh:(token -> unit io) ->
    ?error:(error -> exn) ->
    http ->
    client ->
    token ->
    credentials

  val grant_credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?error:(error -> exn) ->
    client ->
    (unit -> (token, error) result io) ->
    credentials

  val jwt_credentials :
    ?margin:float ->
    ?cooldown:float ->
    ?headers:(token -> (string * string) list) ->
    ?error:(error -> exn) ->
    ?retry:bool ->
    ?scope:string list ->
    ?now:(unit -> Ptime.t) ->
    http ->
    token_endpoint:string ->
    assertion:(Ptime.t -> (string, string) result io) ->
    credentials
end

module Make (R : RUNNER) (L : LOCK with type 'a io := 'a R.Io.t) = struct
  let ( let* ) = R.Io.bind
  let send http (endpoint, op) = R.Io.map (classify ~endpoint) (R.run http op)

  let token (client : client) http op =
    let* r = send http op in
    R.Io.return (Result.bind r (token_of_answer ~now:(client.now ())))

  let exchange http s code =
    let* r =
      token s.client http
        (request s.client s.client.token_endpoint
           [
             ("grant_type", "authorization_code");
             ("code", code.code);
             ("redirect_uri", s.redirect_uri);
             ("code_verifier", s.verifier);
           ])
    in
    (* The scopes granted: the token response's, or else the redirect's. *)
    R.Io.return
      (Result.map
         (fun (t : token) ->
           match t.scope with
           | Some _ -> t
           | None -> { t with scope = code.scope })
         r)

  let device ?(scope = []) http client =
    check_scope "device" scope;
    match client.device_authorization_endpoint with
    | None ->
        R.Io.return
          (Error (Invalid "the client has no device authorization endpoint"))
    | Some url ->
        let* r =
          send http
            (request client
               (endpoint "device_authorization_endpoint" url)
               (match scope with
               | [] -> []
               | s -> [ ("scope", String.concat " " s) ]))
        in
        R.Io.return
          (Result.bind r (fun (a : answer) ->
               match (a.device_code, a.user_code, a.verification_uri) with
               | Some device_code, Some user_code, Some verification_uri ->
                   Ok
                     {
                       device_code;
                       user_code;
                       verification_uri;
                       verification_uri_complete = a.verification_uri_complete;
                       (* RFC 8628 3.2: expires_in is required; 15 minutes,
                          GitHub's, if it is missing. *)
                       expires_at =
                         add_seconds (client.now ())
                           (Option.value (duration a.expires_in) ~default:900.);
                       interval =
                         Float.max 1. (Option.value a.interval ~default:5.);
                     }
               | _ ->
                   Error
                     (Invalid
                        "the device authorization response lacks device_code, \
                         user_code or verification_uri")))

  let expired =
    refused_error
      ~description:(Some "The device code expired before it was used.")
      ~uri:None "expired_token"

  let poll ~sleep http client (d : device) =
    let now = client.now in
    let op =
      request client client.token_endpoint
        [
          ("grant_type", "urn:ietf:params:oauth:grant-type:device_code");
          ("device_code", d.device_code);
        ]
    in
    let rec loop interval =
      if Ptime.is_later (add_seconds (now ()) interval) ~than:d.expires_at then
        R.Io.return (Error expired)
      else
        let* () = sleep interval in
        let* r = send http op in
        match r with
        | Error (Refused { error = "authorization_pending"; _ }) ->
            loop interval
        | Error (Refused { error = "slow_down"; _ }) ->
            (* RFC 8628 3.5: 5 seconds more, for this and later requests. *)
            loop (interval +. 5.)
        | Error (Failed { error; _ }) when transient error ->
            (* A network error or a 5xx, which the runner does not retry
               for a POST: polling again is harmless, at half the pace
               (RFC 8628 3.5). *)
            loop (interval *. 2.)
        | Error _ as e -> R.Io.return e
        | Ok a -> R.Io.return (token_of_answer ~now:(now ()) a)
    in
    loop d.interval

  (* The JWT is the credential: the client's id is never sent. *)
  let jwt_client ?now token_endpoint = client ?now ~token_endpoint ""

  let jwt_bearer ?(retry = true) ?(scope = []) ?now http ~token_endpoint
      ~assertion =
    check_scope "jwt_bearer" scope;
    let client = jwt_client ?now token_endpoint in
    token client http
      (request ~client_auth:false ~idempotent:retry client client.token_endpoint
         ([
            ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer");
            ("assertion", assertion);
          ]
         @ match scope with [] -> [] | s -> [ ("scope", String.concat " " s) ]))

  let client_credentials ?(retry = true) ?(scope = []) http client =
    check_scope "client_credentials" scope;
    token client http
      (request ~idempotent:retry client client.token_endpoint
         ([ ("grant_type", "client_credentials") ]
         @ match scope with [] -> [] | s -> [ ("scope", String.concat " " s) ]))

  let refresh ?(retry = false) ?(scope = []) http client (t : token) =
    check_scope "refresh" scope;
    match t.refresh_token with
    | None -> R.Io.return (Error (Invalid "the token has no refresh token"))
    | Some refresh_token ->
        let* r =
          token client http
            (request ~idempotent:retry client client.token_endpoint
               ([
                  ("grant_type", "refresh_token");
                  ("refresh_token", refresh_token);
                ]
               @
               match scope with
               | [] -> []
               | s -> [ ("scope", String.concat " " s) ]))
        in
        R.Io.return
          (Result.map
             (fun (n : token) ->
               (* Without a new refresh token, the old one stays; without
                  scopes, the old ones (RFC 6749 5.1). *)
               let n =
                 match n.scope with
                 | Some _ -> n
                 | None -> { n with scope = t.scope }
               in
               match n.refresh_token with
               | Some _ -> n
               | None ->
                   {
                     n with
                     refresh_token = t.refresh_token;
                     refresh_token_expires_at = t.refresh_token_expires_at;
                   })
             r)

  let revoke ?(retry = true) http client (t : token) =
    match client.revocation_endpoint with
    | None ->
        R.Io.return (Error (Invalid "the client has no revocation endpoint"))
    | Some e ->
        (* Revoking the refresh token revokes the grant, and with it the
           access tokens that it gave (RFC 7009 2.1). *)
        let value, hint =
          match t.refresh_token with
          | Some r -> (r, "refresh_token")
          | None -> (t.access_token, "access_token")
        in
        let endpoint, op =
          request ~idempotent:retry client e
            [ ("token", value); ("token_type_hint", hint) ]
        in
        let* r = R.run http op in
        R.Io.return
          (match r with
          | Ok raw when raw.status < 300 -> (
              (* A success has no body to speak of (RFC 7009 2.2), but a
                 server may answer an error with a 200, as GitHub does. *)
              match
                Option.bind (decode_answer raw.body)
                  (refused ~status:(Some raw.status) ~endpoint)
              with
              | Some e -> Error e
              | None -> Ok ())
          | r -> Result.map ignore (classify ~endpoint r))

  type credentials =
    ?rejected:(string * string) list -> unit -> (string * string) list R.Io.t

  module Cache = Cache (R.Io) (L)

  let runner_exn e = Openapi_runner.Error (runner_error e)
  let expired_token = Invalid "the new token has already expired"

  let credentials ?margin ?cooldown ?headers ?retry ?on_refresh
      ?(error = runner_exn) http client (t : token) : credentials =
    let cache =
      if t.refresh_token = None then Cache.static t
      else
        Cache.make ?margin ?cooldown ~now:client.now ?on_renewal:on_refresh
          ~token:t ~expired:expired_token (fun current ->
            refresh ?retry http client (Option.value current ~default:t))
    in
    Cache.credentials ?headers ~error cache

  let grant_credentials ?margin ?cooldown ?headers ?(error = runner_exn) client
      grant : credentials =
    Cache.credentials ?headers ~error
      (Cache.make ?margin ?cooldown ~now:client.now ~expired:expired_token
         (fun _ -> grant ()))

  let jwt_credentials ?margin ?cooldown ?headers ?(error = runner_exn) ?retry
      ?scope ?now http ~token_endpoint ~assertion : credentials =
    let client = jwt_client ?now token_endpoint in
    Cache.credentials ?headers ~error
      (Cache.make ?margin ?cooldown ~now:client.now ~expired:expired_token
         (fun _ ->
           let* a = assertion (client.now ()) in
           match a with
           | Error m ->
               R.Io.fail
                 (Openapi_runner.Error
                    (Openapi_runner.Runtime ("OAuth: signing the JWT: " ^ m)))
           | Ok assertion ->
               jwt_bearer ?retry ?scope ?now http ~token_endpoint ~assertion))
end
