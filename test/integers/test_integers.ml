(* Openapi_runtime's integers (int64, Uint32, unix_time), run natively and
   under node with js_of_ocaml (32-bit ints; wasm_of_ocaml, 31-bit, by
   hand): the output must be the same. *)
module R = Openapi_runtime

let one_line s = String.map (function '\n' -> ' ' | c -> c) s

let show name t to_string inputs =
  Printf.printf "%s:\n" name;
  List.iter
    (fun s ->
      match R.decode_json t s with
      | Ok v ->
          Printf.printf "  %-24s -> %s, encoded %s\n" s (to_string v)
            (Result.get_ok (Jsont_bytesrw.encode_string t v))
      | Error e -> Printf.printf "  %-24s -> error: %s\n" s (one_line e))
    inputs

let () =
  show "int64" R.int64 Int64.to_string
    [
      "0";
      "-3";
      "1.9";
      "2147483648";
      "4294967296";
      "9007199254740991";
      "9007199254740993";
      {|"9223372036854775807"|};
      {|"-9223372036854775808"|};
      {|"9223372036854775808"|};
      {|"0x10"|};
      {|"1_000"|};
      {|""|};
      "1e30";
      "true";
    ];
  show "uint32" R.Uint32.jsont R.Uint32.to_string
    [
      "0";
      "1073741824";
      "2147483648";
      "4294967295";
      "4294967296";
      "-1";
      {|"4294967295"|};
      {|"12a"|};
      "null";
    ];
  print_endline "Uint32 functions:";
  let opt = function Some v -> R.Uint32.to_string v | None -> "None" in
  Printf.printf
    "  of_int64 4294967295 = %s, of_int64 4294967296 = %s, of_int (-1) = %s, \
     of_int 1000000000 = %s\n"
    (opt (R.Uint32.of_int64 4294967295L))
    (opt (R.Uint32.of_int64 4294967296L))
    (opt (R.Uint32.of_int (-1)))
    (opt (R.Uint32.of_int 1_000_000_000));
  Printf.printf
    "  of_string \"3000000000\" = %s, of_string \"+1\" = %s, of_string \"0x1\" \
     = %s\n"
    (opt (R.Uint32.of_string "3000000000"))
    (opt (R.Uint32.of_string "+1"))
    (opt (R.Uint32.of_string "0x1"));
  let a = R.Uint32.of_int64_exn 3_000_000_000L in
  Printf.printf "  (x :> int64) = %Ld, compare zero = %d, equal = %b, pp = %s\n"
    (a :> int64)
    (R.Uint32.compare R.Uint32.zero a)
    (R.Uint32.equal a a)
    (Format.asprintf "%a" R.Uint32.pp a);
  (match R.Uint32.of_int64_exn (-1L) with
  | _ -> ()
  | exception Invalid_argument m -> Printf.printf "  of_int64_exn (-1): %s\n" m);
  show "unix_time" R.unix_time R.date_time_to_string
    [
      "0";
      "1733136940";
      "1733136940.5";
      {|"1733136940"|};
      "-86401";
      "4102444800";
      "253402300799";
      "1e20";
      {|"soon"|};
    ];
  Printf.printf "  to_string: %s; of_string \"1733136940\": %s\n"
    (R.unix_time_to_string
       (Result.get_ok (R.date_time_of_string "2024-12-02T10:55:40.9Z")))
    (match R.unix_time_of_string "1733136940" with
    | Ok t -> R.date_time_to_string t
    | Error e -> e);
  print_endline "optional unix_time member:";
  let codec =
    Jsont.Object.map Fun.id
    |> Jsont.Object.mem "at" (R.optional R.unix_time) ~dec_absent:None
         ~enc_omit:Option.is_none ~enc:Fun.id
    |> Jsont.Object.finish
  in
  List.iter
    (fun s ->
      match R.decode_json codec s with
      | Ok v ->
          Printf.printf "  %-16s -> %s, encoded %s\n" s
            (match v with Some t -> R.date_time_to_string t | None -> "None")
            (Result.get_ok (Jsont_bytesrw.encode_string codec v))
      | Error e -> Printf.printf "  %-16s -> error: %s\n" s (one_line e))
    [
      {|{}|};
      {|{"at":null}|};
      {|{"at":""}|};
      {|{"at":1733136940}|};
      {|{"at":"x"}|};
    ]
