(* SHA-256 and HMAC-SHA256, against Python's hashlib and hmac, and RFC 4231. *)
let sha256_vectors =
  [
    ( "the empty string",
      "",
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" );
    ( "abc",
      "abc",
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" );
    ( "55 a",
      String.make 55 'a',
      "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318" );
    ( "56 a",
      String.make 56 'a',
      "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a" );
    ( "64 a",
      String.make 64 'a',
      "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb" );
    ( "100000 a",
      String.make 100000 'a',
      "6d1cf22d7cc09b085dfc25ee1a1f3ae0265804c607bc2074ad253bcc82fd81ee" );
    ( "all bytes",
      String.init 256 Char.chr,
      "40aff2e9d2d8922e47afd4648e6967497158785fbd1da870e7110266bf944880" );
  ]

let hmac_vectors =
  [
    ( "RFC 4231 case 1",
      String.make 20 '\x0b',
      "Hi There",
      "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7" );
    ( "RFC 4231 case 2",
      "Jefe",
      "what do ya want for nothing?",
      "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843" );
    ( "RFC 4231 case 3",
      String.make 20 '\xaa',
      String.make 50 '\xdd',
      "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe" );
    ( "RFC 4231 case 6, a key of 131 bytes",
      String.make 131 '\xaa',
      "Test Using Larger Than Block-Size Key - Hash Key First",
      "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54" );
    ( "a key of 64 bytes",
      String.make 64 'k',
      "body",
      "2e213d30b446410b3c21ed0982394dd2add15ccc4da5abab1cac32e7fd6eb01f" );
    ( "an empty key",
      "",
      "body",
      "7ec3619ea7f921721b6d8bec83ea2d0c6d557e0b164daf577e62c8cc88ed74ae" );
  ]

let () =
  print_endline "sha256:";
  List.iter
    (fun (name, s, hex) ->
      let d = Openapi_runtime.Sha256.digest s in
      Printf.printf "  %s: %s\n" name
        (if String.length d = 32 && Openapi_runtime.Sha256.to_hex d = hex then
           "ok"
         else "WRONG " ^ Openapi_runtime.Sha256.to_hex d))
    sha256_vectors;
  List.iter
    (fun (name, key, s, hex) ->
      let d = Openapi_runtime.Sha256.hmac ~key s in
      Printf.printf "  hmac, %s: %s\n" name
        (if Openapi_runtime.Sha256.to_hex d = hex then "ok"
         else "WRONG " ^ Openapi_runtime.Sha256.to_hex d))
    hmac_vectors;
  List.iter
    (fun (a, b) ->
      Printf.printf "  equal %S %S: %b\n" a b (Openapi_runtime.Sha256.equal a b))
    [ ("abc", "abc"); ("abc", "abd"); ("abc", "xbc"); ("abc", "ab"); ("", "") ]

(* Standard Webhooks: Svix's test vector, then deliveries checked. *)
let () =
  let module W = Openapi_runtime.Standard_webhooks in
  print_endline "standard webhooks:";
  Printf.printf "  Svix's vector: %b\n"
    (W.sign ~secret:"whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
       ~id:"msg_p5jXN8AQM9LWM0D4loKWxJek" ~timestamp:1614265330.
       {|{"test": 2432232314}|}
    = "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=");
  let secret = "whsec_C2FVsBQIhrscChlQIMV+b5sSYspob7oD" in
  let now = 1_700_000_000. in
  let body = {|{"type":"email.sent"}|} in
  let headers ?(prefix = "webhook-") ?(secret = secret) ?(id = "msg_1") body =
    [
      (prefix ^ "id", id);
      (prefix ^ "timestamp", "1700000000");
      ( prefix ^ "signature",
        "v1,bm90IHRoaXMgb25l " ^ W.sign ~secret ~id:"msg_1" ~timestamp:now body
      );
    ]
  in
  let show name ?previous_secret ?(secret = secret) ?(now = now) headers body =
    Printf.printf "  %s: %s\n" name
      (match W.verify ?previous_secret ~now ~secret ~headers body with
      | Ok (id, t) -> Printf.sprintf "ok %s %.0f" id t
      | Error e -> Format.asprintf "%a" W.pp_error e)
  in
  show "signed" (headers body) body;
  show "Svix's names" (headers ~prefix:"Svix-" body) body;
  show "with the previous secret" ~secret:"whsec_bmV3IHNlY3JldA=="
    ~previous_secret:secret (headers body) body;
  show "another body" (headers body) {|{"type":"email.bounced"}|};
  show "another id" (headers ~id:"msg_2" body) body;
  show "another secret" (headers ~secret:"whsec_d3Jvbmc=" body) body;
  show "late" ~now:(now +. 600.) (headers body) body;
  show "early" ~now:(now -. 600.) (headers body) body;
  show "no signature"
    (List.filter (fun (k, _) -> k <> "webhook-signature") (headers body))
    body;
  show "not a secret" ~secret:"whsec_!" (headers body) body
