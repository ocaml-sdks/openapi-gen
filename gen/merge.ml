(* Several specifications made one: see merge.mli. *)

type json = Yojson.Safe.t

let member k = function `Assoc kv -> List.assoc_opt k kv | _ -> None
let assoc = function `Assoc kv -> kv | _ -> []

let methods =
  [ "get"; "put"; "post"; "delete"; "options"; "head"; "patch"; "trace" ]

(* Structural equality, whatever the order of an object's members. *)
let rec same (a : json) (b : json) =
  match (a, b) with
  | `Assoc x, `Assoc y ->
      List.length x = List.length y
      && List.for_all
           (fun (k, v) ->
             match List.assoc_opt k y with Some w -> same v w | None -> false)
           x
  | `List x, `List y -> List.length x = List.length y && List.for_all2 same x y
  | `Int x, `Float y | `Float y, `Int x -> Float.of_int x = y
  | _ -> a = b

(* "3.1" of "3.1.0". *)
let minor v =
  match String.split_on_char '.' v with a :: b :: _ -> a ^ "." ^ b | _ -> v

let conflict ~resolve ~section ~name (first_spec, first) (spec, def) =
  match resolve ~section ~name first def with
  | Some v -> v
  | None ->
      failwith
        (Printf.sprintf
           "Merge: %s is defined differently in %s and in %s, and nothing \
            resolves it"
           (match section with
           | "paths" -> name
           | "webhooks" -> "webhooks/" ^ name
           | _ -> "components/" ^ section ^ "/" ^ name)
           first_spec spec)

(* The members of named definitions ([kept], with the specification that
   gave each) with those of [spec] added. *)
let union ~resolve ~section ~name_of kept (spec, members) =
  List.fold_left
    (fun kept (name, def) ->
      match List.assoc_opt name kept with
      | None -> kept @ [ (name, (spec, def)) ]
      | Some (_, d) when same d def -> kept
      | Some (first_spec, d) ->
          let v =
            conflict ~resolve ~section ~name:(name_of name) (first_spec, d)
              (spec, def)
          in
          List.map
            (fun (n, x) -> if n = name then (n, (first_spec, v)) else (n, x))
            kept)
    kept members

(* The operations of [spec], with its servers and security when they are
   not those of the first specification ([first]). *)
let localise ~first spec =
  let differs k =
    match (member k first, member k spec) with
    | None, None -> None
    | Some a, Some b when same a b -> None
    | _, Some b -> Some b
    | Some _, None -> Some (if k = "security" then `List [] else `Null)
  in
  let servers = differs "servers" and security = differs "security" in
  let servers = match servers with Some `Null -> None | s -> s in
  let add k v kv =
    match v with
    | Some v when not (List.mem_assoc k kv) -> kv @ [ (k, v) ]
    | _ -> kv
  in
  List.map
    (fun (path, item) ->
      let item_kv = assoc item in
      let servers =
        if List.mem_assoc "servers" item_kv then None else servers
      in
      ( path,
        `Assoc
          (List.map
             (fun (k, v) ->
               if List.mem k methods then
                 ( k,
                   `Assoc
                     (assoc v |> add "servers" servers
                    |> add "security" security) )
               else (k, v))
             item_kv) ))
    (assoc (Option.value (member "paths" spec) ~default:(`Assoc [])))

let specs ?(resolve = fun ~section:_ ~name:_ _ _ -> None) l =
  match l with
  | [] -> invalid_arg "Merge.specs: no specification"
  | (first_name, first) :: _ ->
      let version s =
        match member "openapi" s with Some (`String v) -> minor v | _ -> ""
      in
      List.iter
        (fun (name, s) ->
          if version s <> version first then
            failwith
              (Printf.sprintf
                 "Merge: %s is OpenAPI %s, and %s is OpenAPI %s, which cannot \
                  be merged"
                 first_name (version first) name (version s)))
        l;
      (* Paths: each member of a path item, by path; an operation by its
         method. *)
      let paths =
        List.fold_left
          (fun kept (spec, s) ->
            List.fold_left
              (fun kept (path, item) ->
                let members = assoc item in
                let before =
                  Option.value (List.assoc_opt path kept) ~default:[]
                in
                let after =
                  union ~resolve ~section:"paths"
                    ~name_of:(fun k ->
                      if List.mem k methods then
                        String.uppercase_ascii k ^ " " ^ path
                      else path ^ " " ^ k)
                    before (spec, members)
                in
                if List.mem_assoc path kept then
                  List.map
                    (fun (p, x) -> if p = path then (p, after) else (p, x))
                    kept
                else kept @ [ (path, after) ])
              kept (localise ~first s))
          [] l
      in
      let paths =
        `Assoc
          (List.map
             (fun (p, ms) ->
               (p, `Assoc (List.map (fun (k, (_, v)) -> (k, v)) ms)))
             paths)
      in
      let named ~section get =
        List.fold_left
          (fun kept (spec, s) ->
            union ~resolve ~section ~name_of:Fun.id kept (spec, get s))
          [] l
        |> List.map (fun (k, (_, v)) -> (k, v))
      in
      let sections =
        List.fold_left
          (fun acc (_, s) ->
            List.fold_left
              (fun acc (k, _) -> if List.mem k acc then acc else acc @ [ k ])
              acc
              (assoc (Option.value (member "components" s) ~default:`Null)))
          [] l
      in
      let components =
        List.map
          (fun section ->
            ( section,
              `Assoc
                (named ~section (fun s ->
                     assoc
                       (Option.value
                          (member section
                             (Option.value (member "components" s)
                                ~default:`Null))
                          ~default:`Null))) ))
          sections
      in
      let webhooks =
        named ~section:"webhooks" (fun s ->
            assoc (Option.value (member "webhooks" s) ~default:`Null))
      in
      let tags =
        List.fold_left
          (fun acc (_, s) ->
            match member "tags" s with
            | Some (`List l) ->
                List.fold_left
                  (fun acc t ->
                    let name = member "name" t in
                    if
                      name <> None
                      && List.exists (fun u -> member "name" u = name) acc
                    then acc
                    else acc @ [ t ])
                  acc l
            | _ -> acc)
          [] l
      in
      (* The other members: the first's, then those that only later
         specifications have. *)
      let others =
        List.fold_left
          (fun acc (_, s) ->
            List.fold_left
              (fun acc (k, v) ->
                if List.mem_assoc k acc then acc else acc @ [ (k, v) ])
              acc (assoc s))
          [] l
      in
      `Assoc
        (List.filter_map
           (fun (k, v) ->
             match k with
             | "paths" -> Some (k, paths)
             | "components" -> Some (k, `Assoc components)
             | "webhooks" -> Some (k, `Assoc webhooks)
             | "tags" -> Some (k, `List tags)
             | _ -> Some (k, v))
           others
        @ (if List.mem_assoc "paths" others then [] else [ ("paths", paths) ])
        @
        if List.mem_assoc "components" others || components = [] then []
        else [ ("components", `Assoc components) ])
