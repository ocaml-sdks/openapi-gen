(* The generated code of spec.json: a nullable response (a $ref with null,
   OpenAPI 3.1), components named with RFC 6901 and percent escapes, an
   x-zero-default member, and a form with named fields. *)
module P = Gen_test_review.Pets

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let () =
  let get s =
    match R.of_http (P.get ~id:"1" ()) ~status:200 s with
    | Ok (Some p) -> Printf.printf "get %s: %s\n" s p.name
    | Ok None -> Printf.printf "get %s: None\n" s
    | Error e -> Format.printf "get %s: %a@." s R.pp_error e
  in
  get {|{"name":"Rex"}|};
  get "null";
  let owner =
    {
      (P.Owner_record.make ~count:0 ~pct:(P.Pct_name.make ~x:1 ()) ()) with
      pet = Some None;
    }
  in
  Printf.printf "owner: %s\n"
    (Result.get_ok (Jsont_bytesrw.encode_string P.Owner_record.jsont owner));
  (match
     R.decode_json P.Owner_record.jsont
       {|{"count":null,"pets":[null,{"name":"Fido"}]}|}
   with
  | Ok o ->
      Printf.printf "decoded: count %d, pets [%s]\n" o.count
        (String.concat "; "
           (List.map
              (function Some (p : P.Pet.t) -> p.name | None -> "null")
              (Option.value ~default:[] o.pets)))
  | Error e -> print_endline e);
  let r =
    R.to_http ~base_url:"https://x" ~auth:(R.Headers [])
      (P.tag ~id:"1"
         ~body:(P.Tag_body.make ~note:"n" ~files:[ ("a", "1"); ("b", "2") ] ())
         ())
  in
  Printf.printf "tag: %s\n" (Option.value ~default:"" r.body)
