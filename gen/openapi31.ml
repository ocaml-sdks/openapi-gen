(** OpenAPI 3.1 schemas (JSON Schema 2020-12) rewritten into the OpenAPI 3.0
   forms the generator reads, over a whole specification:
   - an [anyOf]/[oneOf] alternative [{"type": "null"}] becomes
     [nullable: true] on the schema; with a single other alternative, the
     schema is that alternative (a reference is wrapped in [allOf]);
   - [type: [t, "null"]] becomes [type: t] and [nullable: true];
   - [const: v] becomes [enum: [v]];
   - [examples: [e, ...]] becomes [example: e];
   - a [oneOf] or [anyOf] of constants that all have a title, the way to
     name an enumeration's values in JSON Schema
     ([{"title": "PONG", "const": 1}]), becomes [enum], with the titles in
     [x-enum-varnames] and the descriptions in [x-enum-descriptions];
   - a [$ref] next to keywords such as [properties] becomes those
     keywords, the reference in an [allOf].
   A 3.0 specification is unchanged (a $ref's siblings are ignored). *)

type json = Yojson.Safe.t

(* An alternative that only allows null: {"type": "null"} (with annotations
   such as a title), {"type": ["null"]}, {"const": null}, {"enum": [null]}. *)
let annotations =
  [
    "title";
    "description";
    "default";
    "examples";
    "example";
    "deprecated";
    "readOnly";
    "writeOnly";
  ]

let is_null_type = function
  | `Assoc kv ->
      let only_null =
        match
          ( List.assoc_opt "type" kv,
            List.assoc_opt "const" kv,
            List.assoc_opt "enum" kv )
        with
        | Some (`String "null"), None, None
        | Some (`List [ `String "null" ]), None, None ->
            true
        | None, Some `Null, None | None, None, Some (`List [ `Null ]) -> true
        (* {"type": ["null"]}, already rewritten (alternatives are
           rewritten before the schema holding them). *)
        | None, None, None -> List.assoc_opt "nullable" kv = Some (`Bool true)
        | _ -> false
      in
      only_null
      && List.for_all
           (fun (k, _) ->
             List.mem k
               ("type" :: "const" :: "enum" :: "nullable" :: annotations))
           kv
  | _ -> false

(* Members whose value maps names to schemas (or to objects holding them):
   the map itself is not a schema, whatever its names ("const", "type"). *)
let maps =
  [
    "properties";
    "patternProperties";
    "dependentSchemas";
    "schemas";
    "$defs";
    "definitions";
    "paths";
    "responses";
    "parameters";
    "content";
    "headers";
    "requestBodies";
    "securitySchemes";
    "components";
    "callbacks";
    "links";
    "encoding";
    "pathItems";
    "webhooks";
  ]

(* Members whose value is data (instances, mappings), not schemas: left as
   they are. *)
let data =
  [
    "default";
    "example";
    "enum";
    "const";
    "discriminator";
    "externalDocs";
    "xml";
  ]

(* The keywords next to a $ref that it does not stand for (see [schema]). *)
let applicators =
  [
    "properties";
    "additionalProperties";
    "required";
    "items";
    "allOf";
    "anyOf";
    "oneOf";
  ]

let rec rewrite (j : json) : json =
  match j with
  | `List l -> `List (List.map rewrite l)
  | `Assoc kv -> schema (List.map member kv)
  | j -> j

and member (k, v) =
  match v with
  | _ when List.mem k data || String.starts_with ~prefix:"x-" k -> (k, v)
  | `Assoc entries when k = "examples" ->
      (* A media type's (or parameter's) named examples: data. *)
      (k, `Assoc entries)
  | `List _ when k = "examples" -> (k, v)
  | `Assoc entries when List.mem k maps ->
      (k, `Assoc (List.map (fun (n, x) -> (n, rewrite x)) entries))
  | v -> (k, rewrite v)

and schema kv =
  let kv =
    match List.assoc_opt "const" kv with
    | Some v when not (List.mem_assoc "enum" kv) ->
        List.map
          (fun (k, x) -> if k = "const" then ("enum", `List [ v ]) else (k, x))
          kv
    | _ -> kv
  in
  let kv =
    match List.assoc_opt "examples" kv with
    | Some (`List (e :: _)) when not (List.mem_assoc "example" kv) ->
        List.map
          (fun (k, x) -> if k = "examples" then ("example", e) else (k, x))
          kv
    | _ -> kv
  in
  let nullable kv =
    if List.mem_assoc "nullable" kv then kv
    else kv @ [ ("nullable", `Bool true) ]
  in
  let kv =
    match List.assoc_opt "type" kv with
    | Some (`List ts) ->
        let others = List.filter (( <> ) (`String "null")) ts in
        let kv = List.filter (fun (k, _) -> k <> "type") kv in
        let kv =
          match others with
          | [ t ] -> kv @ [ ("type", t) ]
          | [] -> kv
          | l -> kv @ [ ("type", `List l) ]
        in
        if List.length others < List.length ts then nullable kv else kv
    | _ -> kv
  in
  let without_null key kv =
    match List.assoc_opt key kv with
    | Some (`List branches) when List.exists is_null_type branches -> (
        let rest = List.filter (fun b -> not (is_null_type b)) branches in
        let outer = List.filter (fun (k, _) -> k <> key) kv in
        match rest with
        | [] -> nullable outer
        | [ `Assoc [ ("$ref", r) ] ] ->
            nullable (outer @ [ ("allOf", `List [ `Assoc [ ("$ref", r) ] ]) ])
        | [ `Assoc b ] ->
            (* The alternative's members, then the schema's own (its
               description, default, ...). *)
            let b =
              List.filter (fun (k, _) -> not (List.mem_assoc k outer)) b
            in
            nullable (b @ outer)
        | rest -> nullable (outer @ [ (key, `List rest) ]))
    | _ -> kv
  in
  (* A $ref next to keywords that describe the value (JSON Schema
     2020-12 applies them all): the keywords, and the reference in [allOf]
     (Normalise would follow the reference and leave them out). Next to
     annotations only (a description), it is left as it is: Normalise
     reads them there. *)
  let with_ref kv =
    match List.assoc_opt "$ref" kv with
    | Some r when List.exists (fun (k, _) -> List.mem k applicators) kv ->
        let all =
          match List.assoc_opt "allOf" kv with Some (`List l) -> l | _ -> []
        in
        List.filter (fun (k, _) -> k <> "$ref" && k <> "allOf") kv
        @ [ ("allOf", `List (`Assoc [ ("$ref", r) ] :: all)) ]
    | _ -> kv
  in
  (* A oneOf or anyOf of titled constants, of one type (their [const] is
     already an [enum] of one value). *)
  let named_constants key kv =
    let constant = function
      | `Assoc b -> (
          match
            ( List.assoc_opt "enum" b,
              List.assoc_opt "title" b,
              List.assoc_opt "description" b )
          with
          | Some (`List [ ((`String _ | `Int _) as v) ]), Some (`String t), d
            when List.for_all
                   (fun (k, _) -> List.mem k ("type" :: "enum" :: annotations))
                   b ->
              Some
                ( v,
                  t,
                  (match d with Some (`String d) -> d | _ -> ""),
                  List.assoc_opt "deprecated" b = Some (`Bool true) )
          | _ -> None)
      | _ -> None
    in
    match List.assoc_opt key kv with
    | Some (`List (_ :: _ :: _ as branches)) -> (
        let cs = List.filter_map constant branches in
        let same_type =
          List.for_all
            (fun (v, _, _, _) -> match v with `String _ -> true | _ -> false)
            cs
          || List.for_all
               (fun (v, _, _, _) -> match v with `Int _ -> true | _ -> false)
               cs
        in
        match cs with
        | (v, _, _, _) :: _
          when List.length cs = List.length branches && same_type ->
            let outer =
              List.filter (fun (k, _) -> k <> key && k <> "enum") kv
            in
            let outer =
              if List.mem_assoc "type" outer then outer
              else
                outer
                @ [
                    ( "type",
                      `String
                        (match v with `String _ -> "string" | _ -> "integer") );
                  ]
            in
            outer
            @ [
                ("enum", `List (List.map (fun (v, _, _, _) -> v) cs));
                ( "x-enum-varnames",
                  `List (List.map (fun (_, t, _, _) -> `String t) cs) );
                ( "x-enum-descriptions",
                  `List (List.map (fun (_, _, d, _) -> `String d) cs) );
              ]
            @
            if List.exists (fun (_, _, _, d) -> d) cs then
              [
                ( "x-enum-deprecated",
                  `List (List.map (fun (_, _, _, d) -> `Bool d) cs) );
              ]
            else []
        | _ -> kv)
    | _ -> kv
  in
  let kv = without_null "oneOf" (without_null "anyOf" kv) in
  `Assoc (with_ref (named_constants "oneOf" (named_constants "anyOf" kv)))

let apply (spec : json) : json =
  match spec with
  | `Assoc kv
    when match List.assoc_opt "openapi" kv with
         | Some (`String v) -> (
             (* 3.1 and later. *)
             match String.split_on_char '.' v with
             | maj :: min :: _ -> (
                 match (int_of_string_opt maj, int_of_string_opt min) with
                 | Some 3, Some m -> m >= 1
                 | Some m, _ -> m > 3
                 | _ -> false)
             | _ -> false)
         | _ -> false ->
      rewrite spec
  | spec -> spec
