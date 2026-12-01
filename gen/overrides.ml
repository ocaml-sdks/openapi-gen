(* Corrections to the specification, from observed API behaviour. They live
   in gen/overrides.json: a map from a JSON pointer
   to a JSON Merge Patch (RFC 7386) applied to the object found there: its
   members are merged recursively, and a null member deletes the key. *)

let file_from_env = Sys.getenv_opt "CLOUDFLARE_GEN_OVERRIDES"
let file = Option.value ~default:"gen/overrides.json" file_from_env

let rec merge (target : Yojson.Safe.t) (patch : Yojson.Safe.t) =
  match (target, patch) with
  | `Assoc t, `Assoc p ->
      `Assoc
        (List.filter_map
           (fun (k, v) ->
             match List.assoc_opt k p with
             | Some `Null -> None
             | Some v' -> Some (k, merge v v')
             | None -> Some (k, v))
           t
        @ List.filter_map
            (fun (k, v) -> if List.mem_assoc k t || v = `Null then None else Some (k, merge (`Assoc []) v))
            p)
  | _, `Assoc _ -> merge (`Assoc []) patch
  | _, p -> p

let rec update (j : Yojson.Safe.t) path f =
  match (path, j) with
  | [], _ -> f j
  | k :: rest, `Assoc l ->
      if not (List.mem_assoc k l) then failwith ("override: no member " ^ k);
      `Assoc (List.map (fun (k', v) -> if k' = k then (k', update v rest f) else (k', v)) l)
  | k :: rest, `List l -> (
      match int_of_string_opt k with
      | Some idx when idx >= 0 && idx < List.length l ->
          `List (List.mapi (fun i v -> if i = idx then update v rest f else v) l)
      | _ -> failwith ("override: invalid array index " ^ k))
  | k :: _, _ -> failwith ("override: cannot index with " ^ k)

let apply ?file:opt_file spec =
  let explicit = Option.is_some opt_file || Option.is_some file_from_env in
  let file = Option.value ~default:file opt_file in
  if not (Sys.file_exists file) then
    if explicit then failwith ("overrides file not found: " ^ file) else spec
  else
    match Yojson.Safe.from_file file with
    | `Assoc overrides ->
        List.fold_left
          (fun spec (pointer, patch) ->
            if String.length pointer > 0 && pointer.[0] = '_' then spec (* comments *)
            else (
              if pointer = "" || pointer.[0] <> '/' then
                failwith ("override: JSON pointer must start with '/': " ^ pointer);
              (* RFC 6901 escapes: "~1" is "/", "~0" is "~" *)
              let unescape s =
                Str.global_replace (Str.regexp_string "~0") "~" (Str.global_replace (Str.regexp_string "~1") "/" s)
              in
              let path = List.map unescape (List.tl (String.split_on_char '/' pointer)) in
              update spec path (fun j -> merge j patch)))
          spec overrides
    | _ -> failwith "overrides.json: expected an object"
