open Js_of_ocaml

(* The PEM and DER of the keys. WebCrypto would read a PKCS#8 key itself,
   but not a PKCS#1 one, and its errors differ between environments: the
   checks are done here, with openapi-jwt's messages. *)

let pem_body pem =
  let lines = String.split_on_char '\n' pem |> List.map String.trim in
  let rec find = function
    | [] -> None
    | l :: rest
      when String.length l > 16
           && String.sub l 0 11 = "-----BEGIN "
           && String.ends_with ~suffix:"-----" l ->
        let label = String.sub l 11 (String.length l - 16) in
        let rec body acc = function
          | [] -> None
          | l :: _ when l = "-----END " ^ label ^ "-----" ->
              Some (label, String.concat "" (List.rev acc))
          | l :: rest -> body (l :: acc) rest
        in
        body [] rest
    | _ :: rest -> find rest
  in
  match find lines with
  | None -> Error "not a PEM key"
  | Some (label, b64) -> (
      match
        Jsont.Json.decode Openapi_runtime.base64 (Jsont.Json.string b64)
      with
      | Ok der -> Ok (label, der)
      | Error _ -> Error "not a PEM key: its body is not base64")

(* The DER element at [i] of [s]: its tag, where its contents start, and
   where they end. *)
let element s i =
  let n = String.length s in
  if i + 2 > n then None
  else
    let tag = Char.code s.[i] and l = Char.code s.[i + 1] in
    let start, len =
      if l < 0x80 then (i + 2, Some l)
      else
        let k = l land 0x7f in
        if k = 0 || k > 3 || i + 2 + k > n then (0, None)
        else
          let len = ref 0 in
          for j = 0 to k - 1 do
            len := (!len lsl 8) lor Char.code s.[i + 2 + j]
          done;
          (i + 2 + k, Some !len)
    in
    match len with
    | Some len when start + len <= n -> Some (tag, start, start + len)
    | _ -> None

let length n =
  if n < 0x80 then String.make 1 (Char.chr n)
  else
    let rec bytes n acc =
      if n = 0 then acc
      else bytes (n lsr 8) (String.make 1 (Char.chr (n land 0xff)) ^ acc)
    in
    let b = bytes n "" in
    String.make 1 (Char.chr (0x80 lor String.length b)) ^ b

let tlv tag contents =
  String.make 1 (Char.chr tag) ^ length (String.length contents) ^ contents

(* rsaEncryption (1.2.840.113549.1.1.1), with its NULL parameters. *)
let rsa_algorithm =
  "\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01\x05\x00"

(* The PrivateKeyInfo of PKCS#8 (RFC 5208) for a PKCS#1 RSAPrivateKey. *)
let pkcs8 pkcs1 = tlv 0x30 ("\x02\x01\x00" ^ rsa_algorithm ^ tlv 0x04 pkcs1)

(* The modulus's size in bits, from the RSAPrivateKey of PKCS#1 (RFC 8017,
   A.1.2): a sequence of the version, then the modulus. *)
let modulus_bits pkcs1 =
  match element pkcs1 0 with
  | Some (0x30, start, _) -> (
      match element pkcs1 start with
      | Some (0x02, _, after_version) -> (
          match element pkcs1 after_version with
          | Some (0x02, s, e) ->
              let i = ref s in
              while !i < e && pkcs1.[!i] = '\000' do
                incr i
              done;
              if !i = e then Some 0
              else
                let top = Char.code pkcs1.[!i] in
                let rec bits b = if b = 0 then 0 else 1 + bits (b lsr 1) in
                Some ((8 * (e - !i - 1)) + bits top)
          | _ -> None)
      | _ -> None)
  | _ -> None

(* The RSAPrivateKey of a PKCS#8 PrivateKeyInfo, if it is an RSA key. *)
let rsa_of_pkcs8 der =
  match element der 0 with
  | Some (0x30, start, _) -> (
      match element der start with
      | Some (0x02, _, after_version) -> (
          match element der after_version with
          | Some (0x30, s, e) -> (
              let algorithm =
                String.sub der after_version (e - after_version)
              in
              ignore s;
              if algorithm <> rsa_algorithm then Error "not an RSA key"
              else
                match element der e with
                | Some (0x04, s, e) -> Ok (String.sub der s (e - s))
                | _ -> Error "not a PKCS#8 key")
          | _ -> Error "not a PKCS#8 key")
      | _ -> Error "not a PKCS#8 key")
  | _ -> Error "not a PKCS#8 key"

let rsa_key pem =
  Result.bind (pem_body pem) (fun (label, der) ->
      let pkcs1 =
        match label with
        | "RSA PRIVATE KEY" -> Ok der
        | "PRIVATE KEY" -> rsa_of_pkcs8 der
        | _ -> Error "not an RSA key"
      in
      Result.bind pkcs1 (fun pkcs1 ->
          match modulus_bits pkcs1 with
          | None -> Error "not a PKCS#1 RSA key"
          (* RFC 7518 3.3: 2048 bits at least for RS256. *)
          | Some b when b < 2048 ->
              Error "an RSA key of fewer than 2048 bits, too small for RS256"
          | Some _ -> Ok (pkcs8 pkcs1)))

(* WebCrypto *)

type key = Crypto.cryptoKey Js.t

let buffer s =
  Crypto.buffer_source_of_array_buffer_view
    (Typed_array.Bytes.to_uint8Array (Bytes.of_string s))

let message err =
  let a = Promise.error_to_any err in
  let m =
    if Js.Unsafe.equals a Js.null || Js.Unsafe.equals a Js.undefined then None
    else if Js.to_string (Js.typeof a) = "string" then
      Some (Js.to_string (Js.Unsafe.coerce a))
    else
      let m = Js.Unsafe.get a "message" in
      if Js.to_string (Js.typeof m) = "string" then
        Some (Js.to_string (Js.Unsafe.coerce m))
      else None
  in
  Option.value m ~default:"WebCrypto failed"

(* A promise's value, or its rejection as an error. *)
let await what p =
  Lwt.catch
    (fun () -> Lwt.map Result.ok (Js_of_ocaml_lwt.Promise.to_lwt p))
    (function
      | Js_of_ocaml_lwt.Promise.Rejected err ->
          Lwt.return (Error (what ^ ": " ^ message err))
      | e -> Lwt.fail e)

let subtle () =
  if not (Crypto.is_supported ()) then None
  else
    let s = Js.Unsafe.get (Crypto.crypto ()) "subtle" in
    if Js.Unsafe.equals s Js.undefined then None
    else Some (s : Crypto.subtleCrypto Js.t)

let key_of_pem pem =
  match (rsa_key pem, subtle ()) with
  | Error m, _ -> Lwt.return (Error m)
  | Ok _, None -> Lwt.return (Error "no WebCrypto (crypto.subtle) here")
  | Ok der, Some subtle ->
      await "importing the key"
        (subtle##importKey (Js.string "pkcs8") (buffer der)
           (Crypto.to_algorithm
              (RSA_import
                 {
                   name = Js.string "RSASSA-PKCS1-v1_5";
                   hash = Crypto.to_algorithm SHA_256;
                 }))
           Js._false
           (Js.array [| Js.string "sign" |]))

let signer key data =
  match subtle () with
  | None -> Lwt.return (Error "no WebCrypto (crypto.subtle) here")
  | Some subtle ->
      Lwt.map
        (Result.map Typed_array.String.of_arrayBuffer)
        (await "signing"
           (subtle##sign
              (Crypto.to_algorithm RSASSA_PKCS1_v1_5)
              key (buffer data)))
