(* The module generated from spec31.json (OpenAPI 3.1): types, and a value
   decoded and encoded back. *)
module M = Gen_test_m31.M31

let () =
  let s =
    {|{"names":["a",null],"labels":{"x":"1","y":null},"maybe":null,"const":"fixed","settings":{"mode":"m"}}|}
  in
  match Openapi_runtime.decode_json M.Thing.jsont s with
  | Error e -> print_endline ("decode error: " ^ e)
  | Ok (t : M.Thing.t) ->
      Printf.printf "names: %s\n"
        (String.concat ", "
           (List.map (function Some n -> n | None -> "null") t.names));
      Printf.printf "labels: %s\n"
        (String.concat ", "
           (List.map
              (fun (k, v) -> k ^ "=" ^ Option.value ~default:"null" v)
              (Openapi_runtime.String_map.bindings t.labels)));
      Printf.printf "maybe: %s\n"
        (match t.maybe with Some n -> string_of_int n | None -> "null");
      Printf.printf "back: %s\n"
        (Result.get_ok (Jsont_bytesrw.encode_string M.Thing.jsont t))

(* Lists paginated by the Link header: the body is the list, or an object
   holding it (with its total count). *)
let () =
  let show name op body =
    let headers =
      [ ("Link", {|<https://x/v1/things/all?per_page=1&page=2>; rel="next"|}) ]
    in
    match Openapi_runner.of_http ~headers op ~status:200 body with
    | Error e -> Format.printf "%s: %a@." name Openapi_runner.pp_error e
    | Ok (p : M.Thing.t Openapi_runtime.page) ->
        Printf.printf "%s: %d item(s), total %s, next %s\n" name
          (List.length p.items)
          (match p.info with
          | Some { total_count = Some n; _ } -> string_of_int n
          | _ -> "-")
          (match Openapi_runtime.next_page op p with
          | Some op ->
              String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op.query)
          | None -> "-")
  in
  let thing = {|{"names":[],"labels":{},"maybe":null,"const":"fixed"}|} in
  show "all" (M.all ~per_page:1 ()) ("[" ^ thing ^ "]");
  show "runs" (M.runs ~per_page:1 ())
    ({|{"total_count":3,"runs":[|} ^ thing ^ "]}")

(* Api: the server's URL with its variable's default; the credentials of
   the security schemes (a bearer token, an API key in a header; not one
   in the query). *)
let () =
  let module A = Gen_test_m31.Api in
  Printf.printf "Api: %s\n" (Option.value A.base_url ~default:"-");
  List.iter
    (fun vars ->
      let c = A.config_from_env ~getenv:(fun v -> List.assoc_opt v vars) () in
      Printf.printf "%s: %s\n"
        (String.concat ", " (List.map fst vars))
        (match c.auth with
        | Openapi_runner.Token t -> "Token " ^ t
        | Openapi_runner.Headers h ->
            "Headers "
            ^ String.concat ", " (List.map (fun (k, v) -> k ^ "=" ^ v) h)))
    [
      [ ("THINGS_TOKEN", "t") ];
      [ ("THINGS_API_KEY", "k") ];
      [ ("THINGS_TOKEN", "t"); ("THINGS_API_KEY", "k") ];
    ];
  match A.config_from_env ~getenv:(fun _ -> None) () with
  | _ -> print_endline "none: accepted?"
  | exception Failure m -> print_endline m

(* Alternatives between lists of objects: a list of alternatives, each item
   told apart by its members (as GitHub's stargazers). *)
let () =
  let op = M.stars ~per_page:2 () in
  List.iter
    (fun body ->
      match Openapi_runner.of_http op ~status:200 body with
      | Error e -> Format.printf "stars: %a@." Openapi_runner.pp_error e
      | Ok p ->
          Printf.printf "stars: %s\n"
            (String.concat ", "
               (List.map
                  (function
                    | M.Stars_item.User (u : M.User.t) -> "user " ^ u.login
                    | Star (s : M.Star.t) -> "star " ^ s.starred_at
                    | Other _ -> "other")
                  p.items)))
    [
      {|[{"login":"a","id":1},{"login":"b"}]|};
      {|[{"starred_at":"2020-01-01","user":{"login":"c"}}]|};
    ]

(* Request bodies without a schema: an optional one is left out, a required
   one is any JSON. *)
let () =
  let peek = M.peek () and poke = M.poke ~body:(Jsont.Json.object' []) () in
  Printf.printf "peek: body %b; poke: body %b\n" (peek.body <> None)
    (poke.body <> None)

(* Stripe's shapes: names from the method and the path (operationIds such
   as GetChargesCharge), deepObject query parameters and form fields, an
   optional form without fields (no body), and pages whose cursor is the
   last item's id. *)
module C = Gen_test_m31.Charges

let () =
  let show (op : _ Openapi_runtime.op) =
    Printf.printf "%s %s?%s%s\n"
      (match op.meth with `GET -> "GET" | `POST -> "POST" | _ -> "?")
      op.path
      (String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) op.query))
      (match op.body with
      | Some (Openapi_runtime.Form_body f) ->
          " form: " ^ String.concat "&" (List.map (fun (k, v) -> k ^ "=" ^ v) f)
      | Some _ -> " (another body)"
      | None -> "")
  in
  show
    (C.list ~created:(C.List_created.Int 5) ~expand:[ "customer"; "invoice" ]
       ~limit:2 ());
  show
    (C.list
       ~created:
         (C.List_created.With_gt (C.List_created_with_gt.make ~gt:1 ~lte:9 ()))
       ());
  show
    (C.create
       ~body:
         (C.Create_body.make ~amount:100
            ~metadata:(Openapi_runtime.String_map.singleton "order" "42")
            ~shipping:
              (C.Create_body_shipping.make
                 ~address:(C.Create_body_shipping_address.make ~city:"Paris" ())
                 ~lines:[ "a"; "b" ] ())
            ())
       ());
  show (C.get ~charge:"ch_1" ());
  show (C.update ~charge:"ch_1" ());
  show (C.capture ~charge:"ch_1" ());
  show (C.list_refunds ~charge:"ch_1" ());
  show (C.create_refund ~charge:"ch_1" ());
  let op = C.list ~limit:2 () in
  match
    Openapi_runner.of_http op ~status:200
      {|{"object":"list","data":[{"id":"ch_1"},{"id":"ch_2"}],"has_more":true}|}
  with
  | Error e -> Format.printf "page: %a@." Openapi_runner.pp_error e
  | Ok p -> (
      match Openapi_runtime.next_page op p with
      | Some op' -> show op'
      | None -> print_endline "last page?!")
