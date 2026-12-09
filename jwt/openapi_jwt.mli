(** RS256 signatures for JSON Web Tokens: RSASSA-PKCS1-v1_5 with SHA-256
    (RFC 7518, 3.3), from an RSA private key. A program signs a JWT with
    its key to prove who it is: a GitHub App to GitHub, a Google service
    account to Google's token endpoint. [Openapi_oauth2.Jwt.encode] writes
    the JWT, and openapi-oauth2's [jwt_bearer] exchanges it for a token.

    {[
      (* The test (test/jwt) compiles this example. *)
      let sign pem =
        Result.bind (Openapi_jwt.key_of_pem pem) (fun key ->
            Openapi_oauth2.Jwt.encode (Openapi_jwt.signer key)
              (Jsont.Json.object'
                 [ Jsont.Json.mem (Jsont.Json.name "iss") (Jsont.Json.string "app") ]))
    ]} *)

type key
(** An RSA private key. *)

val key_of_pem : string -> (key, string) result
(** [key_of_pem pem] reads an RSA private key in PEM: PKCS#8 ([BEGIN
    PRIVATE KEY], as Google's service-account files have) or PKCS#1
    ([BEGIN RSA PRIVATE KEY], as GitHub gives an App's), of 2048 bits at
    least, as RS256 requires (RFC 7518, 3.3). *)

val signer : key -> string -> (string, string) result
(** [signer key] signs with RS256 and [key]: an
    [Openapi_oauth2.Jwt.signer]. The computation is masked with random
    numbers, against attacks that time it; they come from the system's
    entropy ([getrandom], [getentropy] or [BCryptGenRandom]) each time, not
    from mirage-crypto's default generator, which this library neither
    needs nor sets up. Fails if the key is too small for a SHA-256
    signature. *)
