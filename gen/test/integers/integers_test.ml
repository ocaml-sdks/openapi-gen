(* int64, uint32 and unix-time in generated code (spec.json): decoding
   (values an OCaml int does not hold with js_of_ocaml or wasm_of_ocaml),
   encoding, parameters and forms. *)
module N = Gen_test_integers.Networks

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let u = R.Uint32.to_string
let opt f = function Some v -> f v | None -> "-"
let ts = R.date_time_to_string

let () =
  print_endline "decoding:";
  List.iter
    (fun s ->
      match R.decode_json N.Network.jsont s with
      | Ok n ->
          Printf.printf
            "  id %Ld, asn %s, created %s, updated %s, peers [%s], bytes {%s}, \
             port %s, count %s, big %s\n"
            n.id (u n.asn) (opt ts n.created) (opt ts n.updated)
            (String.concat "; " (List.map u (Option.value ~default:[] n.peers)))
            (String.concat "; "
               (List.map
                  (fun (k, v) -> k ^ "=" ^ Int64.to_string v)
                  (R.String_map.bindings
                     (Option.value ~default:R.String_map.empty n.bytes))))
            (opt string_of_int n.port)
            (opt string_of_int n.count)
            (opt Int64.to_string n.big);
          Printf.printf "    encoded: %s\n"
            (Result.get_ok (Jsont_bytesrw.encode_string N.Network.jsont n))
      | Error e -> Printf.printf "  error: %s\n" e)
    [
      {|{"id":5000000000,"asn":4200000000,"created":1733136940,"updated":null,"peers":[13335,4294967295],
         "bytes":{"in":"9223372036854775807","out":3000000000},"port":443,"count":2,"big":4294967295}|};
      {|{"id":"123","asn":"64512","created":"","updated":1733136941}|};
      {|{"id":null,"asn":null}|};
      {|{"id":1,"asn":4294967296,"created":0}|};
      {|{"id":1,"asn":1,"created":"yesterday"}|};
    ];
  print_endline "requests:";
  let show_req op =
    let r =
      R.to_http ~base_url:"https://ints.example/v1" ~auth:(R.Headers []) op
    in
    Printf.printf "  %s %s\n" r.meth r.url;
    List.iter
      (fun (k, v) -> if k <> "User-Agent" then Printf.printf "  %s: %s\n" k v)
      r.headers;
    Option.iter (Printf.printf "  | %s\n") r.body
  in
  let asn = R.Uint32.of_int64_exn 4_200_000_000L in
  let t = Result.get_ok (R.date_time_of_string "2024-12-02T10:55:40.9Z") in
  show_req
    (N.get ~asn ~since:t ~after:9_007_199_254_740_993L
       ~x_request_size:(R.Uint32.of_int64_exn 4_294_967_295L)
       ());
  show_req
    (N.update ~asn
       ~body:(N.Update_body.make ~asn ~expires:t ~quota:5_000_000_000L ())
       ())

(* With --int64: port (int32) and count (no format) are int64s. *)
let () =
  let module N = Gen_test_integers.Networks64 in
  print_endline "with --int64:";
  match
    R.decode_json N.Network.jsont
      {|{"id":1,"asn":1,"port":443,"count":3000000000,"big":4294967295}|}
  with
  | Ok { port; count; big; _ } ->
      let show = function
        | Some (v : int64) -> Int64.to_string v
        | None -> "-"
      in
      Printf.printf "  port %s, count %s, big %s\n" (show port) (show count)
        (show big)
  | Error e -> Printf.printf "  error: %s\n" e
