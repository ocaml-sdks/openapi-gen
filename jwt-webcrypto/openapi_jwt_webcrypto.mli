(** RS256 signatures for JSON Web Tokens with WebCrypto: RSASSA-PKCS1-v1_5
    with SHA-256 (RFC 7518, 3.3), from an RSA private key, in programs
    compiled with js_of_ocaml or wasm_of_ocaml, with the standard WebCrypto
    API ([crypto.subtle]); its tests run under Node.js. It is openapi-jwt's
    counterpart, and gives the same signatures: RS256 is deterministic.

    WebCrypto signs asynchronously, so the signature is an Lwt promise,
    and a JWT is written in two steps, with [Openapi_oauth2.Jwt.input] and
    [Openapi_oauth2.Jwt.signed]:

    {[
      (* The test (test/jwt-webcrypto) compiles this example. *)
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
    ]} *)

type key
(** An RSA private key, imported into WebCrypto, for signing only. *)

val key_of_pem : string -> (key, string) result Lwt.t
(** [key_of_pem pem] reads an RSA private key in PEM: PKCS#8 ([BEGIN
    PRIVATE KEY], as Google's service-account files have) or PKCS#1
    ([BEGIN RSA PRIVATE KEY], as GitHub gives an App's), of 2048 bits at
    least, as RS256 requires (RFC 7518, 3.3). WebCrypto imports only
    PKCS#8: a PKCS#1 key is wrapped in it first. The key cannot be
    exported again. Fails, as openapi-jwt's, on a key that is not RSA or
    is too small, and when the environment has no WebCrypto. *)

val signer : key -> string -> (string, string) result Lwt.t
(** [signer key data] is the RS256 signature of [data] with [key]: its
    bytes, which [Openapi_oauth2.Jwt.signed] writes in the JWT. *)
