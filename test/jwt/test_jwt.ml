(* RS256 JWTs: the same for a key in PKCS#1 and PKCS#8, a signature that
   the public key verifies, and the refusals. *)
let read f = In_channel.with_open_bin f In_channel.input_all

let claims =
  Jsont.Json.object'
    [
      Jsont.Json.mem (Jsont.Json.name "iss") (Jsont.Json.string "app");
      Jsont.Json.mem (Jsont.Json.name "iat") (Jsont.Json.int 1700000000);
    ]

let get = function Ok v -> v | Error m -> failwith m

(* The example of openapi_jwt.mli, word for word. *)
let sign pem =
  Result.bind (Openapi_jwt.key_of_pem pem) (fun key ->
      Openapi_oauth2.Jwt.encode (Openapi_jwt.signer key)
        (Jsont.Json.object'
           [ Jsont.Json.mem (Jsont.Json.name "iss") (Jsont.Json.string "app") ]))

(* The example of Openapi_oauth2.S.jwt_credentials, word for word. *)
let assertion ~email key now =
  let now = Float.round (Ptime.to_float_s now) in
  let s name v = Jsont.Json.mem (Jsont.Json.name name) (Jsont.Json.string v) in
  let n name v = Jsont.Json.mem (Jsont.Json.name name) (Jsont.Json.number v) in
  Openapi_oauth2.Jwt.encode (Openapi_jwt.signer key)
    (Jsont.Json.object'
       [
         s "iss" email;
         s "aud" "https://oauth2.googleapis.com/token";
         s "scope" "https://www.googleapis.com/auth/cloud-platform";
         n "iat" now;
         n "exp" (now +. 3600.);
       ])

let () =
  let k1 = get (Openapi_jwt.key_of_pem (read "test_key_pkcs1.pem")) in
  let k8 = get (Openapi_jwt.key_of_pem (read "test_key_pkcs8.pem")) in
  let jwt =
    get (Openapi_oauth2.Jwt.encode ~kid:"k1" (Openapi_jwt.signer k1) claims)
  in
  print_endline jwt;
  Printf.printf "the same with the key in PKCS#8: %b\n"
    (jwt
    = get (Openapi_oauth2.Jwt.encode ~kid:"k1" (Openapi_jwt.signer k8) claims));
  let input, signature =
    match String.split_on_char '.' jwt with
    | [ h; c; s ] -> (h ^ "." ^ c, s)
    | _ -> failwith "not three parts"
  in
  let public =
    match X509.Private_key.decode_pem (read "test_key_pkcs1.pem") with
    | Ok (`RSA k) -> Mirage_crypto_pk.Rsa.pub_of_priv k
    | _ -> failwith "not an RSA key"
  in
  let decode s =
    let s = String.map (function '-' -> '+' | '_' -> '/' | c -> c) s in
    let s = s ^ String.make ((4 - (String.length s mod 4)) mod 4) '=' in
    get
      (Result.map_error
         (fun _ -> "base64")
         (Jsont.Json.decode Openapi_runtime.base64 (Jsont.Json.string s)))
  in
  Printf.printf "the public key verifies it: %b\n"
    (Mirage_crypto_pk.Rsa.PKCS1.verify
       ~hashp:(fun h -> h = `SHA256)
       ~key:public ~signature:(decode signature) (`Message input));
  Printf.printf "without kid, header: %s\n"
    (decode
       (List.hd
          (String.split_on_char '.'
             (get (Openapi_oauth2.Jwt.encode (Openapi_jwt.signer k1) claims)))));
  let show name = function
    | Ok _ -> Printf.printf "%s: ok?!\n" name
    | Error m -> Printf.printf "%s: %s\n" name m
  in
  show "an EC key" (Openapi_jwt.key_of_pem (read "test_key_ec.pem"));
  show "a 1024-bit RSA key" (Openapi_jwt.key_of_pem (read "test_key_1024.pem"));
  (* x509's own message, which may change between versions. *)
  print_endline
    (match Openapi_jwt.key_of_pem "nothing" with
    | Ok _ -> "not PEM: ok?!"
    | Error _ -> "not PEM: refused");
  Printf.printf "the example signs: %b\n"
    (Result.is_ok (sign (read "test_key_pkcs8.pem")));
  show "claims not an object"
    (Openapi_oauth2.Jwt.encode (Openapi_jwt.signer k1)
       (Jsont.Json.list [ Jsont.Json.int 1 ]));
  Printf.printf "expiry: %s\n"
    (match Openapi_oauth2.Jwt.expiry jwt with Ok _ -> "?!" | Error m -> m);
  (match
     Openapi_oauth2.Jwt.expiry
       (get
          (Openapi_oauth2.Jwt.encode
             (fun _ -> Ok "sig")
             (Jsont.Json.object'
                [
                  Jsont.Json.mem (Jsont.Json.name "exp")
                    (Jsont.Json.int 1700003600);
                ])))
   with
  | Ok t ->
      Printf.printf "expiry of a token with only exp: %s\n" (Ptime.to_rfc3339 t)
  | Error m -> print_endline m);
  (match
     assertion ~email:"sa@project.iam.gserviceaccount.com" k1
       (Option.get (Ptime.of_float_s 1700000000.4))
   with
  | Ok j ->
      Printf.printf "a service account's JWT, claims: %s\n"
        (decode (List.nth (String.split_on_char '.' j) 1))
  | Error m -> print_endline m);
  show "a signer that fails"
    (Openapi_oauth2.Jwt.encode
       (fun _ -> Error "the key service is down")
       claims)
