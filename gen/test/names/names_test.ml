(* The generated code of spec.json (the stripe profile): enums with the
   value "", a deleted customer, a nullable member that is a union of one
   type (that type), and form bodies whose members may be "" (to unset
   them: the constant constructor Empty). *)
module C = Gen_test_names.Customers

module R = struct
  include Openapi_runtime
  include Openapi_runner
end

let () =
  let customer s =
    match R.decode_json C.Customer.jsont s with
    | Ok c ->
        Printf.printf "customer %s: tax_exempt %s, level %s\n" c.id
          (match c.tax_exempt with
          | Some C.Customer_tax_exempt.Empty -> "Empty"
          | Some v -> C.Customer_tax_exempt.to_string v
          | None -> "-")
          (match c.level with
          | Some C.Customer_level.Empty -> "Empty"
          | Some C.Customer_level.Empty_2 -> "Empty_2"
          | Some v -> C.Customer_level.to_string v
          | None -> "-")
    | Error e -> print_endline e
  in
  customer {|{"id":"cus_1","object":"customer","tax_exempt":"","level":""}|};
  customer
    {|{"id":"cus_2","object":"customer","tax_exempt":"exempt","level":"empty"}|};
  Printf.printf "Empty: %S, Empty_2: %S\n"
    (C.Customer_level.to_string Empty)
    (C.Customer_level.to_string Empty_2);
  let form b =
    print_endline
      (String.concat "&"
         (List.map (fun (k, v) -> k ^ "=" ^ v) (C.Update_body.to_form b)))
  in
  form (C.Update_body.make ~tax_exempt:Empty ());
  form (C.Update_body.make ~tax_exempt:Exempt ())

let () =
  let get s =
    match R.of_http (C.get ~customer:"cus_1" ()) ~status:200 s with
    | Ok (C.Get_response.Customer c) -> Printf.printf "get: customer %s\n" c.id
    | Ok (Deleted_customer c) ->
        Printf.printf "get: deleted customer %s (%b)\n" c.id c.deleted
    | Ok (Other _) -> print_endline "get: other"
    | Error e -> Format.printf "get: %a@." R.pp_error e
  in
  get {|{"id":"cus_1","object":"customer"}|};
  get {|{"id":"cus_1","object":"customer","deleted":true}|}

let () =
  let address s =
    match R.decode_json C.Customer.jsont s with
    | Ok { address = Some (a : C.Address.t); _ } ->
        Printf.printf "address: %s\n" (Option.value ~default:"-" a.city)
    | Ok { address = None; _ } -> print_endline "address: none"
    | Error e -> print_endline e
  in
  address
    {|{"id":"cus_1","object":"customer","address":{"city":"Paris","country":null}}|};
  address {|{"id":"cus_1","object":"customer","address":null}|}

let () =
  let form b =
    print_endline
      (String.concat "&"
         (List.map (fun (k, v) -> k ^ "=" ^ v) (C.Update_body.to_form b)))
  in
  form (C.Update_body.make ~metadata:Empty ~address:Empty ~tags:Empty ());
  form
    (C.Update_body.make
       ~metadata:(Map (R.String_map.singleton "a" "1"))
       ~address:
         (Optional_fields_address
            (C.Update_body_address_optional_fields_address.make ~city:"Paris" ()))
       ~tags:(List [ "x"; "y" ])
       ());
  let metadata s =
    match R.decode_json C.Update_body_metadata.jsont s with
    | Ok Empty -> Printf.printf "%s: Empty\n" s
    | Ok (Map _) -> Printf.printf "%s: Map\n" s
    | Ok (Other _) -> Printf.printf "%s: Other\n" s
    | Error e -> print_endline e
  in
  metadata {|""|};
  metadata {|"x"|};
  metadata {|{"a":"1"}|};
  print_endline
    (Result.get_ok
       (Jsont_bytesrw.encode_string C.Update_body_metadata.jsont Empty))

let () =
  let card = {|{"id":"card_1","object":"card","last4":"4242"}|} in
  match
    R.decode_json C.Customer.jsont
      (Printf.sprintf
         {|{"id":"cus_1","object":"customer","default_card":%s,"source":%s}|}
         card card)
  with
  | Ok
      {
        default_card = Some (c : C.Card.t);
        source = Some (Card { id; _ } as source);
        _;
      } ->
      Printf.printf "default card: %s (%s), source: card %s (%s)\n" c.id
        c.object_ id
        (C.Payment_source.id source)
  | Ok _ -> print_endline "default card, source: ?"
  | Error e -> print_endline e
