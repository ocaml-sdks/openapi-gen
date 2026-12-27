(* A specification file, in JSON or in YAML, as JSON.

   A YAML document becomes the JSON that the same text would be with
   YAML 1.2's core schema, as the OpenAPI specification asks: a scalar in
   quotes, or in a block, is a string, whatever it looks like; a plain one
   is null, a boolean or a number only when it is spelt as one there
   ([null], [~], [true], [False], [12], [0x1f], [1.5e3], [.inf]...), and a
   string otherwise. So [no], [on] or [2024-01-01] stay strings, as they
   would in JSON, where YAML 1.1 made them booleans or dates. A mapping's
   keys are strings: the key [200] of a list of responses is ["200"]. An
   alias is a copy of its anchor's node, and the merge key [<<] adds the
   entries of the mappings it names that the mapping does not have. *)

let yaml_null = function
  | "null" | "Null" | "NULL" | "~" | "" -> true
  | _ -> false

let yaml_true = function "true" | "True" | "TRUE" -> true | _ -> false
let yaml_false = function "false" | "False" | "FALSE" -> true | _ -> false
let decimal = Str.regexp "^[-+]?[0-9]+$"
let octal = Str.regexp "^0o[0-7]+$"
let hexadecimal = Str.regexp "^0x[0-9a-fA-F]+$"

let float =
  Str.regexp
    "^[-+]?\\(\\.[0-9]+\\|[0-9]+\\(\\.[0-9]*\\)?\\)\\([eE][-+]?[0-9]+\\)?$"

let infinity_ = Str.regexp "^[-+]?\\.\\(inf\\|Inf\\|INF\\)$"
let nan_ = Str.regexp "^\\.\\(nan\\|NaN\\|NAN\\)$"
let matches r s = Str.string_match r s 0

(* A plain scalar, by YAML 1.2's core schema. *)
let plain s : Yojson.Safe.t =
  if yaml_null s then `Null
  else if yaml_true s then `Bool true
  else if yaml_false s then `Bool false
  else if matches decimal s then
    (* As Yojson reads a JSON number: an integer too large for an int is
       kept as written. *)
    let digits =
      if String.length s > 1 && s.[0] = '+' then
        String.sub s 1 (String.length s - 1)
      else s
    in
    match int_of_string_opt digits with
    | Some i -> `Int i
    | None -> `Intlit digits
  else if matches octal s then
    match int_of_string_opt ("0o" ^ String.sub s 2 (String.length s - 2)) with
    | Some i -> `Int i
    | None -> `String s
  else if matches hexadecimal s then
    match int_of_string_opt s with Some i -> `Int i | None -> `String s
  else if matches float s then `Float (float_of_string s)
  else if matches infinity_ s then
    `Float (if s.[0] = '-' then Float.neg_infinity else Float.infinity)
  else if matches nan_ s then `Float Float.nan
  else `String s

(* The tags of YAML's core schema, which say what a scalar is whatever its
   style: [!!str 12] is a string. Others are ignored. *)
let tagged tag s : Yojson.Safe.t option =
  match tag with
  | "tag:yaml.org,2002:str" -> Some (`String s)
  | "tag:yaml.org,2002:null" -> Some `Null
  | "tag:yaml.org,2002:bool" -> (
      match plain s with `Bool _ as b -> Some b | _ -> None)
  | "tag:yaml.org,2002:int" -> (
      match plain s with (`Int _ | `Intlit _) as i -> Some i | _ -> None)
  | "tag:yaml.org,2002:float" -> (
      match plain s with
      | `Float _ as f -> Some f
      | `Int i -> Some (`Float (float_of_int i))
      | _ -> None)
  | _ -> None

let scalar (s : Yaml.scalar) : Yojson.Safe.t =
  match Option.bind s.tag (fun t -> tagged t s.value) with
  | Some v -> v
  | None -> (
      match s.style with `Plain | `Any -> plain s.value | _ -> `String s.value)

(* At most this many nodes once aliases are copied: a few small anchors
   that refer to one another can stand for billions of nodes. *)
let max_nodes = 50_000_000

let of_yaml ~file (doc : Yaml.yaml) : Yojson.Safe.t =
  let fail fmt = Printf.ksprintf (fun m -> failwith (file ^ ": " ^ m)) fmt in
  (* Each anchor's value, and its size in nodes. *)
  let anchors = Hashtbl.create 16 in
  (* The text of each anchored scalar, for an alias used as a key. *)
  let texts = Hashtbl.create 16 in
  let nodes = ref 0 in
  let count n =
    nodes := !nodes + n;
    if !nodes > max_nodes then
      fail "more than %d nodes once its aliases are expanded" max_nodes
  in
  let anchor name (v, size) =
    Option.iter (fun a -> Hashtbl.replace anchors a (v, size)) name;
    (v, size)
  in
  let rec node : Yaml.yaml -> Yojson.Safe.t * int = function
    | `Scalar s ->
        count 1;
        Option.iter (fun a -> Hashtbl.replace texts a s.value) s.anchor;
        anchor s.anchor (scalar s, 1)
    | `Alias a -> (
        match Hashtbl.find_opt anchors a with
        | Some ((_, size) as v) ->
            count size;
            v
        | None -> fail "the alias *%s has no anchor before it" a)
    | `A s ->
        count 1;
        let items = List.map node s.s_members in
        anchor s.s_anchor
          ( `List (List.map fst items),
            List.fold_left (fun n (_, k) -> n + k) 1 items )
    | `O m ->
        count 1;
        let explicit, merged, size =
          List.fold_left
            (fun (explicit, merged, size) (k, v) ->
              match k with
              | `Scalar
                  { Yaml.value = "<<"; style = `Plain | `Any; tag = None; _ } ->
                  let v, k = node v in
                  let sources =
                    match v with
                    | `Assoc l -> [ l ]
                    | `List l ->
                        List.map
                          (function
                            | `Assoc l -> l
                            | _ -> fail "the merge key << takes mappings")
                          l
                    | _ -> fail "the merge key << takes mappings"
                  in
                  (explicit, merged @ List.concat sources, size + k)
              | _ ->
                  let k = key k in
                  let v, n = node v in
                  ((k, v) :: explicit, merged, size + n))
            ([], [], 1) m.m_members
        in
        let explicit = List.rev explicit in
        (* A merged entry counts once, whichever mapping it came from. *)
        let merged =
          List.fold_left
            (fun acc (k, v) ->
              if List.mem_assoc k explicit || List.mem_assoc k acc then acc
              else (k, v) :: acc)
            [] merged
          |> List.rev
        in
        anchor m.m_anchor (`Assoc (explicit @ merged), size)
  and key : Yaml.yaml -> string = function
    | `Scalar _ as k -> (
        ignore (node k);
        match k with `Scalar s -> s.value | _ -> assert false)
    | `Alias a -> (
        match Hashtbl.find_opt texts a with
        | Some text -> text
        | None when Hashtbl.mem anchors a ->
            fail "the alias *%s, a mapping key, is not a scalar" a
        | None -> fail "the alias *%s has no anchor before it" a)
    | `A _ | `O _ -> fail "a mapping key is a sequence or a mapping"
  in
  fst (node doc)

let yaml_extension file =
  match String.lowercase_ascii (Filename.extension file) with
  | ".yaml" | ".yml" -> true
  | _ -> false

let of_yaml_string ?(file = "<string>") s =
  match Yaml.yaml_of_string s with
  | Ok doc -> of_yaml ~file doc
  | Error (`Msg m) -> failwith (file ^ ": " ^ m)

let read file =
  if yaml_extension file then
    of_yaml_string ~file (In_channel.with_open_bin file In_channel.input_all)
  else Yojson.Safe.from_file file
