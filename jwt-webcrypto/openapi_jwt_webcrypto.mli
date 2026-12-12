(** Sign JSON Web Tokens (JWTs) with an RSA private key, in JavaScript and
    WebAssembly.

    A program proves who it is by signing a JWT with its private key, as a
    GitHub App does with GitHub, or a Google service account with Google.
    openapi-jwt signs them in native programs. This library signs them in
    programs compiled with js_of_ocaml or wasm_of_ocaml, through WebCrypto,
    the cryptography API of JavaScript ([crypto.subtle]). Its tests run
    under Node.js.

    Both libraries use RS256, the RSA signature with SHA-256 that RFC 7518
    defines for JWTs. RS256 always gives the same signature for the same
    key and data, so the two libraries write the same JWTs.

    WebCrypto works asynchronously, so a signature comes as an Lwt promise.
    Since [Openapi_oauth2.Jwt.encode] wants a signer that answers at once,
    a JWT is written in two steps instead. [Openapi_oauth2.Jwt.input] gives
    the bytes to sign, and [Openapi_oauth2.Jwt.signed] adds the signature
    to them:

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
(** An RSA private key, held by WebCrypto. The program can sign with it,
    but cannot read it back. *)

val key_of_pem : string -> (key, string) result Lwt.t
(** [key_of_pem pem] reads an RSA private key written in PEM, the text
    format that starts with a [-----BEGIN] line. Keys come in two forms,
    and both are read: [BEGIN PRIVATE KEY] (PKCS#8), as in Google's
    service-account files, and [BEGIN RSA PRIVATE KEY] (PKCS#1), as GitHub
    gives an App's key. WebCrypto reads only the first form, so a key of
    the second form is converted before WebCrypto gets it.

    The key must have 2048 bits or more, as RS256 requires. A key that is
    not RSA or is too small gives an error, with openapi-jwt's messages.
    So does a program that runs without WebCrypto. *)

val signer : key -> string -> (string, string) result Lwt.t
(** [signer key data] signs [data] with [key], and gives the signature's
    bytes, which [Openapi_oauth2.Jwt.signed] puts in the JWT. *)
