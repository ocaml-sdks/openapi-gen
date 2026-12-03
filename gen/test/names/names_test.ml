(* The generated code of spec.json (the stripe profile): enums with the
   value "", a deleted customer, a nullable member that is a union of one
   type (that type), and form bodies. *)
module C = Gen_test_names.Customers
module R = Openapi_runtime

let () =
  let customer s =
    match R.decode_json C.Customer.jsont s with
    | Ok c ->
        Printf.printf "customer %s: tax_exempt %s, level %s\n" c.id
          (match c.tax_exempt with Some C.Customer_tax_exempt.Empty -> "Empty" | Some v -> C.Customer_tax_exempt.to_string v | None -> "-")
          (match c.level with
          | Some C.Customer_level.Empty -> "Empty"
          | Some C.Customer_level.Empty_2 -> "Empty_2"
          | Some v -> C.Customer_level.to_string v
          | None -> "-")
    | Error e -> print_endline e
  in
  customer {|{"id":"cus_1","object":"customer","tax_exempt":"","level":""}|};
  customer {|{"id":"cus_2","object":"customer","tax_exempt":"exempt","level":"empty"}|};
  Printf.printf "Empty: %S, Empty_2: %S\n" (C.Customer_level.to_string Empty) (C.Customer_level.to_string Empty_2);
  let form b = print_endline (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) (C.Update_body.to_form b))) in
  form (C.Update_body.make ~tax_exempt:Empty ());
  form (C.Update_body.make ~tax_exempt:Exempt ())

let () =
  let get s =
    match R.of_http (C.get ~customer:"cus_1" ()) ~status:200 s with
    | Ok (C.Get_response.Customer c) -> Printf.printf "get: customer %s\n" c.id
    | Ok (Deleted_customer c) -> Printf.printf "get: deleted customer %s (%b)\n" c.id c.deleted
    | Ok (Other _) -> print_endline "get: other"
    | Error e -> Format.printf "get: %a@." R.pp_error e
  in
  get {|{"id":"cus_1","object":"customer"}|};
  get {|{"id":"cus_1","object":"customer","deleted":true}|}

let () =
  let address s =
    match R.decode_json C.Customer.jsont s with
    | Ok { address = Some (a : C.Address.t); _ } -> Printf.printf "address: %s\n" (Option.value ~default:"-" a.city)
    | Ok { address = None; _ } -> print_endline "address: none"
    | Error e -> print_endline e
  in
  address {|{"id":"cus_1","object":"customer","address":{"city":"Paris","country":null}}|};
  address {|{"id":"cus_1","object":"customer","address":null}|}
