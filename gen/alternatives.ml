(** Alternatives between lists of objects ([anyOf]/[oneOf] whose branches are
   all arrays of objects, as GitHub's stargazers: users, or users with the
   date they starred) become a list of the alternatives between the
   objects. Decoding then tells each item apart by its members; a list of
   one alternative or the other would be decoded as the first, since
   absent required members decode to their zero value. Lists of other
   kinds (numbers, lists) are left as they are: decoding tells them apart
   by kind. Data (examples, defaults, enums, x-* extensions) is left as it
   is. *)

type json = Yojson.Safe.t

let data =
  [
    "default";
    "example";
    "examples";
    "enum";
    "const";
    "discriminator";
    "externalDocs";
    "xml";
  ]

let lists (spec : json) : json =
  (* A $ref, with annotations next to it or not; its segments unescaped
     (RFC 6901, percent-encoding: Normalise.pointer_segment). *)
  let rec deref (j : json) depth =
    match j with
    | `Assoc kv when depth < 20 -> (
        match List.assoc_opt "$ref" kv with
        | Some (`String r) when String.starts_with ~prefix:"#/" r ->
            let rec find (j : json) = function
              | [] -> Some j
              | k :: rest -> (
                  match j with
                  | `Assoc l ->
                      Option.bind (List.assoc_opt k l) (fun j -> find j rest)
                  | _ -> None)
            in
            Option.fold ~none:j
              ~some:(fun j -> deref j (depth + 1))
              (find spec
                 (List.map Normalise.pointer_segment
                    (List.tl (String.split_on_char '/' r))))
        | _ -> j)
    | j -> j
  in
  let member k = function `Assoc l -> List.assoc_opt k l | _ -> None in
  let is_object j =
    match deref j 0 with
    | `Assoc l ->
        List.mem_assoc "properties" l
        || List.mem_assoc "allOf" l
        || List.assoc_opt "type" l = Some (`String "object")
    | _ -> false
  in
  let items_of b =
    match deref b 0 with
    | `Assoc _ as b when member "type" b = Some (`String "array") -> (
        match member "items" b with
        | Some i when is_object i -> Some i
        | _ -> None)
    | _ -> None
  in
  let rec walk (j : json) : json =
    match j with
    | `List l -> `List (List.map walk l)
    | `Assoc kv ->
        let kv =
          List.map
            (fun (k, v) ->
              if List.mem k data || String.starts_with ~prefix:"x-" k then (k, v)
              else (k, walk v))
            kv
        in
        let rewrite key kv =
          match List.assoc_opt key kv with
          | Some (`List (_ :: _ :: _ as branches)) ->
              let items = List.map items_of branches in
              if List.for_all Option.is_some items then
                let rest =
                  List.filter (fun (k, _) -> k <> key && k <> "type") kv
                in
                Some
                  (rest
                  @ [
                      ("type", `String "array");
                      ( "items",
                        `Assoc [ (key, `List (List.map Option.get items)) ] );
                    ])
              else None
          | _ -> None
        in
        let kv =
          match rewrite "anyOf" kv with
          | Some kv -> kv
          | None -> (
              match rewrite "oneOf" kv with Some kv -> kv | None -> kv)
        in
        `Assoc kv
    | j -> j
  in
  walk spec
