(* RS256 JWTs with WebCrypto: the same as openapi-jwt's for the same key,
   in PKCS#1 and PKCS#8, and the same refusals. *)
let read f = In_channel.with_open_bin ("../jwt/" ^ f) In_channel.input_all

let claims =
  Jsont.Json.object'
    [
      Jsont.Json.mem (Jsont.Json.name "iss") (Jsont.Json.string "app");
      Jsont.Json.mem (Jsont.Json.name "iat") (Jsont.Json.number 1700000000.);
    ]

(* The example of openapi_jwt_webcrypto.mli, word for word. *)
let sign pem claims =
  let open Lwt.Syntax in
  let* key = Openapi_jwt_webcrypto.key_of_pem pem in
  match (key, Openapi_oauth2.Jwt.input claims) with
  | Error m, _ | _, Error m -> Lwt.return (Error m)
  | Ok key, Ok input ->
      let+ signature = Openapi_jwt_webcrypto.signer key input in
      Result.map
        (fun signature -> Openapi_oauth2.Jwt.signed input ~signature)
        signature

let jwt ?kid pem =
  let open Lwt.Syntax in
  let* key = Openapi_jwt_webcrypto.key_of_pem pem in
  match (key, Openapi_oauth2.Jwt.input ?kid claims) with
  | Error m, _ | _, Error m -> Lwt.return (Error m)
  | Ok key, Ok input ->
      let+ s = Openapi_jwt_webcrypto.signer key input in
      Result.map (fun signature -> Openapi_oauth2.Jwt.signed input ~signature) s

let show name = function
  | Ok v -> Printf.printf "%s: %s\n%!" name v
  | Error m -> Printf.printf "%s: %s\n%!" name m

let main =
  let open Lwt.Syntax in
  let* j1 = jwt ~kid:"k1" (read "test_key_pkcs1.pem") in
  (match j1 with Ok j -> print_endline j | Error m -> print_endline m);
  let* j8 = jwt ~kid:"k1" (read "test_key_pkcs8.pem") in
  Printf.printf "the same with the key in PKCS#8: %b\n%!"
    (Result.is_ok j1 && j1 = j8);
  let refused name pem =
    let+ k = Openapi_jwt_webcrypto.key_of_pem pem in
    show name (Result.map (fun _ -> "ok?!") k)
  in
  let* () = refused "an EC key" (read "test_key_ec.pem") in
  let* () = refused "a 1024-bit RSA key" (read "test_key_1024.pem") in
  let* () = refused "not PEM" "nothing" in
  let* () =
    refused "not base64"
      "-----BEGIN RSA PRIVATE KEY-----\n!!!!\n-----END RSA PRIVATE KEY-----\n"
  in
  let* () =
    refused "not a key"
      "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n"
  in
  let* s = sign (read "test_key_pkcs8.pem") claims in
  Printf.printf "the example signs: %b\n%!" (Result.is_ok s);
  let+ s =
    sign (read "test_key_pkcs1.pem") (Jsont.Json.list [ Jsont.Json.int 1 ])
  in
  show "claims not an object" s

let () =
  Lwt.on_failure main (fun e ->
      prerr_endline (Printexc.to_string e);
      exit 1)
