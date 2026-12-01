(* OpenAPI 3.1 schemas (JSON Schema 2020-12) rewritten into the OpenAPI 3.0
   forms the generator reads, over a whole specification:
   - an [anyOf]/[oneOf] alternative [{"type": "null"}] becomes
     [nullable: true] on the schema; with a single other alternative, the
     schema is that alternative (a reference is wrapped in [allOf]);
   - [type: [t, "null"]] becomes [type: t] and [nullable: true];
   - [const: v] becomes [enum: [v]];
   - [examples: [e, ...]] becomes [example: e].
   A 3.0 specification is unchanged. *)

type json = Yojson.Safe.t

let is_null_type = function `Assoc [ ("type", `String "null") ] -> true | _ -> false

(* Members whose value maps names to schemas (or to objects holding them):
   the map itself is not a schema, whatever its names ("const", "type"). *)
let maps = [ "properties"; "patternProperties"; "schemas"; "$defs"; "definitions"; "paths"; "responses"; "parameters"; "content"; "headers"; "requestBodies"; "securitySchemes"; "components" ]

let rec rewrite (j : json) : json =
  match j with
  | `List l -> `List (List.map rewrite l)
  | `Assoc kv -> schema (List.map member kv)
  | j -> j

and member (k, v) =
  match v with
  | `Assoc entries when List.mem k maps -> (k, `Assoc (List.map (fun (n, x) -> (n, rewrite x)) entries))
  | v -> (k, rewrite v)

and schema kv =
  let kv =
    match List.assoc_opt "const" kv with
    | Some v when not (List.mem_assoc "enum" kv) -> List.map (fun (k, x) -> if k = "const" then ("enum", `List [ v ]) else (k, x)) kv
    | _ -> kv
  in
  let kv =
    match List.assoc_opt "examples" kv with
    | Some (`List (e :: _)) when not (List.mem_assoc "example" kv) ->
        List.map (fun (k, x) -> if k = "examples" then ("example", e) else (k, x)) kv
    | _ -> kv
  in
  let nullable kv = if List.mem_assoc "nullable" kv then kv else kv @ [ ("nullable", `Bool true) ] in
  let kv =
    match List.assoc_opt "type" kv with
    | Some (`List ts) ->
        let others = List.filter (( <> ) (`String "null")) ts in
        let kv = List.filter (fun (k, _) -> k <> "type") kv in
        let kv = match others with [ t ] -> kv @ [ ("type", t) ] | [] -> kv | l -> kv @ [ ("type", `List l) ] in
        if List.length others < List.length ts then nullable kv else kv
    | _ -> kv
  in
  let union_key = if List.mem_assoc "anyOf" kv then Some "anyOf" else if List.mem_assoc "oneOf" kv then Some "oneOf" else None in
  match union_key with
  | Some key -> (
      match List.assoc key kv with
      | `List branches when List.exists is_null_type branches -> (
          let rest = List.filter (fun b -> not (is_null_type b)) branches in
          let outer = List.filter (fun (k, _) -> k <> key) kv in
          match rest with
          | [ `Assoc [ ("$ref", r) ] ] -> `Assoc (nullable (outer @ [ ("allOf", `List [ `Assoc [ ("$ref", r) ] ]) ]))
          | [ `Assoc b ] ->
              (* The alternative's members, then the schema's own (its
                 description, default, ...). *)
              let b = List.filter (fun (k, _) -> not (List.mem_assoc k outer)) b in
              `Assoc (nullable (b @ outer))
          | rest -> `Assoc (nullable (outer @ [ (key, `List rest) ])))
      | _ -> `Assoc kv)
  | None -> `Assoc kv

let apply (spec : json) : json =
  match spec with
  | `Assoc kv when (match List.assoc_opt "openapi" kv with Some (`String v) -> String.starts_with ~prefix:"3.1" v | _ -> false) ->
      rewrite spec
  | spec -> spec
