(* Emit an .mli (types, docs) and an .ml (types, jsont codecs, operations)
   from the normalised IR. *)

open Normalise

let rt = "Cloudflare_runtime"

(* ---------------------------------------------------------------------- *)
(* Docs *)

let md s = Option.bind s Markdown_odoc.convert

let join_paragraphs l = match List.filter (( <> ) "") l with [] -> None | l -> Some (String.concat "\n\n" l)

(* Pre-item doc: a doc comment when lexer-safe, otherwise an attribute that
   must be placed after the item. Returns (before, after). *)
let item_doc ~indent = function
  | None -> ("", "")
  | Some d when Markdown_odoc.comment_safe d -> (Printf.sprintf "%s(** %s *)\n" indent d, "")
  | Some d -> ("", Printf.sprintf "\n%s[@@ocaml.doc %S]" indent d)

(* Doc on a record field or constructor: placed after it. *)
let field_doc = function
  | None -> ("", "")
  | Some d when Markdown_odoc.comment_safe d -> ("", Printf.sprintf " (** %s *)" d)
  | Some d -> (Printf.sprintf " [@ocaml.doc %S]" d, "")

let example_doc = function
  | None -> None
  | Some (`String s) when String.length s <= 120 -> Some ("Example: " ^ Markdown_odoc.code_span s ^ ".")
  | Some j ->
      let s = Yojson.Safe.to_string j in
      if String.length s <= 120 then Some ("Example: " ^ Markdown_odoc.code_span s ^ ".") else None

let field_docs (f : field) =
  join_paragraphs
    (Option.to_list (md f.doc)
    @ Option.to_list (example_doc f.example)
    @ if f.deprecated then [ "{b Deprecated.}" ] else [])

(* ---------------------------------------------------------------------- *)
(* Types and codecs *)

let rec ty_s = function
  | Prim String -> "string"
  | Prim Int -> "int"
  | Prim Float -> "float"
  | Prim Bool -> "bool"
  | Prim Json -> "Jsont.json"
  | Prim Bytes -> "string"
  | Named m -> m ^ ".t"
  | List t -> ty_atom t ^ " list"
  | Map t -> ty_atom t ^ " " ^ rt ^ ".String_map.t"

and ty_atom t = match t with List _ | Map _ -> "(" ^ ty_s t ^ ")" | _ -> ty_s t

let rec codec = function
  | Prim String -> "Jsont.string"
  | Prim Int -> "Jsont.int"
  | Prim Float -> "Jsont.number"
  | Prim Bool -> "Jsont.bool"
  | Prim Json -> "Jsont.json"
  | Prim Bytes -> "Cloudflare_js.bytes_jsont"
  | Named m -> m ^ ".jsont"
  | List t -> "(Jsont.list " ^ codec t ^ ")"
  | Map t -> "(Jsont.Object.as_string_map " ^ codec t ^ ")"

let field_ty (f : field) = if f.required && not f.nullable then ty_s f.ty else ty_atom f.ty ^ " option"

(* The value a required member decodes to when it is null or absent
   (Go SDK behaviour). Named types (records, unions, enums) have none: they
   stay strict. *)
let zero = function
  | Prim String -> Some "\"\""
  | Prim Int -> Some "0"
  | Prim Float -> Some "0."
  | Prim Bool -> Some "false"
  | Prim Bytes -> Some "\"\""
  | List _ -> Some "[]"
  | Map _ -> Some (rt ^ ".String_map.empty")
  | Prim Json | Named _ -> None

let field_mem (f : field) =
  if f.required && not f.nullable then
    match zero f.ty with
    | Some z ->
        Printf.sprintf
          "    |> Jsont.Object.mem %S (%s.lenient %s %s) ~dec_absent:%s\n\
          \         ~enc:(fun (r : t) -> r.%s)\n"
          f.json_name rt z (codec f.ty) z f.name
    | None ->
        Printf.sprintf "    |> Jsont.Object.mem %S %s ~enc:(fun (r : t) -> r.%s)\n" f.json_name (codec f.ty)
          f.name
  else if f.required then
    Printf.sprintf
      "    |> Jsont.Object.mem %S (Jsont.option %s) ~dec_absent:None\n\
      \         ~enc:(fun (r : t) -> r.%s)\n"
      f.json_name (codec f.ty) f.name
  else
    (* Optional: accept both an absent member and null. *)
    Printf.sprintf
      "    |> Jsont.Object.mem %S (Jsont.option %s) ~dec_absent:None ~enc_omit:Stdlib.Option.is_none\n\
      \         ~enc:(fun (r : t) -> r.%s)\n"
      f.json_name (codec f.ty) f.name

let record_type_mli b fields extra =
  Buffer.add_string b "  type t = {\n";
  List.iter
    (fun (f : field) ->
      let attr, comment = field_doc (field_docs f) in
      Printf.bprintf b "    %s : %s%s;%s\n" f.name (field_ty f) attr comment)
    fields;
  Buffer.add_string b extra;
  Buffer.add_string b "  }\n"

let record_type_ml b fields extra =
  Buffer.add_string b "  type t = {\n";
  List.iter (fun (f : field) -> Printf.bprintf b "    %s : %s;\n" f.name (field_ty f)) fields;
  Buffer.add_string b extra;
  Buffer.add_string b "  }\n"

let constructor_fun fields extra =
  let names = List.map (fun (f : field) -> f.name) fields @ extra in
  Printf.sprintf "(fun %s -> { %s })"
    (if names = [] then "()" else String.concat " " names)
    (String.concat "; " names)

let jsont_doc = "  val jsont : t Jsont.t\n  (** JSON codec. *)\n"

let emit_entry ~fallback mli ml (e : entry) =
  let doc = match md e.doc with Some d -> Some d | None -> fallback e.mname in
  let before, after = item_doc ~indent:"" doc in
  Buffer.add_string mli before;
  Printf.bprintf mli "module %s : sig\n" e.mname;
  Printf.bprintf ml "module %s = struct\n" e.mname;
  (match e.def with
  | Record fields ->
      record_type_mli mli fields "";
      record_type_ml ml fields "";
      Buffer.add_string mli jsont_doc;
      Printf.bprintf ml "  let jsont =\n    Jsont.Object.map ~kind:%S %s\n" e.mname (constructor_fun fields []);
      List.iter (fun f -> Buffer.add_string ml (field_mem f)) fields;
      Buffer.add_string ml "    |> Jsont.Object.skip_unknown |> Jsont.Object.finish\n"
  | Enum values ->
      let decl =
        String.concat "" (List.map (fun (_, c) -> "    | " ^ c ^ "\n") values)
      in
      Printf.bprintf mli
        "  type t =\n%s    | Other of string\n\
        \        (** A value that was not known when these bindings were generated. *)\n\n"
        decl;
      Printf.bprintf ml "  type t =\n%s    | Other of string\n\n" decl;
      Printf.bprintf mli
        "  val to_string : t -> string\n\
        \  (** The JSON (and query string) representation. *)\n\n\
        \  val of_string : string -> t\n\n%s"
        jsont_doc;
      Printf.bprintf ml "  let of_string = function\n%s    | s -> Other s\n\n"
        (String.concat "" (List.map (fun (v, c) -> Printf.sprintf "    | %S -> %s\n" v c) values));
      Printf.bprintf ml "  let to_string = function\n%s    | Other s -> s\n\n"
        (String.concat "" (List.map (fun (v, c) -> Printf.sprintf "    | %s -> %S\n" c v) values));
      Printf.bprintf ml "  let jsont = Jsont.map ~kind:%S ~dec:of_string ~enc:to_string Jsont.string\n" e.mname
  | Untagged cases ->
      let decl doc =
        String.concat ""
          (List.map
             (fun c ->
               let attr, comment = if doc then field_doc (md c.udoc) else ("", "") in
               Printf.sprintf "    | %s of %s%s%s\n" c.ucons (ty_atom c.uty) attr comment)
             cases)
        ^
        if doc then "    | Other of Jsont.json  (** A value that matches none of the alternatives. *)\n"
        else "    | Other of Jsont.json\n"
      in
      Printf.bprintf mli "  type t =\n%s\n%s" (decl true) jsont_doc;
      Printf.bprintf ml "  type t =\n%s\n" (decl false);
      let u = rt ^ ".Untagged" in
      let kind = function
        | UObject (known, required) ->
            let l xs = "[" ^ String.concat "; " (List.map (Printf.sprintf "%S") xs) ^ "]" in
            Printf.sprintf "(%s.Object (%s, %s))" u (l known) (l required)
        | UAny_object -> u ^ ".Any_object"
        | UString -> u ^ ".String"
        | UEnum values -> Printf.sprintf "(%s.Enum [%s])" u (String.concat "; " (List.map (Printf.sprintf "%S") values))
        | UNumber -> u ^ ".Number"
        | UInteger -> u ^ ".Integer"
        | UBool -> u ^ ".Bool"
        | UArray -> u ^ ".Array"
        | UAny -> u ^ ".Any"
      in
      Printf.bprintf ml
        "  let jsont =\n\
        \    let dec =\n\
        \      %s.decode ~other:(fun j -> Other j)\n\
        \        [ %s ]\n\
        \    in\n\
        \    let enc = function\n%s      | Other j -> j\n\
        \    in\n\
        \    Jsont.map ~kind:%S ~dec ~enc Jsont.json\n"
        u
        (String.concat ";\n          "
           (List.map (fun c -> Printf.sprintf "%s.case %s %s (fun x -> %s x)" u (kind c.ukind) (codec c.uty) c.ucons) cases))
        (String.concat "" (List.map (fun c -> Printf.sprintf "      | %s x -> %s.encode %s x\n" c.ucons u (codec c.uty)) cases))
        e.mname
  | Opaque alternatives ->
      let alt_doc =
        match alternatives with
        | [] -> "Arbitrary JSON object."
        | l -> "Not typed by these bindings: one of " ^ String.concat ", " (List.map Markdown_odoc.code_span l) ^ "."
      in
      Printf.bprintf mli "  type t = Jsont.json\n  (** %s *)\n\n%s" alt_doc jsont_doc;
      Buffer.add_string ml "  type t = Jsont.json\n\n  let jsont = Jsont.json\n"
  | Union { tag; tag_field; common; cases } ->
      let case_decl doc =
        String.concat ""
          (List.map
             (fun c ->
               match c.case_module with
               | Some m -> Printf.sprintf "    | %s of %s.t\n" c.constr m
               | None -> Printf.sprintf "    | %s\n" c.constr)
             cases)
        ^
        if doc then
          Printf.sprintf
            "    | Other of Jsont.json\n\
            \        (** A [%s] that was not known when these bindings were generated: the\n\
            \            object's members other than the common ones, [%s] included. *)\n"
            tag tag
        else "    | Other of Jsont.json\n"
      in
      Printf.bprintf mli "  type case =\n%s\n" (case_decl true);
      Printf.bprintf ml "  type case =\n%s\n" (case_decl false);
      let tag_line_mli =
        Printf.sprintf "    %s : case;  (** The member [%s] selects the case. *)\n" tag_field tag
      in
      record_type_mli mli common tag_line_mli;
      record_type_ml ml common (Printf.sprintf "    %s : case;\n" tag_field);
      Buffer.add_string mli jsont_doc;
      Buffer.add_string ml "  let jsont =\n";
      Printf.bprintf ml "    let tagged = %s.Tagged.create ~name:%S in\n" rt tag;
      Printf.bprintf ml "    let known = [ %s ] in\n"
        (String.concat "; " (List.map (fun c -> Printf.sprintf "%S" c.tag_value) cases));
      Buffer.add_string ml
        "    let norm s = if Stdlib.List.mem s known then s else \"\" in\n\
        \    (* All unknown tags compare equal, so that [case_other] catches them. *)\n\
        \    let tag_compare a b = Stdlib.String.compare (norm a) (norm b) in\n";
      List.iter
        (fun c ->
          match c.case_module with
          | Some m ->
              Printf.bprintf ml
                "    let case_%s =\n      Jsont.Object.Case.map %S %s.jsont ~dec:(fun x -> %s.Tagged.known tagged; %s x)\n    in\n"
                c.constr c.tag_value m rt c.constr
          | None ->
              Printf.bprintf ml
                "    let case_%s =\n\
                \      Jsont.Object.Case.map %S\n\
                \        (Jsont.Object.map ~kind:%S () |> Jsont.Object.skip_unknown |> Jsont.Object.finish)\n\
                \        ~dec:(fun () -> %s.Tagged.known tagged; %s)\n\
                \    in\n"
                c.constr c.tag_value c.tag_value rt c.constr)
        cases;
      Printf.bprintf ml
        "    let case_other =\n\
        \      Jsont.Object.Case.map \"\"\n\
        \        (Jsont.Object.map Stdlib.Fun.id |> Jsont.Object.keep_unknown Jsont.json_mems ~enc:Stdlib.Fun.id\n\
        \         |> Jsont.Object.finish)\n\
        \        ~dec:(fun j -> Other (%s.Tagged.other tagged j))\n\
        \    in\n"
        rt;
      Printf.bprintf ml "    Jsont.Object.map ~kind:%S %s\n" e.mname (constructor_fun common [ tag_field ]);
      List.iter (fun f -> Buffer.add_string ml (field_mem f)) common;
      Printf.bprintf ml
        "    |> Jsont.Object.case_mem %S (%s.Tagged.tag_jsont tagged) ~tag_compare ~enc:(fun (r : t) -> r.%s)\n\
        \         ~enc_case:(function\n%s           | Other j -> Jsont.Object.Case.value case_other (%s.Tagged.encode_other tagged j))\n\
        \         Jsont.Object.Case.[ %s; make case_other ]\n\
        \    |> Jsont.Object.finish\n"
        tag rt tag_field
        (String.concat ""
           (List.map
              (fun c ->
                match c.case_module with
                | Some _ -> Printf.sprintf "           | %s x -> Jsont.Object.Case.value case_%s x\n" c.constr c.constr
                | None -> Printf.sprintf "           | %s -> Jsont.Object.Case.value case_%s ()\n" c.constr c.constr)
              cases))
        rt
        (String.concat "; " (List.map (fun c -> "make case_" ^ c.constr) cases)));
  Printf.bprintf mli "end%s\n\n" after;
  Buffer.add_string ml "end\n\n"

(* ---------------------------------------------------------------------- *)
(* Operations *)

let is_enum entries m =
  List.exists (fun (e : entry) -> e.mname = m && match e.def with Enum _ -> true | _ -> false) entries

(* How to turn a parameter value into a query string value. *)
let to_string_fn entries = function
  | Prim String -> "Stdlib.Fun.id"
  | Prim Int -> "string_of_int"
  | Prim Float -> rt ^ ".Query.float"
  | Prim Bool -> "string_of_bool"
  | Named m when is_enum entries m -> m ^ ".to_string"
  | (Named _ | Prim Json | Prim Bytes | Map _ | List _) as t -> Printf.sprintf "(%s.Query.json %s)" rt (codec t)

let param_code entries (p : param) =
  (* A list parameter is repeated; its elements are encoded one by one. *)
  let f = match p.pty with List t -> to_string_fn entries t | t -> to_string_fn entries t in
  match (p.pty, p.prequired) with
  | List _, true -> Printf.sprintf "%s.Query.list %S %s %s" rt p.wire_name f p.label
  | List _, false -> Printf.sprintf "%s.Query.opt_list %S %s %s" rt p.wire_name f p.label
  | _, true -> Printf.sprintf "[ (%S, %s %s) ]" p.wire_name f p.label
  | _, false -> Printf.sprintf "%s.Query.opt %S %s %s" rt p.wire_name f p.label

(* "/zones/{zone_id}/dns_records" -> code building the path *)
let path_code entries (op : op) =
  let parts = Str.full_split (Str.regexp "{[^}]*}") op.path in
  let pieces =
    List.map
      (function
        | Str.Text s -> Printf.sprintf "%S" s
        | Str.Delim d ->
            let name = String.sub d 1 (String.length d - 2) in
            match List.find_opt (fun p -> p.loc = Path && p.wire_name = name) op.params with
            | Some p -> Printf.sprintf "%s.path_segment (%s %s)" rt (to_string_fn entries p.pty) p.label
            | None -> failwith ("path parameter not declared: " ^ name))
      parts
  in
  "Stdlib.String.concat \"\" [ " ^ String.concat "; " pieces ^ " ]"

let response_ty = function
  | Json_response t | Result_response (t, false) -> ty_s t
  | Result_response (t, true) -> ty_atom t ^ " option"
  | Page_response t -> ty_atom t ^ " " ^ rt ^ ".page"
  | Unit_envelope | Empty_response -> "unit"
  | Text_response -> "string"

let op_doc (op : op) =
  let summary =
    Option.map
      (fun s -> if String.ends_with ~suffix:"." s then s else s ^ ".")
      (md op.summary)
  in
  let params =
    List.filter_map
      (fun p ->
        match md p.pdoc with
        | Some d -> Some (Printf.sprintf "@param %s %s" p.label d)
        | None -> None)
      op.params
    @ match md op.body_doc with Some d -> [ "@param body " ^ d ] | None -> []
  in
  let meta =
    [ Printf.sprintf "{b Request:} %s"
        (Markdown_odoc.code_span (String.uppercase_ascii op.meth ^ " " ^ op.path)) ]
    @ (if op.token_groups = [] then []
       else [ "{b Accepted API token permissions} (at least one required){b :} " ^ String.concat ", " op.token_groups ^ "." ])
    @ if op.plans = [] then [] else [ "{b Plans:} " ^ String.concat ", " op.plans ^ "." ]
  in
  join_paragraphs
    (Option.to_list summary @ Option.to_list (md op.description) @ meta
    @ (if op.deprecated then [ "@deprecated" ] else [])
    @ params)

let emit_op entries mli ml (op : op) =
  let path_params = List.filter (fun p -> p.loc = Path) op.params in
  let query_params = List.filter (fun p -> p.loc = Query) op.params in
  let header_params = List.filter (fun p -> p.loc = Header) op.params in
  let ordered = path_params @ query_params @ header_params in
  let arg_ty p =
    Printf.sprintf "%s%s:%s" (if p.prequired then "" else "?") p.label
      (match p.pty with List _ when not p.prequired -> ty_s p.pty | _ -> ty_s p.pty)
  in
  let args =
    List.map arg_ty ordered
    @ (match op.body with Some (Json_body t) -> [ "body:" ^ ty_s t ] | Some (Raw_body _) -> [ "body:string" ] | None -> [])
    @ [ "unit" ]
  in
  let before, after = item_doc ~indent:"" (op_doc op) in
  Buffer.add_string mli before;
  Printf.bprintf mli "val %s :\n  %s ->\n  %s %s.op%s\n\n" op.fn (String.concat " ->\n  " args)
    (let t = response_ty op.response in
     if String.contains t ' ' then "(" ^ t ^ ")" else t)
    rt after;
  let params_pat =
    String.concat " "
      (List.map (fun p -> (if p.prequired then "~" else "?") ^ p.label) ordered
      @ (match op.body with Some _ -> [ "~body" ] | None -> [])
      @ [ "()" ])
  in
  Printf.bprintf ml "let %s %s =\n" op.fn params_pat;
  Printf.bprintf ml "  %s.make ~meth:`%s\n" rt (String.uppercase_ascii op.meth);
  Printf.bprintf ml "    ~path:(%s)\n" (path_code entries op);
  if query_params <> [] then
    Printf.bprintf ml "    ~query:(Stdlib.List.concat [\n%s    ])\n"
      (String.concat "" (List.map (fun p -> "      " ^ param_code entries p ^ ";\n") query_params));
  if header_params <> [] then
    Printf.bprintf ml "    ~headers:(Stdlib.List.concat [\n%s    ])\n"
      (String.concat "" (List.map (fun p -> "      " ^ param_code entries p ^ ";\n") header_params));
  (match op.body with
  | Some (Json_body t) -> Printf.bprintf ml "    ~body:(%s.Json_body (%s, body))\n" rt (codec t)
  | Some (Raw_body ct) -> Printf.bprintf ml "    ~body:(%s.Raw_body { content_type = %S; data = body })\n" rt ct
  | None -> ());
  (match op.response with
  | Json_response t -> Printf.bprintf ml "    ~response:(%s.Json %s)\n" rt (codec t)
  | Result_response (t, true) ->
      Printf.bprintf ml "    ~response:(%s.Json (%s.result_jsont ~zero:None (Jsont.option %s)))\n" rt rt (codec t)
  | Result_response (t, false) ->
      Printf.bprintf ml "    ~response:(%s.Json (%s.result_jsont%s %s))\n" rt rt
        (match zero t with Some z -> " ~zero:" ^ z | None -> "")
        (codec t)
  | Page_response t -> Printf.bprintf ml "    ~response:(%s.Json (%s.page_jsont %s))\n" rt rt (codec t)
  | Unit_envelope -> Printf.bprintf ml "    ~response:(%s.Json %s.unit_result_jsont)\n" rt rt
  | Text_response -> Printf.bprintf ml "    ~response:%s.Text\n" rt
  | Empty_response -> Printf.bprintf ml "    ~response:%s.Empty\n" rt);
  Buffer.add_string ml "    ()\n\n"

(* A synopsis for types the spec does not describe, from how they are used. *)
let fallback_docs entries ops =
  let tbl = Hashtbl.create 64 in
  let add m d = if not (Hashtbl.mem tbl m) then Hashtbl.add tbl m d in
  let rec named = function Named m -> Some m | List t | Map t -> named t | Prim _ -> None in
  List.iter
    (fun op ->
      Option.iter
        (fun m -> add m (Printf.sprintf "Request body of {!val-%s}." op.fn))
        (match op.body with Some (Json_body t) -> named t | _ -> None);
      (match op.response with
      | Json_response t | Result_response (t, _) | Page_response t ->
          Option.iter (fun m -> add m (Printf.sprintf "Response of {!val-%s}." op.fn)) (named t)
      | Text_response | Empty_response | Unit_envelope -> ());
      List.iter
        (fun p ->
          Option.iter
            (fun m -> add m (Printf.sprintf "Type of the [%s] parameter of {!val-%s}." p.wire_name op.fn))
            (named p.pty))
        op.params)
    ops;
  List.iter
    (fun (e : entry) ->
      let fields = match e.def with Record f -> f | Union u -> u.common | _ -> [] in
      List.iter
        (fun (f : field) ->
          Option.iter
            (fun m -> add m (Printf.sprintf "Type of the [%s] member of {!%s.t}." f.json_name e.mname))
            (named f.ty))
        fields;
      (match e.def with
      | Untagged cs ->
          List.iter
            (fun c -> Option.iter (fun m -> add m (Printf.sprintf "An alternative of {!%s.t}." e.mname)) (named c.uty))
            cs
      | _ -> ());
      match e.def with
      | Union u ->
          List.iter
            (fun c ->
              Option.iter
                (fun m -> add m (Printf.sprintf "Members specific to [%s = %S] in {!%s.t}." u.tag c.tag_value e.mname))
                c.case_module)
            u.cases
      | _ -> ())
    entries;
  Hashtbl.find_opt tbl

let generate ~title ~group (entries, ops, skipped) =
  let mli = Buffer.create 65536 and ml = Buffer.create 65536 in
  let fallback = fallback_docs entries ops in
  Printf.bprintf mli
    "(** %s\n\n\
    \    Bindings for the operations of the Cloudflare API group [%s].\n\n\
    \    Generated by [cfgen] from Cloudflare's OpenAPI specification; do not edit.%s%s *)\n\n"
    title group
    ("\n\n    Operations: "
    ^ String.concat ", " (List.map (fun op -> Printf.sprintf "{!val-%s}" op.fn) ops)
    ^ ".")
    (match skipped with
    | [] -> ""
    | l ->
        "\n\n    Not generated:\n    {ul\n"
        ^ String.concat ""
            (List.map
               (fun s ->
                 Printf.sprintf "     {- %s ([%s %s]): %s.}\n" s.sk_fn (String.uppercase_ascii s.sk_meth)
                   s.sk_path s.reason)
               l)
        ^ "    }");
  Buffer.add_string ml "(* Generated by cfgen; do not edit. *)\n\n[@@@warning \"-30\"]\n\n";
  Buffer.add_string mli "(** {1 Types} *)\n\n";
  List.iter (emit_entry ~fallback mli ml) entries;
  Buffer.add_string mli "(** {1 Operations}\n\n    Each function describes a request; run it with a transport. *)\n\n";
  List.iter (emit_op entries mli ml) ops;
  (Buffer.contents mli, Buffer.contents ml)
