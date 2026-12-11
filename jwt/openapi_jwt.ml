type key = Mirage_crypto_pk.Rsa.priv

let key_of_pem pem =
  match X509.Private_key.decode_pem pem with
  (* RFC 7518 3.3: 2048 bits at least for RS256. *)
  | Ok (`RSA k) when Mirage_crypto_pk.Rsa.priv_bits k < 2048 ->
      Error "an RSA key of fewer than 2048 bits, too small for RS256"
  | Ok (`RSA k) -> Ok k
  | Ok _ -> Error "not an RSA key"
  | Error (`Msg m) -> Error m

(* RSA signing masks its computation with random numbers, against timing
   attacks. They come from a generator of our own that reads the system's
   entropy each time, rather than from mirage-crypto's default generator:
   that one must be set up by the program, and setting it here could clash
   with the program's own choice (Eio's, for one). It holds no state, and
   creating it reads nothing, so domains can share it. *)
let generator =
  Mirage_crypto_rng.create (module Mirage_crypto_rng_unix.Getentropy)

let signer key data =
  match
    Mirage_crypto_pk.Rsa.PKCS1.sign ~mask:(`Yes_with generator) ~hash:`SHA256
      ~key (`Message data)
  with
  | s -> Ok s
  | exception Mirage_crypto_pk.Rsa.Insufficient_key ->
      Error "the key is too small for RS256"
