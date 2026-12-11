(* SHA-256 (FIPS 180-4) and HMAC-SHA256 (RFC 2104), in OCaml, with
   [Int32] for words, since an [int] has 31 bits in wasm_of_ocaml and 32 in
   js_of_ocaml. Not digestif, whose implementation a library cannot choose
   without choosing it for the whole program. *)
let k =
  [|
    0x428a2f98l;
    0x71374491l;
    0xb5c0fbcfl;
    0xe9b5dba5l;
    0x3956c25bl;
    0x59f111f1l;
    0x923f82a4l;
    0xab1c5ed5l;
    0xd807aa98l;
    0x12835b01l;
    0x243185bel;
    0x550c7dc3l;
    0x72be5d74l;
    0x80deb1fel;
    0x9bdc06a7l;
    0xc19bf174l;
    0xe49b69c1l;
    0xefbe4786l;
    0x0fc19dc6l;
    0x240ca1ccl;
    0x2de92c6fl;
    0x4a7484aal;
    0x5cb0a9dcl;
    0x76f988dal;
    0x983e5152l;
    0xa831c66dl;
    0xb00327c8l;
    0xbf597fc7l;
    0xc6e00bf3l;
    0xd5a79147l;
    0x06ca6351l;
    0x14292967l;
    0x27b70a85l;
    0x2e1b2138l;
    0x4d2c6dfcl;
    0x53380d13l;
    0x650a7354l;
    0x766a0abbl;
    0x81c2c92el;
    0x92722c85l;
    0xa2bfe8a1l;
    0xa81a664bl;
    0xc24b8b70l;
    0xc76c51a3l;
    0xd192e819l;
    0xd6990624l;
    0xf40e3585l;
    0x106aa070l;
    0x19a4c116l;
    0x1e376c08l;
    0x2748774cl;
    0x34b0bcb5l;
    0x391c0cb3l;
    0x4ed8aa4al;
    0x5b9cca4fl;
    0x682e6ff3l;
    0x748f82eel;
    0x78a5636fl;
    0x84c87814l;
    0x8cc70208l;
    0x90befffal;
    0xa4506cebl;
    0xbef9a3f7l;
    0xc67178f2l;
  |]

let digest s =
  let open Int32 in
  let rotr x n = logor (shift_right_logical x n) (shift_left x (32 - n)) in
  let n = String.length s in
  (* The message, 0x80, zeros, and its length in bits on 8 bytes: a
     multiple of 64 bytes. *)
  let padded = (((n + 8) / 64) + 1) * 64 in
  let m = Bytes.make padded '\000' in
  Bytes.blit_string s 0 m 0 n;
  Bytes.set m n '\x80';
  Bytes.set_int64_be m (padded - 8) (Int64.mul (Int64.of_int n) 8L);
  let h =
    [|
      0x6a09e667l;
      0xbb67ae85l;
      0x3c6ef372l;
      0xa54ff53al;
      0x510e527fl;
      0x9b05688cl;
      0x1f83d9abl;
      0x5be0cd19l;
    |]
  in
  let w = Array.make 64 0l in
  for block = 0 to (padded / 64) - 1 do
    for t = 0 to 15 do
      w.(t) <- Bytes.get_int32_be m ((block * 64) + (4 * t))
    done;
    for t = 16 to 63 do
      let x = w.(t - 15) and y = w.(t - 2) in
      let s0 =
        logxor (logxor (rotr x 7) (rotr x 18)) (shift_right_logical x 3)
      in
      let s1 =
        logxor (logxor (rotr y 17) (rotr y 19)) (shift_right_logical y 10)
      in
      w.(t) <- add (add w.(t - 16) s0) (add w.(t - 7) s1)
    done;
    let a = ref h.(0) and b = ref h.(1) and c = ref h.(2) and d = ref h.(3) in
    let e = ref h.(4) and f = ref h.(5) and g = ref h.(6) and hh = ref h.(7) in
    for t = 0 to 63 do
      let s1 = logxor (logxor (rotr !e 6) (rotr !e 11)) (rotr !e 25) in
      let ch = logxor (logand !e !f) (logand (lognot !e) !g) in
      let t1 = add (add (add !hh s1) (add ch k.(t))) w.(t) in
      let s0 = logxor (logxor (rotr !a 2) (rotr !a 13)) (rotr !a 22) in
      let maj = logxor (logxor (logand !a !b) (logand !a !c)) (logand !b !c) in
      let t2 = add s0 maj in
      hh := !g;
      g := !f;
      f := !e;
      e := add !d t1;
      d := !c;
      c := !b;
      b := !a;
      a := add t1 t2
    done;
    List.iteri
      (fun i v -> h.(i) <- add h.(i) v)
      [ !a; !b; !c; !d; !e; !f; !g; !hh ]
  done;
  let out = Bytes.create 32 in
  Array.iteri (fun i v -> Bytes.set_int32_be out (4 * i) v) h;
  Bytes.unsafe_to_string out

let block = 64

let hmac ~key s =
  let key = if String.length key > block then digest key else key in
  let pad c =
    String.init block (fun i ->
        Char.chr
          (Char.code c
          lxor if i < String.length key then Char.code key.[i] else 0))
  in
  digest (pad '\x5c' ^ digest (pad '\x36' ^ s))

let to_hex s =
  let hex = "0123456789abcdef" in
  String.init
    (2 * String.length s)
    (fun i ->
      let c = Char.code s.[i / 2] in
      hex.[if i land 1 = 0 then c lsr 4 else c land 15])

(* The same time whatever the first difference: every byte is compared. *)
let equal a b =
  String.length a = String.length b
  &&
  let d = ref 0 in
  String.iteri (fun i c -> d := !d lor (Char.code c lxor Char.code b.[i])) a;
  !d = 0
