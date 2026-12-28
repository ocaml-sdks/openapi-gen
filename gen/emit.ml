(** Emit an .mli (types, docs) and an .ml (types, jsont codecs, operations)
   from the normalised IR. *)

open Normalise

(* What emitting depends on besides the IR, passed along (the library has
   no global state: it is re-entrant, and exception-safe). *)
type env = {
  rt : string;
      (** the runtime module the generated code calls ([Profile.runtime]) *)
  canonical : string -> string option;
      (** the path odoc should show for a definition's module ([@canonical]),
          when it is not where the definition is (a module aliasing it) *)
  in_group : (string * string) list;
      (** while emitting the implementation of a group of mutually recursive
          definitions [M]: their [M_rec] modules, whose codec is [self],
          lazy *)
  bytes_codec : string option;
      (** the codec of [Prim Bytes] (cloudflare-gen-workers' [x-bytes]) *)
  patches : string -> bool;
      (** whether a module (as the code refers to it) has merge-patch items
          ([Normalise.patches]): emitted in its definition, taken by
          merge-patch operations and by the [patch] of records with a
          member of its type *)
  read_only : string -> string list list;
      (** the read-only paths of a module with merge-patch items
          ([Normalise.read_only]): what its [patch_of] leaves out *)
}

let env ?(canonical = fun _ -> None) ?bytes_codec ?(patches = fun _ -> false)
    ?(read_only = fun _ -> []) ~runtime () =
  { rt = runtime; canonical; in_group = []; bytes_codec; patches; read_only }

(* ---------------------------------------------------------------------- *)
(* Docs *)

let md s = Option.bind s Markdown_odoc.convert

let join_paragraphs l =
  match List.filter (( <> ) "") l with
  | [] -> None
  | l -> Some (String.concat "\n\n" l)

(* Pre-item doc: a doc comment when lexer-safe, otherwise an attribute that
   must be placed after the item. Returns (before, after). *)
let item_doc ~indent = function
  | None -> ("", "")
  | Some d when Markdown_odoc.comment_safe d ->
      (Printf.sprintf "%s(** %s *)\n" indent d, "")
  | Some d -> ("", Printf.sprintf "\n%s[@@ocaml.doc %S]" indent d)

(* Doc on a record field or constructor: placed after it. *)
let field_doc = function
  | None -> ("", "")
  | Some d when Markdown_odoc.comment_safe d ->
      ("", Printf.sprintf " (** %s *)" d)
  | Some d -> (Printf.sprintf " [@ocaml.doc %S]" d, "")

let example_doc = function
  | None -> None
  | Some (`String s) when String.length s <= 120 ->
      Some ("Example: " ^ Markdown_odoc.code_span s ^ ".")
  | Some j ->
      let s = Yojson.Safe.to_string j in
      if String.length s <= 120 then
        Some ("Example: " ^ Markdown_odoc.code_span s ^ ".")
      else None

let field_docs (f : field) =
  join_paragraphs
    (Option.to_list (md f.doc)
    @ Option.to_list (example_doc f.example)
    @ (if f.keeps_null then
         [
           Printf.sprintf
             "[Some None] is [null] (e.g. to clear it), [None] leaves it out. \
              [make] takes the value itself; to send [null], update the \
              record: [{ (make ...) with %s = Some None }]."
             f.name;
         ]
       else [])
    @ (match f.constant with
      | Some v ->
          [
            "Always "
            ^ Markdown_odoc.code_span (Yojson.Safe.to_string (`String v))
            ^ ": [make] sets it.";
          ]
      | None -> [])
    @ (match f.default with
      | Some d ->
          [
            "Default: "
            ^ Markdown_odoc.code_span (Yojson.Safe.to_string d.json)
            ^ ".";
          ]
      | None -> [])
    @ if f.deprecated then [ "{b Deprecated.}" ] else [])

(* ---------------------------------------------------------------------- *)
(* Types and codecs *)

(* The [_rec] module of a group member (a name no other module has). *)
let rec_name env m =
  match List.assoc_opt m env.in_group with Some r -> r | None -> m ^ "_rec"

let rec ty_s env = function
  | Prim String -> "string"
  | Prim Int -> "int"
  | Prim Int64 -> "int64"
  | Prim Float -> "float"
  | Prim Bool -> "bool"
  | Prim Json -> "Jsont.json"
  | Prim Bytes -> "string"
  | Prim (Scalar s) -> s.ocaml
  | Named m when List.mem_assoc m env.in_group -> rec_name env m ^ ".t"
  | Named m -> m ^ ".t"
  | List t -> ty_atom env t ^ " list"
  | Map t -> ty_atom env t ^ " " ^ env.rt ^ ".String_map.t"
  | Nullable t -> ty_atom env t ^ " option"
  | Self -> "t"

and ty_atom env t =
  match t with
  | List _ | Map _ | Nullable _ -> "(" ^ ty_s env t ^ ")"
  | _ -> ty_s env t

let rec codec ?(self = "(Jsont.rec' self)") env = function
  | Prim String -> "Jsont.string"
  | Prim Int -> "Jsont.int"
  | Prim Int64 -> env.rt ^ ".int64"
  | Prim Float -> "Jsont.number"
  | Prim Bool -> "Jsont.bool"
  | Prim Json -> "Jsont.json"
  | Prim Bytes -> (
      match env.bytes_codec with
      | Some c -> c
      | None ->
          invalid_arg "Emit: bytes without a codec (Emit.env ~bytes_codec)")
  | Prim (Scalar s) -> s.codec
  | Named m when List.mem_assoc m env.in_group ->
      "(Jsont.rec' " ^ rec_name env m ^ ".self)"
  | Named m -> m ^ ".jsont"
  | List t -> "(Jsont.list " ^ codec ~self env t ^ ")"
  | Map t -> "(Jsont.Object.as_string_map " ^ codec ~self env t ^ ")"
  | Nullable t -> "(Jsont.option " ^ codec ~self env t ^ ")"
  | Self -> self

(* The value a required member decodes to when it is null or absent
   (Go SDK behaviour). Named types (records, unions, enums) have none: they
   stay strict. *)
let zero env = function
  | Prim String -> Some "\"\""
  | Prim Int -> Some "0"
  | Prim Int64 -> Some "0L"
  | Prim Float -> Some "0."
  | Prim Bool -> Some "false"
  | Prim Bytes -> Some "\"\""
  | Prim (Scalar s) -> s.zero
  | List _ -> Some "[]"
  | Map _ -> Some (env.rt ^ ".String_map.empty")
  | Prim Json | Named _ | Self | Nullable _ -> None

(* A scalar without zero value (a date): its members are options, even
   required ones, decoded by [optional] (null and "" are None), except in
   form bodies (see [plain]). *)
let no_zero = function Prim (Scalar { zero = None; _ }) -> true | _ -> false

(* What an absent member stands for ([field.absent]), as code. *)
let absent_value env (f : field) =
  match (f.absent, f.ty) with
  | Some Zero, t -> zero env t
  | Some (First_value c), (Named _ as t) ->
      let t = ty_s env t in
      Some (String.sub t 0 (String.length t - 2) ^ "." ^ c)
  | Some (First_value _), _ | None, _ -> None

(* A required member's default ([field.default]), as code: [None] for an
   object or array in a group of mutually recursive definitions, whose
   codecs are not ready when the group's are built. *)
let default_code env ~recursive (f : field) =
  match f.default with
  | Some { value = Literal c; _ } -> Some c
  | Some { value = Constructor c; _ } ->
      let t = ty_s env f.ty in
      Some (String.sub t 0 (String.length t - 2) ^ "." ^ c)
  | Some { value = Decoded; json } when not recursive ->
      Some
        (Printf.sprintf "(%s.default_exn %s %S)" env.rt (codec env f.ty)
           (Yojson.Safe.to_string json))
  | Some { value = Decoded; _ } | None -> None

(* A member of plain type, not an option: one whose absence stands for a
   value ([absent_value]), or one required and not nullable; if a scalar
   without zero value, only in a form body ([form]), which is never
   decoded. (A JSON type sent in requests may be decoded from responses
   too: Cloudflare's Spectrum applications, created_on.) *)
let plain env ?(form = false) (f : field) =
  absent_value env f <> None
  || f.required && (not f.nullable)
     && ((not (no_zero f.ty)) || (form && not f.read_only))

let field_ty env ?form (f : field) =
  if plain env ?form f then ty_s env f.ty
  else if f.keeps_null then ty_atom env f.ty ^ " option option"
  else ty_atom env f.ty ^ " option"

(* The codec of a member that is an option. *)
let option_codec env t =
  if no_zero t then Printf.sprintf "(%s.optional %s)" env.rt (codec env t)
  else "(Jsont.option " ^ codec env t ^ ")"

(* The codec of a [null] alternative ([alternative.null]): present (as
   [null], or any value), [Some ()]; sent as [null]. *)
let null_codec =
  "(Jsont.any ~kind:\"null\" ~dec_null:(Jsont.null (Stdlib.Option.Some ())) \
   ~dec_string:(Jsont.map ~dec:(fun _ -> Stdlib.Option.Some ()) Jsont.string) \
   ~enc:(fun _ -> Jsont.null (Stdlib.Option.Some ())) ())"

let rec field_mem env ?(recursive = false) (f : field) =
  match f.alternative with
  | Some a ->
      (* An alternative: decoded as an option, sent if it is the group's. *)
      let project =
        if a.null then
          Printf.sprintf "Stdlib.Option.Some %s -> Stdlib.Option.Some ()"
            a.constr
        else
          Printf.sprintf "Stdlib.Option.Some (%s v) -> Stdlib.Option.Some v"
            a.constr
      in
      Printf.sprintf
        "    |> Jsont.Object.mem %S %s ~dec_absent:Stdlib.Option.None \
         ~enc_omit:Stdlib.Option.is_none\n\
        \         ~enc:(fun (r : t) -> match r.%s with %s | _ -> \
         Stdlib.Option.None)\n"
        f.json_name
        (if a.null then null_codec else option_codec env f.ty)
        a.label project
  | None -> field_mem_plain env ~recursive f

and field_mem_plain env ~recursive (f : field) =
  match absent_value env f with
  | Some z ->
      (* Absent and the value it stands for are the same: not sent. *)
      Printf.sprintf
        "    |> Jsont.Object.mem %S (%s.lenient %s %s) ~dec_absent:%s \
         ~enc_omit:(fun v -> v = %s)\n\
        \         ~enc:(fun (r : t) -> r.%s)\n"
        f.json_name env.rt z (codec env f.ty) z z f.name
  | None -> (
      match (default_code env ~recursive f, f.default) with
      | Some _, Some { value = Decoded; json }
        when plain env f && not f.read_only ->
          let j = Yojson.Safe.to_string json in
          (* An object's default, decoded once: if it does not decode, absence
         is an error, as for a member without default. *)
          Printf.sprintf
            "    |> (match %s.default_value %s %S with\n\
            \        | Stdlib.Option.Some d -> Jsont.Object.mem %S %s \
             ~dec_absent:d ~enc:(fun (r : t) -> r.%s)\n\
            \        | Stdlib.Option.None -> Jsont.Object.mem %S %s ~enc:(fun \
             (r : t) -> r.%s))\n"
            env.rt (codec env f.ty) j f.json_name (codec env f.ty) f.name
            f.json_name (codec env f.ty) f.name
      | Some d, _ when plain env f && not f.read_only -> (
          (* Absent, the default; always sent. *)
          match zero env f.ty with
          | Some _ ->
              Printf.sprintf
                "    |> Jsont.Object.mem %S (%s.lenient %s %s) ~dec_absent:%s\n\
                \         ~enc:(fun (r : t) -> r.%s)\n"
                f.json_name env.rt d (codec env f.ty) d f.name
          | None ->
              Printf.sprintf
                "    |> Jsont.Object.mem %S %s ~dec_absent:%s ~enc:(fun (r : \
                 t) -> r.%s)\n"
                f.json_name (codec env f.ty) d f.name)
      | _ ->
          if plain env f then
            match zero env f.ty with
            | Some z ->
                (* A member the server sets is not sent while it holds the zero
           value that [make] gives it. *)
                Printf.sprintf
                  "    |> Jsont.Object.mem %S (%s.lenient %s %s) \
                   ~dec_absent:%s%s\n\
                  \         ~enc:(fun (r : t) -> r.%s)\n"
                  f.json_name env.rt z (codec env f.ty) z
                  (if f.read_only && f.sent then
                     Printf.sprintf " ~enc_omit:(fun v -> v = %s)" z
                   else "")
                  f.name
            | None ->
                Printf.sprintf
                  "    |> Jsont.Object.mem %S %s ~enc:(fun (r : t) -> r.%s)\n"
                  f.json_name (codec env f.ty) f.name
          else if f.required && not (no_zero f.ty) then
            Printf.sprintf
              "    |> Jsont.Object.mem %S (Jsont.option %s) \
               ~dec_absent:Stdlib.Option.None\n\
              \         ~enc:(fun (r : t) -> r.%s)\n"
              f.json_name (codec env f.ty) f.name
          else if f.keeps_null then
            (* Optional and nullable, in a type sent in requests: absent is None,
       null is Some None. *)
            Printf.sprintf
              "    |> Jsont.Object.mem %S (%s.nullable %s) \
               ~dec_absent:Stdlib.Option.None ~enc_omit:Stdlib.Option.is_none\n\
              \         ~enc:(fun (r : t) -> r.%s)\n"
              f.json_name env.rt (codec env f.ty) f.name
          else
            (* Optional: accept both an absent member and null. *)
            Printf.sprintf
              "    |> Jsont.Object.mem %S %s ~dec_absent:Stdlib.Option.None \
               ~enc_omit:Stdlib.Option.is_none\n\
              \         ~enc:(fun (r : t) -> r.%s)\n"
              f.json_name (option_codec env f.ty) f.name)

(* A record's fields, its groups of alternatives ([field.alternative]) as
   one item each, where their first member is. *)
type item = Plain_field of field | Group of alternative * field list

let items fields =
  let label (f : field) =
    Option.map (fun (a : alternative) -> a.label) f.alternative
  in
  let seen = ref [] in
  List.filter_map
    (fun (f : field) ->
      match f.alternative with
      | None -> Some (Plain_field f)
      | Some (a : alternative) when List.mem a.label !seen -> None
      | Some a ->
          seen := a.label :: !seen;
          Some (Group (a, List.filter (fun g -> label g = Some a.label) fields)))
    fields

let groups fields =
  List.filter_map
    (function Group (a, ms) -> Some (a, ms) | Plain_field _ -> None)
    (items fields)

let constr (f : field) = (Option.get f.alternative).constr

let is_null (f : field) =
  match f.alternative with Some a -> a.null | None -> false

let group_doc (a : alternative) ms =
  Printf.sprintf "At most one of %s (group %s): see {!type-%s}."
    (String.concat ", "
       (List.map (fun (f : field) -> Markdown_odoc.code_span f.json_name) ms))
    (Markdown_odoc.code_span a.group)
    a.type_name

(* The variant types of the groups, after the record's type ([and]: an
   alternative may be of the record's type). *)
let group_types env ?(docs = false) b fields =
  List.iter
    (fun ((a : alternative), ms) ->
      Printf.bprintf b "\n  and %s =\n" a.type_name;
      List.iter
        (fun (f : field) ->
          let attr, comment =
            if docs then
              field_doc
                (Some
                   (Markdown_odoc.code_span f.json_name
                   ^ match field_docs f with Some d -> ": " ^ d | None -> "."))
            else ("", "")
          in
          if is_null f then
            Printf.bprintf b "    | %s%s%s\n" (constr f) attr comment
          else
            Printf.bprintf b "    | %s of %s%s%s\n" (constr f) (ty_s env f.ty)
              attr comment)
        ms)
    (groups fields)

let record_type_mli env b fields extra =
  Buffer.add_string b "  type t = {\n";
  List.iter
    (function
      | Plain_field f ->
          let attr, comment = field_doc (field_docs f) in
          Printf.bprintf b "    %s : %s%s;%s\n" f.name (field_ty env f) attr
            comment
      | Group (a, ms) ->
          let attr, comment = field_doc (Some (group_doc a ms)) in
          Printf.bprintf b "    %s : %s option%s;%s\n" a.label a.type_name attr
            comment)
    (items fields);
  Buffer.add_string b extra;
  Buffer.add_string b "  }\n";
  group_types env ~docs:true b fields;
  if groups fields <> [] then Buffer.add_string b "\n"

let record_type_ml env b fields extra =
  Buffer.add_string b "  type t = {\n";
  List.iter
    (function
      | Plain_field f ->
          Printf.bprintf b "    %s : %s;\n" f.name (field_ty env f)
      | Group (a, _) ->
          Printf.bprintf b "    %s : %s option;\n" a.label a.type_name)
    (items fields);
  Buffer.add_string b extra;
  Buffer.add_string b "  }\n";
  group_types env b fields

(* The decoder's function: one argument per member (alternatives
   included); a group is its first alternative present, in the members'
   order (a value with several is invalid, the others are dropped). *)
let constructor_fun fields extra =
  let names = List.map (fun (f : field) -> f.name) fields @ extra in
  let record =
    List.map
      (function
        | Plain_field f -> f.name
        | Group (a, ms) ->
            Printf.sprintf "%s = Stdlib.List.find_map Stdlib.Fun.id [ %s ]"
              a.label
              (String.concat "; "
                 (List.map
                    (fun (f : field) ->
                      if is_null f then
                        Printf.sprintf "Stdlib.Option.map (fun () -> %s) %s"
                          (constr f) f.name
                      else
                        Printf.sprintf "Stdlib.Option.map (fun v -> %s v) %s"
                          (constr f) f.name)
                    ms)))
      (items fields)
    @ extra
  in
  Printf.sprintf "(fun %s -> { %s })"
    (if names = [] then "()" else String.concat " " names)
    (String.concat "; " record)

let jsont_doc = "  val jsont : t Jsont.t\n  (** JSON codec. *)\n"

(* Form bodies: one record field per part (or per name/value pair). *)

let mp env () = env.rt ^ ".Multipart"

let part_ty env ~urlencoded ((f : field), kind) =
  match kind with
  | Text | Json_part | Deep_part -> field_ty env ~form:true f
  | File ->
      let t = if urlencoded then "string" else mp env () ^ ".file" in
      if f.required && not f.nullable then t else t ^ " option"
  | Files | Files_by_filename | Files_indexed ->
      (if urlencoded then "string" else mp env () ^ ".file") ^ " list"

let named_ty env ~urlencoded =
  if urlencoded then "(string * string) list" else mp env () ^ ".part list"

let part_doc ~urlencoded ((f : field), kind) =
  let n = Markdown_odoc.code_span f.json_name in
  let what =
    match (kind, urlencoded) with
    | Text, false -> Printf.sprintf "Text part %s." n
    | Json_part, false -> Printf.sprintf "JSON part %s ([application/json])." n
    | File, false -> Printf.sprintf "File part %s." n
    | Files, false -> Printf.sprintf "File parts, one per file, all named %s." n
    | Files_by_filename, false ->
        Printf.sprintf
          "File parts, one per file, each named by its filename (or %s if it \
           has none). Give each file the filename that references it."
          n
    | Files_indexed, false ->
        Printf.sprintf
          "File parts, one per file, named %s with the file's index: [%s[0]], \
           [%s[1]]..."
          n f.json_name f.json_name
    | (Text | File), true -> Printf.sprintf "Field %s." n
    | Json_part, true -> Printf.sprintf "Field %s, as JSON text." n
    | Deep_part, true ->
        Printf.sprintf "Fields %s[...], in the deepObject style." n
    | Deep_part, false ->
        Printf.sprintf "Text parts %s[...], in the deepObject style." n
    | (Files | Files_by_filename), true ->
        Printf.sprintf "Field %s, repeated." n
    | Files_indexed, true -> Printf.sprintf "Fields %s[0], %s[1]..." n n
  in
  (* Examples of files are curl syntax ("@document.pdf"): leave them out. *)
  let f =
    match kind with
    | File | Files | Files_by_filename | Files_indexed ->
        { f with example = None }
    | _ -> f
  in
  join_paragraphs (what :: Option.to_list (field_docs f))

let named_doc ~urlencoded (f : field) =
  join_paragraphs
    ((if urlencoded then "Fields with any names: (name, value)."
      else "Parts with any names: (part name, contents).")
    :: Option.to_list (md f.doc))

let text_conv env ty v =
  match ty with
  | Prim Int -> Printf.sprintf "(Stdlib.string_of_int %s)" v
  | Prim Int64 -> Printf.sprintf "(Stdlib.Int64.to_string %s)" v
  | Prim Float -> Printf.sprintf "(%s.Query.float %s)" env.rt v
  | Prim Bool -> Printf.sprintf "(Stdlib.string_of_bool %s)" v
  | Prim (Scalar s) -> Printf.sprintf "(%s %s)" s.to_text v
  | Named m -> Printf.sprintf "(%s.to_string %s)" m v
  | _ -> v

(* The code of a field's parts, a list. *)
let part_code env ~urlencoded ((f : field), kind) =
  let one v =
    match (kind, urlencoded) with
    | Text, false ->
        Printf.sprintf "%s.text %S %s" (mp env ()) f.json_name
          (text_conv env f.ty v)
    | Text, true -> Printf.sprintf "(%S, %s)" f.json_name (text_conv env f.ty v)
    | Json_part, false ->
        Printf.sprintf "%s.json %S %s %s" (mp env ()) f.json_name
          (codec env f.ty) v
    | Json_part, true ->
        Printf.sprintf "(%S, %s.Query.json %s %s)" f.json_name env.rt
          (codec env f.ty) v
    | _ -> Printf.sprintf "(%S, %s)" f.json_name v
  in
  let r = "r." ^ f.name in
  match kind with
  | Files_by_filename when not urlencoded ->
      Printf.sprintf "Stdlib.List.map (%s.by_filename %S) %s" (mp env ())
        f.json_name r
  | Files | Files_by_filename ->
      Printf.sprintf "Stdlib.List.map (fun v -> %s) %s" (one "v") r
  | Files_indexed ->
      Printf.sprintf
        "Stdlib.List.mapi (fun i v -> (%S ^ \"[\" ^ Stdlib.string_of_int i ^ \
         \"]\", v)) %s"
        f.json_name r
  | Deep_part ->
      let pairs =
        if not (plain env ~form:true f) then
          Printf.sprintf "%s.Query.opt_deep %S %s %s" env.rt f.json_name
            (codec env f.ty) r
        else
          Printf.sprintf "%s.Query.deep %S %s %s" env.rt f.json_name
            (codec env f.ty) r
      in
      (* In a multipart body, a text part for each pair. *)
      if urlencoded then pairs
      else
        Printf.sprintf "Stdlib.List.map (fun (k, v) -> %s.text k v) (%s)"
          (mp env ()) pairs
  | Text | Json_part | File ->
      if
        not
          (match kind with
          | File -> f.required && not f.nullable
          | _ -> plain env ~form:true f)
      then
        Printf.sprintf "(match %s with Some v -> [ %s ] | None -> [])" r
          (one "v")
      else Printf.sprintf "[ %s ]" (one r)

let emit_parts env mli ml ~urlencoded parts named =
  Buffer.add_string mli "  type t = {\n";
  Buffer.add_string ml "  type t = {\n";
  List.iter
    (fun (((f : field), _) as p) ->
      let attr, comment = field_doc (part_doc ~urlencoded p) in
      Printf.bprintf mli "    %s : %s%s;%s\n" f.name
        (part_ty env ~urlencoded p)
        attr comment;
      Printf.bprintf ml "    %s : %s;\n" f.name (part_ty env ~urlencoded p))
    parts;
  Option.iter
    (fun (f : field) ->
      let attr, comment = field_doc (named_doc ~urlencoded f) in
      Printf.bprintf mli "    %s : %s%s;%s\n" f.name (named_ty env ~urlencoded)
        attr comment;
      Printf.bprintf ml "    %s : %s;\n" f.name (named_ty env ~urlencoded))
    named;
  Buffer.add_string mli "  }\n";
  Buffer.add_string ml "  }\n";
  let fn, ty =
    if urlencoded then ("to_form", "(string * string) list")
    else ("to_parts", mp env () ^ ".part list")
  in
  Printf.bprintf mli "\n  val %s : t -> %s\n  (** The %s. *)\n" fn ty
    (if urlencoded then "name/value pairs, in the order of the fields"
     else "parts: text and JSON parts first, then files");
  (* Fields before files, as some servers require (and as wrangler and
     browsers do with forms whose file inputs come last). *)
  let fields, files =
    List.partition
      (fun (_, k) -> k = Text || k = Json_part || k = Deep_part)
      parts
  in
  Printf.bprintf ml
    "\n  let %s (r : t) =\n    Stdlib.List.concat\n      [\n%s      ]\n" fn
    (String.concat ""
       (List.map
          (fun p -> "        " ^ part_code env ~urlencoded p ^ ";\n")
          (if urlencoded then parts else fields @ files)
       @ Option.to_list
           (Option.map (fun (f : field) -> "        r." ^ f.name ^ ";\n") named)
       ))

let parts_intro ~urlencoded =
  if urlencoded then
    "Sent as [application/x-www-form-urlencoded]: one name/value pair per \
     field; an absent optional field is left out."
  else
    "Sent as [multipart/form-data]: one part per field, named after it (unless \
     stated otherwise), text and JSON parts before files; an absent optional \
     field sends no part, an empty list none."

(* [make]: a record from labelled arguments, optional ones for the members
   that may be absent (and for required ones the server sets, [readOnly],
   which default to their zero value). *)
type make_arg =
  | Required of string
  | Optional of string
  | Defaulted of string * string
  | Some_value of string
      (** optional, the field an [option option]: [Some v] is [Some (Some v)] *)
  | Fixed of string  (** a constant: no argument, the field set to this value *)

let make_args env (e : entry) =
  let recursive = e.recursive <> [] in
  let field ?form (f : field) =
    match (absent_value env f, f.constant, default_code env ~recursive f) with
    | Some z, _, _ -> (f.name, Defaulted (ty_s env f.ty, z))
    | None, Some v, _ when plain env ?form f && not f.read_only ->
        (f.name, Fixed (Printf.sprintf "%S" v))
    | None, _, Some d when plain env ?form f && not f.read_only ->
        (f.name, Defaulted (ty_s env f.ty, d))
    | None, _, _ ->
        if plain env ?form f then
          match (f.read_only, zero env f.ty) with
          | true, Some z -> (f.name, Defaulted (ty_s env f.ty, z))
          | _ -> (f.name, Required (ty_s env f.ty))
        else if f.keeps_null then (f.name, Some_value (ty_s env f.ty))
        else (f.name, Optional (ty_s env f.ty))
  in
  match e.def with
  | Record fields ->
      Some
        (List.map
           (function
             | Plain_field f -> field f
             | Group (a, _) -> (a.label, Optional a.type_name))
           (items fields))
  | Union { common; tag_field; _ } ->
      Some (List.map field common @ [ (tag_field, Required "case") ])
  | Parts { urlencoded; parts; named } ->
      let file = if urlencoded then "string" else mp env () ^ ".file" in
      Some
        (List.map
           (fun (((f : field), kind) as p) ->
             match kind with
             | Text | Json_part | Deep_part -> field ~form:true f
             | File ->
                 if f.required && not f.nullable then (f.name, Required file)
                 else (f.name, Optional file)
             | Files | Files_by_filename | Files_indexed ->
                 (f.name, Defaulted (part_ty env ~urlencoded p, "[]")))
           parts
        @ Option.to_list
            (Option.map
               (fun (f : field) ->
                 (f.name, Defaulted (named_ty env ~urlencoded, "[]")))
               named))
  | Enum _ | Int_enum _ | Opaque _ | Untagged _ | Variant _ | Alias _ -> None

(* The accessors of the members that every alternative of a [Variant] has:
   [Other j]'s is decoded from [j], with a record of those members. *)
let accessors_mli env (e : entry) =
  match e.def with
  | Variant { shared; _ } ->
      String.concat ""
        (List.map
           (fun (f : field) ->
             let doc =
               Option.get
                 (join_paragraphs
                    (Printf.sprintf
                       "The member %s, which every alternative has. For [Other \
                        j], it is decoded from [j]: raises [Jsont.Error] if it \
                        cannot be."
                       (Markdown_odoc.code_span f.json_name)
                    :: (Option.to_list (md f.doc)
                       @ Option.to_list (example_doc f.example))))
             in
             Printf.sprintf "\n  val %s : t -> %s\n%s\n" f.name (field_ty env f)
               (if Markdown_odoc.comment_safe doc then
                  Printf.sprintf "  (** %s *)" doc
                else Printf.sprintf "  [@@ocaml.doc %S]" doc))
           shared)
  | _ -> ""

let accessors_ml env (e : entry) =
  match e.def with
  | Variant { shared = _ :: _ as shared; cases; _ } ->
      let b = Buffer.create 256 in
      Buffer.add_string b "\n  module Shared__ = struct\n";
      record_type_ml env b shared "";
      Printf.bprintf b
        "\n\
        \    let jsont =\n\
        \      Jsont.rec'\n\
        \        (lazy\n\
        \          (Jsont.Object.map ~kind:%S %s\n"
        e.mname
        (constructor_fun shared []);
      List.iter (fun f -> Buffer.add_string b (field_mem env f)) shared;
      Buffer.add_string b
        "    |> Jsont.Object.skip_unknown |> Jsont.Object.finish))\n  end\n";
      List.iter
        (fun (f : field) ->
          Printf.bprintf b "\n  let %s = function\n" f.name;
          List.iter
            (fun c ->
              if c.case_module <> None then
                Printf.bprintf b "    | %s x -> x.%s\n" c.constr f.name)
            cases;
          Printf.bprintf b
            "    | Other j -> (%s.Tagged.case Shared__.jsont j).%s\n" env.rt
            f.name;
          ())
        shared;
      Buffer.contents b
  | _ -> ""

let make_mli env (e : entry) =
  match make_args env e with
  | None | Some [] -> ""
  | Some args ->
      Printf.sprintf
        "\n\
        \  val make :\n\
         %s    unit ->\n\
        \    t\n\
        \  (** A {!type-t}, from its fields. *)\n"
        (String.concat ""
           (List.map
              (fun (n, a) ->
                match a with
                | Required t -> Printf.sprintf "    %s:%s ->\n" n t
                | Optional t | Defaulted (t, _) | Some_value t ->
                    Printf.sprintf "    ?%s:%s ->\n" n t
                | Fixed _ -> "")
              args))

let make_ml env (e : entry) =
  match make_args env e with
  | None | Some [] -> ""
  | Some args ->
      Printf.sprintf "\n  let make %s () = { %s }\n"
        (String.concat " "
           (List.filter_map
              (fun (n, a) ->
                match a with
                | Required _ -> Some ("~" ^ n)
                | Optional _ | Some_value _ -> Some ("?" ^ n)
                | Defaulted (_, z) -> Some (Printf.sprintf "?(%s = %s)" n z)
                | Fixed _ -> None)
              args))
        (String.concat "; "
           (List.map
              (fun (n, a) ->
                match a with
                | Some_value _ ->
                    Printf.sprintf
                      "%s = Stdlib.Option.map Stdlib.Option.some %s" n n
                | Fixed v -> Printf.sprintf "%s = %s" n v
                | Required _ | Optional _ | Defaulted _ -> n)
              args))

(* Merge patches (RFC 7396): the items of a record's module that
   [env.patches] selects (see [Normalise.patches]), after its [make]: the
   patch type (JSON, abstract outside), its codec, a constructor taking
   each member not read-only, and [patch_of], the difference of two
   records. A nested record with patches takes its patch; a map has its
   entries set or removed one by one; anything else (a list included) is
   given whole. *)
let has_patch env (e : entry) =
  match e.def with Record _ -> env.patches e.mname | _ -> false

(* Each argument of [patch]: its name, its type (in the interface), and the
   member's code (in the implementation, where the codec of a nested patch
   of the same group of mutually recursive definitions is [Jsont.json]: its
   [patch_jsont] may not be defined yet). In code, the codec of the type
   itself is [jsont'], bound to [jsont] before the arguments, which may be
   named [jsont] or [self] (no member's name has a quote). *)
let rec patch_args env (e : entry) =
  let fields = match e.def with Record fs -> fs | _ -> [] in
  List.concat_map
    (function
      | Plain_field f -> if f.read_only then [] else patch_field env f
      | Group (a, ms) ->
          (* A group: [Some (Some c)] sets [c]'s member, the others [null]
             (as [patch_of] does); [Some None] all [null]. An alternative is
             given whole. Read-only alternatives are left out (a read-only
             [c] only removes the others); the group, if all are. *)
          let ms = List.filter (fun (f : field) -> not f.read_only) ms in
          if ms = [] then []
          else
            [
              ( a.label,
                a.type_name,
                String.concat ";\n      "
                  (List.map
                     (fun (f : field) ->
                       let c, pat =
                         if f.alternative <> None && is_null f then
                           ( "(Jsont.null ())",
                             Printf.sprintf "%s -> Stdlib.Option.Some ()"
                               (constr f) )
                         else
                           ( codec ~self:"jsont'" env f.ty,
                             Printf.sprintf "%s v -> Stdlib.Option.Some v"
                               (constr f) )
                       in
                       Printf.sprintf
                         "%s.Patch.value %S %s\n\
                         \        (Stdlib.Option.map (fun g -> \
                          Stdlib.Option.bind g (function %s | _ -> \
                          Stdlib.Option.None)) %s)"
                         env.rt f.json_name c pat a.label)
                     ms) );
            ])
    (items fields)

and patch_field env (f : field) =
  List.map
    (fun (f : field) ->
      let value t c =
        ( f.name,
          t,
          Printf.sprintf "%s.Patch.value %S %s %s" env.rt f.json_name c f.name
        )
      in
      match f.ty with
      | Self -> value "patch" "Jsont.json"
      | Named n when env.patches n ->
          value (n ^ ".patch")
            (if List.mem_assoc n env.in_group then "Jsont.json"
             else n ^ ".patch_jsont")
      | Map v ->
          (* An entry [null] is removed: a map whose values may be [null]
             takes the same options. *)
          let v = match v with Nullable t -> t | t -> t in
          ( f.name,
            Printf.sprintf "%s option %s.String_map.t" (ty_atom env v) env.rt,
            Printf.sprintf "%s.Patch.map %S %s %s" env.rt f.json_name
              (codec ~self:"jsont'" env v)
              f.name )
      | t -> value (ty_s env t) (codec ~self:"jsont'" env t))
    [ f ]

(* Whether [patch]'s code needs the type's own codec ([jsont']). *)
let patch_self (e : entry) =
  let rec self = function
    | Self -> true
    | List t | Map t | Nullable t -> self t
    | Prim _ | Named _ -> false
  in
  match e.def with
  | Record fs ->
      List.exists
        (fun (f : field) ->
          (not f.read_only)
          && (f.ty <> Self || f.alternative <> None)
          && self f.ty)
        fs
  | _ -> false

(* [patch_of]'s [~omit] argument: the read-only paths, as an OCaml
   literal, or nothing when there are none. *)
let patch_omit env (e : entry) =
  match env.read_only e.mname with
  | [] -> ""
  | paths ->
      Printf.sprintf "~omit:[ %s ] "
        (String.concat "; "
           (List.map
              (fun p ->
                "[ "
                ^ String.concat "; " (List.map (Printf.sprintf "%S") p)
                ^ " ]")
              paths))

let patch_mli env (e : entry) =
  if not (has_patch env e) then ""
  else
    Printf.sprintf
      "\n\
      \  type patch = private Jsont.json\n\
      \  (** A JSON merge patch (RFC 7396) of a {!type-t}. *)\n\n\
      \  val patch_jsont : patch Jsont.t\n\
      \  (** JSON codec of patches. *)\n\n\
      \  val patch :\n\
       %s    unit ->\n\
      \    patch\n\
      \  (** [Some v] sets a member, [None] removes it (sent as [null]; a \
       request, which some servers ignore, or honour only for a zero value), \
       one left out is unchanged; a nested object takes its own patch, a map \
       has its entries set ([Some v]) or removed ([None]) one by one, an array \
       is replaced whole. Read-only members are left out. A nested patch is \
       sent even when empty: [{}] creates the member if it is absent. \
       [patch_of] on the outer record leaves out the nested records that have \
       not changed.%s *)\n\n\
      \  val patch_of : ?before:t -> t -> patch\n\
      \  (** [patch_of ~before after]: the patch turning [before] into [after] \
       ([%s.Patch.diff]), [after] being a changed copy of [before]: a member \
       [after] lacks is removed (a record built from scratch removes \
       everything it does not have). Without [before], the members [after] \
       has, set. Read-only members are left out, nested ones too. *)\n"
      (String.concat ""
         (List.map
            (fun (n, t, _) ->
              Printf.sprintf "    ?%s:%s option ->\n" n
                (if String.contains t ' ' then "(" ^ t ^ ")" else t))
            (patch_args env e)))
      (if groups (match e.def with Record fs -> fs | _ -> []) = [] then ""
       else
         " A group of alternatives takes one ([Some (Some c)]: its member set, \
          given whole, the others removed) or none ([Some None]: all removed).")
      env.rt

let patch_ml env (e : entry) =
  if not (has_patch env e) then ""
  else
    let args = patch_args env e in
    Printf.sprintf
      "\n\
      \  type patch = Jsont.json\n\n\
      \  let patch_jsont = Jsont.json\n\n\
      \  let patch %s\n\
      \    %s.Patch.make [\n\
       %s    ]\n\n\
      \  let patch_of ?before after = %s.Patch.diff %sjsont ?before after\n"
      (let params =
         String.concat "" (List.map (fun (n, _, _) -> "?" ^ n ^ " ") args)
         ^ "()"
       in
       if patch_self e then
         Printf.sprintf "=\n    let jsont' = jsont in\n    fun %s ->" params
       else params ^ " =")
      env.rt
      (String.concat ""
         (List.map (fun (_, _, c) -> Printf.sprintf "      %s;\n" c) args))
      env.rt (patch_omit env e)

(* Does a definition refer to itself? *)
let recursive (e : entry) =
  let rec self = function
    | Self -> true
    | List t | Map t | Nullable t -> self t
    | Prim _ | Named _ -> false
  in
  let fields = List.exists (fun (f : field) -> self f.ty) in
  match e.def with
  | Record fs -> fields fs
  | Union { common; _ } -> fields common
  | Untagged cases -> List.exists (fun c -> self c.uty) cases
  | Enum _ | Int_enum _ | Opaque _ | Parts _ | Variant _ | Alias _ -> false

(* The constants and defaults that an entry's code uses, so that its docs
   say what it does: none for a member the server sets ([readOnly]), which
   requests leave out while it holds its zero value, and no object's
   default in a group of mutually recursive definitions, whose codecs are
   not ready when the group's are built. *)
let settle (e : entry) =
  let field (f : field) =
    if f.read_only then { f with constant = None; default = None }
    else
      match f.default with
      | Some { value = Decoded; _ } when e.recursive <> [] ->
          { f with default = None }
      | _ -> f
  in
  match e.def with
  | Record fs -> { e with def = Record (List.map field fs) }
  | Union u ->
      { e with def = Union { u with common = List.map field u.common } }
  | Parts p ->
      {
        e with
        def =
          Parts { p with parts = List.map (fun (f, k) -> (field f, k)) p.parts };
      }
  | Enum _ | Int_enum _ | Opaque _ | Untagged _ | Variant _ | Alias _ -> e

let emit_entry env ?(first_in_group = true) ~fallback mli module_ml (e : entry)
    =
  let e = settle e in
  (* The codec of a recursive type is [jsont = Lazy.force self], [self]
     being the codec built lazily, which can refer to itself. *)
  let ml = Buffer.create 4096 in
  let doc = match md e.doc with Some d -> Some d | None -> fallback e.mname in
  let doc =
    join_paragraphs
      (Option.to_list doc
      @ Option.to_list
          (Option.map (( ^ ) "@canonical ") (env.canonical e.mname)))
  in
  let doc =
    match e.def with
    | Parts { urlencoded; _ } ->
        join_paragraphs (Option.to_list doc @ [ parts_intro ~urlencoded ])
    | _ -> doc
  in
  let before, after = item_doc ~indent:"" doc in
  Buffer.add_string mli before;
  match e.def with
  | Alias target ->
      Printf.bprintf mli "module %s = %s%s\n\n" e.mname target after;
      Printf.bprintf module_ml "module %s = %s\n\n" e.mname target
  | _ ->
      Printf.bprintf mli "%s %s : sig\n"
        (if e.recursive = [] then "module"
         else if first_in_group then "module rec"
         else "and")
        e.mname;
      Printf.bprintf ml "module %s = struct\n" e.mname;
      (match e.def with
      | Record fields ->
          record_type_mli env mli fields "";
          record_type_ml env ml fields "";
          Buffer.add_string mli jsont_doc;
          Printf.bprintf ml "  let jsont =\n    Jsont.Object.map ~kind:%S %s\n"
            e.mname
            (constructor_fun fields []);
          List.iter
            (fun f ->
              Buffer.add_string ml
                (field_mem env ~recursive:(e.recursive <> []) f))
            fields;
          Buffer.add_string ml
            "    |> Jsont.Object.skip_unknown |> Jsont.Object.finish\n"
      | Enum values ->
          let decl =
            String.concat ""
              (List.map (fun v -> "    | " ^ v.value_constr ^ "\n") values)
          in
          let decl_mli =
            String.concat ""
              (List.map
                 (fun v ->
                   let doc =
                     join_paragraphs
                       (Option.to_list (md v.value_doc)
                       @
                       if v.value_deprecated then [ "{b Deprecated.}" ] else []
                       )
                   in
                   let attr, comment = field_doc doc in
                   "    | " ^ v.value_constr ^ attr ^ comment ^ "\n")
                 values)
          in
          Printf.bprintf mli
            "  type t =\n\
             %s    | Other of string\n\
            \        (** A value that was not known when these bindings were \
             generated. *)\n\n"
            decl_mli;
          Printf.bprintf ml "  type t =\n%s    | Other of string\n\n" decl;
          Printf.bprintf mli
            "  val to_string : t -> string\n\
            \  (** The JSON (and query string) representation. *)\n\n\
            \  val of_string : string -> t\n\n\
             %s"
            jsont_doc;
          Printf.bprintf ml
            "  let of_string = function\n%s    | s -> Other s\n\n"
            (String.concat ""
               (List.map
                  (fun v ->
                    Printf.sprintf "    | %S -> %s\n" v.value v.value_constr)
                  values));
          Printf.bprintf ml
            "  let to_string = function\n%s    | Other s -> s\n\n"
            (String.concat ""
               (List.map
                  (fun v ->
                    Printf.sprintf "    | %s -> %S\n" v.value_constr v.value)
                  values));
          Printf.bprintf ml
            "  let jsont =\n\
            \    Jsont.map ~kind:%S ~dec:of_string ~enc:to_string Jsont.string\n"
            e.mname
      | Int_enum values ->
          let constrs doc =
            String.concat ""
              (List.map
                 (fun v ->
                   let attr, comment =
                     if doc then
                       field_doc
                         (join_paragraphs
                            (Printf.sprintf "[%s]." v.value
                             :: Option.to_list (md v.value_doc)
                            @
                            if v.value_deprecated then [ "{b Deprecated.}" ]
                            else []))
                     else ("", "")
                   in
                   "    | " ^ v.value_constr ^ attr ^ comment ^ "\n")
                 values)
          in
          Printf.bprintf mli
            "  type t =\n\
             %s    | Other of int\n\
            \        (** A value that was not known when these bindings were \
             generated. *)\n\n"
            (constrs true);
          Printf.bprintf ml "  type t =\n%s    | Other of int\n\n"
            (constrs false);
          Printf.bprintf mli
            "  val to_int : t -> int\n\
            \  (** The JSON representation. *)\n\n\
            \  val of_int : int -> t\n\n\
            \  val to_string : t -> string\n\
            \  (** The integer, in decimal, as in a query string. *)\n\n\
             %s"
            jsont_doc;
          Printf.bprintf ml "  let of_int = function\n%s    | i -> Other i\n\n"
            (String.concat ""
               (List.map
                  (fun v ->
                    Printf.sprintf "    | %s -> %s\n" v.value v.value_constr)
                  values));
          Printf.bprintf ml "  let to_int = function\n%s    | Other i -> i\n\n"
            (String.concat ""
               (List.map
                  (fun v ->
                    Printf.sprintf "    | %s -> %s\n" v.value_constr v.value)
                  values));
          Printf.bprintf ml
            "  let to_string v = Stdlib.string_of_int (to_int v)\n\n\
            \  let jsont =\n\
            \    Jsont.map ~kind:%S ~dec:of_int ~enc:to_int Jsont.int\n"
            e.mname
      | Untagged cases ->
          let decl doc =
            String.concat ""
              (List.map
                 (fun c ->
                   let attr, comment =
                     if doc then field_doc (md c.udoc) else ("", "")
                   in
                   match constant c with
                   | Some _ ->
                       Printf.sprintf "    | %s%s%s\n" c.ucons attr comment
                   | None ->
                       Printf.sprintf "    | %s of %s%s%s\n" c.ucons
                         (ty_atom env c.uty) attr comment)
                 cases)
            ^
            if doc then
              "    | Other of Jsont.json  (** A value that matches none of the \
               alternatives. *)\n"
            else "    | Other of Jsont.json\n"
          in
          Printf.bprintf mli "  type t =\n%s\n%s" (decl true) jsont_doc;
          Printf.bprintf ml "  type t =\n%s\n" (decl false);
          let u = env.rt ^ ".Untagged" in
          let kind = function
            | UObject (known, required) ->
                let l xs =
                  "["
                  ^ String.concat "; " (List.map (Printf.sprintf "%S") xs)
                  ^ "]"
                in
                Printf.sprintf "(%s.Object (%s, %s))" u (l known) (l required)
            | UAny_object -> u ^ ".Any_object"
            | UString -> u ^ ".String"
            | UEnum values ->
                Printf.sprintf "(%s.Enum [%s])" u
                  (String.concat "; " (List.map (Printf.sprintf "%S") values))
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
            \    let enc = function\n\
             %s      | Other j -> j\n\
            \    in\n\
            \    Jsont.map ~kind:%S ~dec ~enc Jsont.json\n"
            u
            (String.concat ";\n          "
               (List.map
                  (fun c ->
                    match constant c with
                    | Some _ ->
                        Printf.sprintf "%s.case %s Jsont.string (fun _ -> %s)" u
                          (kind c.ukind) c.ucons
                    | None ->
                        Printf.sprintf "%s.case %s %s (fun x -> %s x)" u
                          (kind c.ukind) (codec env c.uty) c.ucons)
                  cases))
            (String.concat ""
               (List.map
                  (fun c ->
                    match constant c with
                    | Some v ->
                        Printf.sprintf
                          "      | %s -> %s.encode Jsont.string %S\n" c.ucons u
                          v
                    | None ->
                        Printf.sprintf "      | %s x -> %s.encode %s x\n"
                          c.ucons u (codec env c.uty))
                  cases))
            e.mname
      | Parts { urlencoded; parts; named } ->
          emit_parts env mli ml ~urlencoded parts named
      | Alias _ -> assert false
      | Opaque alternatives ->
          let alt_doc =
            match alternatives with
            | [] -> "Arbitrary JSON object."
            | l ->
                "Not typed by these bindings: one of "
                ^ String.concat ", " (List.map Markdown_odoc.code_span l)
                ^ "."
          in
          Printf.bprintf mli "  type t = Jsont.json\n  (** %s *)\n\n%s" alt_doc
            jsont_doc;
          Buffer.add_string ml
            "  type t = Jsont.json\n\n  let jsont = Jsont.json\n"
      | Variant { tag; cases; _ } ->
          let tag_code = Markdown_odoc.code_span tag in
          let decl doc =
            String.concat ""
              (List.map
                 (fun c ->
                   let comment =
                     if doc then
                       Printf.sprintf "  (** %s *)"
                         (Markdown_odoc.code_span
                            (Printf.sprintf "%s = %S" tag c.tag_value))
                     else ""
                   in
                   match c.case_module with
                   | Some m ->
                       Printf.sprintf "    | %s of %s%s\n" c.constr
                         (ty_s env (Named m)) comment
                   | None -> Printf.sprintf "    | %s%s\n" c.constr comment)
                 cases)
            ^
            if doc then
              Printf.sprintf
                "    | Other of Jsont.json\n\
                \        (** An object whose %s was not known when these \
                 bindings were\n\
                \            generated, whole. *)\n"
                tag_code
            else "    | Other of Jsont.json\n"
          in
          Printf.bprintf mli "  type t =\n%s\n%s" (decl true) jsont_doc;
          Printf.bprintf ml "  type t =\n%s\n" (decl false);
          let t = env.rt ^ ".Tagged" in
          Printf.bprintf ml
            "  let jsont =\n\
            \    %s.union ~kind:%S ~tag:%S\n\
            \      ~dec:(fun tag j ->\n\
            \        match tag with\n\
             %s        | _ -> Other j)\n\
            \      ~enc:(function\n\
             %s        | Other j -> j)\n"
            t e.mname tag
            (String.concat ""
               (List.map
                  (fun c ->
                    match c.case_module with
                    | Some m ->
                        Printf.sprintf
                          "        | Stdlib.Option.Some %S -> %s (%s.case %s j)\n"
                          c.tag_value c.constr t (codec env (Named m))
                    | None ->
                        Printf.sprintf "        | Stdlib.Option.Some %S -> %s\n"
                          c.tag_value c.constr)
                  cases))
            (String.concat ""
               (List.map
                  (fun c ->
                    match c.case_module with
                    | Some m ->
                        Printf.sprintf
                          "        | %s x -> %s.encode_case ~tag:%S %S %s x\n"
                          c.constr t tag c.tag_value (codec env (Named m))
                    | None ->
                        Printf.sprintf
                          "        | %s -> %s.tag_only ~tag:%S %S\n" c.constr t
                          tag c.tag_value)
                  cases))
      | Union { tag; tag_field; common; cases } ->
          let tag_code = Markdown_odoc.code_span tag in
          let case_decl doc =
            String.concat ""
              (List.map
                 (fun c ->
                   match c.case_module with
                   | Some m ->
                       Printf.sprintf "    | %s of %s\n" c.constr
                         (ty_s env (Named m))
                   | None -> Printf.sprintf "    | %s\n" c.constr)
                 cases)
            ^
            if doc then
              Printf.sprintf
                "    | Other of Jsont.json\n\
                \        (** A %s that was not known when these bindings were \
                 generated: the\n\
                \            object's members other than the common ones, %s \
                 included. *)\n"
                tag_code tag_code
            else "    | Other of Jsont.json\n"
          in
          Printf.bprintf mli "  type case =\n%s\n" (case_decl true);
          Printf.bprintf ml "  type case =\n%s\n" (case_decl false);
          let tag_line_mli =
            Printf.sprintf
              "    %s : case;  (** The member %s selects the case. *)\n"
              tag_field tag_code
          in
          record_type_mli env mli common tag_line_mli;
          record_type_ml env ml common
            (Printf.sprintf "    %s : case;\n" tag_field);
          Buffer.add_string mli jsont_doc;
          Buffer.add_string ml "  let jsont =\n";
          Printf.bprintf ml "    let tagged = %s.Tagged.create ~name:%S in\n"
            env.rt tag;
          Printf.bprintf ml "    let known = [ %s ] in\n"
            (String.concat "; "
               (List.map (fun c -> Printf.sprintf "%S" c.tag_value) cases));
          Buffer.add_string ml
            "    let tag_compare = Stdlib.Option.compare Stdlib.String.compare \
             in\n";
          if
            List.exists
              (fun c ->
                match c.case_module with
                | Some m -> not (List.mem_assoc m env.in_group)
                | None -> false)
              cases
          then
            Buffer.add_string ml
              "    let rec object_codec : type a. a Jsont.t -> a Jsont.t =\n\
              \     fun t ->\n\
              \      match Jsont.Repr.of_t t with\n\
              \      | Jsont.Repr.Rec l ->\n\
              \          object_codec (Jsont.Repr.unsafe_to_t \
               (Stdlib.Lazy.force l))\n\
              \      | _ -> t\n\
              \    in\n";
          List.iter
            (fun c ->
              match c.case_module with
              | Some m ->
                  Printf.bprintf ml
                    "    let case_%s =\n\
                    \      Jsont.Object.Case.map (Stdlib.Option.Some %S) %s \
                     ~dec:(fun x -> %s x)\n\
                    \    in\n"
                    c.constr c.tag_value
                    (* [Case.map] needs the object codec itself, not [Jsont.rec']. *)
                    (if List.mem_assoc m env.in_group then
                       "(Stdlib.Lazy.force " ^ rec_name env m ^ ".self)"
                     else "(object_codec " ^ codec env (Named m) ^ ")")
                    c.constr
              | None ->
                  Printf.bprintf ml
                    "    let case_%s =\n\
                    \      Jsont.Object.Case.map (Stdlib.Option.Some %S)\n\
                    \        (Jsont.Object.map ~kind:%S () |> \
                     Jsont.Object.skip_unknown |> Jsont.Object.finish)\n\
                    \        ~dec:(fun () -> %s)\n\
                    \    in\n"
                    c.constr c.tag_value c.tag_value c.constr)
            cases;
          Printf.bprintf ml
            "    let case_other =\n\
            \      Jsont.Object.Case.map Stdlib.Option.None\n\
            \        (Jsont.Object.map Stdlib.Fun.id |> \
             Jsont.Object.keep_unknown Jsont.json_mems ~enc:Stdlib.Fun.id\n\
            \         |> Jsont.Object.finish)\n\
            \        ~dec:(fun j -> Other (%s.Tagged.other tagged j))\n\
            \    in\n"
            env.rt;
          Printf.bprintf ml "    Jsont.Object.map ~kind:%S %s\n" e.mname
            (constructor_fun common [ tag_field ]);
          List.iter
            (fun f ->
              Buffer.add_string ml
                (field_mem env ~recursive:(e.recursive <> []) f))
            common;
          Printf.bprintf ml
            "    |> Jsont.Object.case_mem %S (%s.Tagged.opt_tag_jsont tagged \
             ~known) ~tag_compare ~enc:(fun (r : t) -> r.%s)\n\
            \         ~enc_case:(function\n\
             %s           | Other j -> Jsont.Object.Case.value case_other \
             (%s.Tagged.encode_other tagged j))\n\
            \         Jsont.Object.Case.[ %s; make case_other ]\n\
            \    |> Jsont.Object.finish\n"
            tag env.rt tag_field
            (String.concat ""
               (List.map
                  (fun c ->
                    match c.case_module with
                    | Some _ ->
                        Printf.sprintf
                          "           | %s x -> Jsont.Object.Case.value \
                           case_%s x\n"
                          c.constr c.constr
                    | None ->
                        Printf.sprintf
                          "           | %s -> Jsont.Object.Case.value case_%s ()\n"
                          c.constr c.constr)
                  cases))
            env.rt
            (String.concat "; "
               (List.map (fun c -> "make case_" ^ c.constr) cases)));
      Buffer.add_string mli (make_mli env e);
      Buffer.add_string mli (accessors_mli env e);
      Buffer.add_string mli (patch_mli env e);
      Printf.bprintf mli "end%s\n\n" after;
      let body = Buffer.contents ml in
      if e.recursive <> [] then
        (* [module rec M_rec : sig TYPES val self end = struct TYPES let self end] *)
        let header = Printf.sprintf "module %s = struct\n" e.mname in
        let body =
          String.sub body (String.length header)
            (String.length body - String.length header)
        in
        let marker = "  let jsont =\n" in
        let i = Str.search_forward (Str.regexp_string marker) body 0 in
        let types = String.sub body 0 i in
        let self_code =
          String.sub body
            (i + String.length marker)
            (String.length body - i - String.length marker)
        in
        Printf.bprintf module_ml
          "%s %s : sig\n\
           %s  val self : t Jsont.t Stdlib.Lazy.t\n\
           end = struct\n\
           %s  let %sself =\n\
          \    lazy (\n\
           %s  )\n\
           end\n\n"
          (if first_in_group then "module rec" else "and")
          (rec_name env e.mname) types types
          (if recursive e then "rec " else "")
          self_code
      else (
        (if recursive e then (
           let marker = "  let jsont =\n" in
           let i = Str.search_forward (Str.regexp_string marker) body 0 in
           Buffer.add_string module_ml (String.sub body 0 i);
           Buffer.add_string module_ml "  let rec self =\n    lazy (\n";
           Buffer.add_string module_ml
             (String.sub body
                (i + String.length marker)
                (String.length body - i - String.length marker));
           Buffer.add_string module_ml "  )\n\n  let jsont = Jsont.rec' self\n")
         else
           (* Built at first use: a codec that nothing uses is dead code,
             which js_of_ocaml and wasm_of_ocaml then leave out. *)
           let marker = "  let jsont =\n" in
           match Str.search_forward (Str.regexp_string marker) body 0 with
           | exception Not_found -> Buffer.add_string module_ml body
           | i ->
               Buffer.add_string module_ml
                 (String.sub body 0 (i + String.length marker));
               Buffer.add_string module_ml
                 "    Jsont.rec'\n      (lazy\n        (\n";
               Buffer.add_string module_ml
                 (String.sub body
                    (i + String.length marker)
                    (String.length body - i - String.length marker));
               Buffer.add_string module_ml "    ))\n");
        Buffer.add_string module_ml (make_ml env e);
        Buffer.add_string module_ml (accessors_ml env e);
        Buffer.add_string module_ml (patch_ml env e);
        Buffer.add_string module_ml "end\n\n")

(* The definitions, a group of mutually recursive ones followed by their
   modules proper: [module M = struct include M_rec let jsont = ... end]. *)
let emit_entries env ~fallback mli ml entries =
  List.iter
    (fun (e : entry) ->
      match e.recursive with
      | [] -> emit_entry env ~fallback mli ml e
      | first :: _ when first = e.mname ->
          let members =
            List.filter
              (fun (e' : entry) -> List.mem e'.mname e.recursive)
              entries
          in
          (* The interface names the modules proper, the implementation
             the [_rec] ones. *)
          List.iteri
            (fun i e ->
              emit_entry env ~first_in_group:(i = 0) ~fallback mli
                (Buffer.create 0) e)
            members;
          let names = List.map (fun (e : entry) -> e.mname) entries in
          let rec fresh n = if List.mem n names then fresh (n ^ "_") else n in
          let env =
            {
              env with
              in_group = List.map (fun m -> (m, fresh (m ^ "_rec"))) e.recursive;
            }
          in
          List.iteri
            (fun i e ->
              emit_entry env ~first_in_group:(i = 0) ~fallback (Buffer.create 0)
                ml e)
            members;
          List.iter
            (fun (e : entry) ->
              Printf.bprintf ml
                "module %s = struct\n\
                \  include %s\n\n\
                \  let jsont = Jsont.rec' self\n\
                 %s%s%send\n\n"
                e.mname (rec_name env e.mname) (make_ml env e)
                (accessors_ml env e) (patch_ml env e))
            members
      | _ -> ())
    entries

(* ---------------------------------------------------------------------- *)
(* Operations *)

let is_enum entries m =
  List.exists
    (fun (e : entry) ->
      e.mname = m && match e.def with Enum _ | Int_enum _ -> true | _ -> false)
    entries

(* How to turn a parameter value into a query string value. *)
let to_string_fn env entries = function
  | Prim String -> "Stdlib.Fun.id"
  | Prim Int -> "Stdlib.string_of_int"
  | Prim Int64 -> "Stdlib.Int64.to_string"
  | Prim Float -> env.rt ^ ".Query.float"
  | Prim Bool -> "Stdlib.string_of_bool"
  | Prim (Scalar s) -> s.to_text
  | Named m when is_enum entries m -> m ^ ".to_string"
  | (Named _ | Prim Json | Prim Bytes | Map _ | List _ | Self | Nullable _) as t
    ->
      Printf.sprintf "(%s.Query.json %s)" env.rt (codec env t)

let param_code env entries (p : param) =
  (* A list parameter is repeated (explode: true) or comma-joined (explode: false). *)
  let f =
    match p.pty with
    | List t -> to_string_fn env entries t
    | t -> to_string_fn env entries t
  in
  match (p.pty, p.prequired, p.pexplode) with
  | (Named _ | List _ | Map _ | Prim Json), _, _
    when p.pdeep
         && not (match p.pty with Named m -> is_enum entries m | _ -> false) ->
      Printf.sprintf "%s.Query.%sdeep %S %s %s" env.rt
        (if p.prequired then "" else "opt_")
        p.wire_name (codec env p.pty) p.label
  | List _, true, true ->
      Printf.sprintf "%s.Query.list %S %s %s" env.rt p.wire_name f p.label
  | List _, false, true ->
      Printf.sprintf "%s.Query.opt_list %S %s %s" env.rt p.wire_name f p.label
  | List _, true, false ->
      Printf.sprintf "%s.Query.csv %S %s %s" env.rt p.wire_name f p.label
  | List _, false, false ->
      Printf.sprintf "%s.Query.opt_csv %S %s %s" env.rt p.wire_name f p.label
  | _, true, _ -> Printf.sprintf "[ (%S, %s %s) ]" p.wire_name f p.label
  | _, false, _ ->
      Printf.sprintf "%s.Query.opt %S %s %s" env.rt p.wire_name f p.label

(* "/zones/{zone_id}/dns_records" -> code building the path *)
let path_code env entries (op : op) =
  let parts = Str.full_split (Str.regexp "{[^}]*}") op.path in
  let pieces =
    List.map
      (function
        | Str.Text s -> Printf.sprintf "%S" s
        | Str.Delim d -> (
            let name = String.sub d 1 (String.length d - 2) in
            match
              List.find_opt
                (fun p -> p.loc = Path && p.wire_name = name)
                op.params
            with
            | Some p ->
                Printf.sprintf "%s.%s (%s %s)" env.rt
                  (match p.pencoder with
                  | Some f -> f
                  | None ->
                      if p.reserved then "path_reserved" else "path_segment")
                  (to_string_fn env entries p.pty)
                  p.label
            | None -> failwith ("path parameter not declared: " ^ name)))
      parts
  in
  "Stdlib.String.concat \"\" [ " ^ String.concat "; " pieces ^ " ]"

let response_ty env = function
  | Json_response t | Result_response (t, false) -> ty_s env t
  | Result_response (t, true) -> ty_atom env t ^ " option"
  | Page_response t | List_page (t, _) | Link_list (t, _, _) ->
      ty_atom env t ^ " " ^ env.rt ^ ".page"
  | Unit_envelope | Empty_response -> "unit"
  | Exists_response -> "bool"
  | Text_response -> "string"
  | Redirect_response -> env.rt ^ ".raw"
  | Custom_response c -> c.custom_ty

(* The module of a merge-patch operation's body, if it takes a patch (its
   [patch], with codec [patch_jsont]). *)
let patch_body env (op : op) =
  match op.body with
  | Some (Json_body (Named m)) when op.merge_patch && env.patches m -> Some m
  | _ -> None

(* The path odoc shows for a module, as the code refers to it (unqualified,
   or qualified by its unit): [env.canonical], if it says. *)
let public_path env m =
  match env.canonical m with
  | Some p -> Some p
  | None -> (
      match String.rindex_opt m '.' with
      | Some i -> env.canonical (String.sub m (i + 1) (String.length m - i - 1))
      | None -> None)

(* A raw body of a generic type ([application/octet-stream]: GitHub's
   release assets) takes its own media type, [?content_type], unless a
   parameter has that name. *)
let content_type_arg (op : op) =
  match op.body with
  | Some (Raw_body "application/octet-stream") ->
      not (List.exists (fun p -> p.label = "content_type") op.params)
  | _ -> false

(* [patch m v]: how the docs name item [v] of module [m] (the operation's
   body). *)
let op_doc ?patch (op : op) =
  let summary =
    Option.map
      (fun s -> if String.ends_with ~suffix:"." s then s else s ^ ".")
      (md op.summary)
  in
  let params =
    List.filter_map
      (fun p ->
        let default =
          Option.map
            (fun (_, v) -> "Default: " ^ Markdown_odoc.code_span v ^ ".")
            p.pdefault
        in
        match (md p.pdoc, default) with
        | Some d, Some df ->
            Some (Printf.sprintf "@param %s %s %s" p.label d df)
        | Some d, None | None, Some d ->
            Some (Printf.sprintf "@param %s %s" p.label d)
        | None, None -> None)
      op.params
    (* An operation may leave its body out (an optional one without a
       schema or fields): no [~body], no [@param body]. *)
    @ (if content_type_arg op then
         [
           "@param content_type The body's media type. Default: \
            [application/octet-stream].";
         ]
       else [])
    @
    match (op.body, md op.body_doc) with
    | Some _, Some d -> [ "@param body " ^ d ]
    | _ -> []
  in
  let meta =
    [
      Printf.sprintf "{b Request:} %s"
        (Markdown_odoc.code_span
           (String.uppercase_ascii op.meth
           ^ " " ^ op.path
           ^
           match op.fixed_query with
           | [] -> ""
           | q ->
               "?"
               ^ String.concat "&"
                   (List.map
                      (fun (k, v) -> if v = "" then k else k ^ "=" ^ v)
                      q)));
    ]
    @ List.map
        (fun (name, v) ->
          Printf.sprintf "{b Sends:} %s%s"
            (Markdown_odoc.code_span (name ^ ": " ^ v))
            (match
               List.find_opt
                 (fun p ->
                   p.loc = Header
                   && String.lowercase_ascii p.wire_name
                      = String.lowercase_ascii name)
                 op.params
             with
            | Some p ->
                Printf.sprintf ", followed by the values of [%s]." p.label
            | None -> "."))
        op.fixed_headers
    @ op.extra_docs
    @ (if op.secret then
         [
           "{b Secrets:} the bodies of its request and of its response stay \
            out of the runners' log events.";
         ]
       else [])
    @ (match op.idempotency_key with
      | Some p when not p.prequired ->
          [
            Printf.sprintf
              "{b Idempotency:} with [%s], the server performs the request \
               once however many times it gets it, so a runner sends it again \
               after a failure, as it would a [GET]."
              p.label;
          ]
      | _ -> [])
    @
    match patch with
    | None -> []
    | Some m ->
        [
          Printf.sprintf
            "{b Merge patch:} [body] says what changes (%s, or %s for the \
             difference of two records): a member left out is unchanged, one \
             given as [None] is removed (sent as [null]: some servers ignore \
             it, or clear a member only with its zero value), a map's entries \
             are set or removed one by one, nested objects are patched, arrays \
             replaced."
            (m "patch") (m "patch_of");
        ]
  in
  join_paragraphs
    (Option.to_list summary
    @ Option.to_list (md op.description)
    @ meta
    @ (if op.deprecated then [ "@deprecated" ] else [])
    @ params)

let emit_op env entries mli ml (op : op) =
  let path_params = List.filter (fun p -> p.loc = Path) op.params in
  let query_params = List.filter (fun p -> p.loc = Query) op.params in
  let header_params = List.filter (fun p -> p.loc = Header) op.params in
  let ordered = path_params @ query_params @ header_params in
  let arg_ty p =
    Printf.sprintf "%s%s:%s"
      (if p.prequired then "" else "?")
      p.label (ty_s env p.pty)
  in
  let patch = patch_body env op in
  let args =
    List.map arg_ty ordered
    @ (match op.body with
      | Some (Json_body _) when patch <> None ->
          [ "body:" ^ Option.get patch ^ ".patch" ]
      | Some (Json_body t) -> [ "body:" ^ ty_s env t ]
      | Some (Raw_body _) when content_type_arg op ->
          [ "?content_type:string"; "body:string" ]
      | Some (Raw_body _) -> [ "body:string" ]
      | Some (Multipart_body m | Form_body m) -> [ "body:" ^ m ^ ".t" ]
      | None -> [])
    @ [ "unit" ]
  in
  let patch_doc =
    Option.map
      (fun m v ->
        match public_path env m with
        | Some p -> Printf.sprintf "{!%s.val-%s}" p v
        | None -> Markdown_odoc.code_span (m ^ "." ^ v))
      patch
  in
  let before, after = item_doc ~indent:"" (op_doc ?patch:patch_doc op) in
  Buffer.add_string mli before;
  Printf.bprintf mli "val %s :\n  %s ->\n  %s %s.op%s\n\n" op.fn
    (String.concat " ->\n  " args)
    (let t = response_ty env op.response in
     if String.contains t ' ' then "(" ^ t ^ ")" else t)
    env.rt after;
  let params_pat =
    String.concat " "
      (List.map
         (fun p ->
           match p.pdefault with
           | Some (d, _) -> Printf.sprintf "?(%s = %s)" p.label d
           | None -> (if p.prequired then "~" else "?") ^ p.label)
         ordered
      @ (match op.body with
        | Some _ when content_type_arg op ->
            [ "?(content_type = \"application/octet-stream\")"; "~body" ]
        | Some _ -> [ "~body" ]
        | None -> [])
      @ [ "()" ])
  in
  Printf.bprintf ml "let %s %s =\n" op.fn params_pat;
  Printf.bprintf ml "  %s.make ~meth:`%s\n" env.rt
    (String.uppercase_ascii op.meth);
  Option.iter (Printf.bprintf ml "    ~base_url:%S\n") op.base_url;
  Printf.bprintf ml "    ~path:(%s)\n" (path_code env entries op);
  if query_params <> [] || op.fixed_query <> [] then
    Printf.bprintf ml "    ~query:(Stdlib.List.concat [\n%s%s    ])\n"
      (if op.fixed_query = [] then ""
       else
         Printf.sprintf "      [ %s ];\n"
           (String.concat "; "
              (List.map
                 (fun (k, v) -> Printf.sprintf "(%S, %S)" k v)
                 op.fixed_query)))
      (String.concat ""
         (List.map
            (fun p -> "      " ^ param_code env entries p ^ ";\n")
            query_params));
  (* A JSON body that cannot be application/json (the runners' default)
     says its media type, unless a header parameter does. *)
  let content_type =
    match (op.body, op.json_content_type) with
    | Some (Json_body _), Some ct
      when not
             (List.exists
                (fun p -> String.lowercase_ascii p.wire_name = "content-type")
                header_params) ->
        [ Printf.sprintf "[ (\"Content-Type\", %S) ]" ct ]
    | _ -> []
  in
  let content_type =
    match op.accept with
    | Some mt
      when not
             (List.exists
                (fun p -> String.lowercase_ascii p.wire_name = "accept")
                header_params) ->
        content_type @ [ Printf.sprintf "[ (\"Accept\", %S) ]" mt ]
    | _ -> content_type
  in
  (* The profile's headers come first, and the values of a parameter of
     the same name after them. *)
  let same name p =
    String.lowercase_ascii p.wire_name = String.lowercase_ascii name
  in
  let fixed =
    List.map
      (fun (name, v) ->
        match List.find_opt (same name) header_params with
        | Some p ->
            Printf.sprintf
              "[ (%S, Stdlib.String.concat \",\" (%S :: Stdlib.List.map \
               Stdlib.snd (%s))) ]"
              name v (param_code env entries p)
        | None -> Printf.sprintf "[ (%S, %S) ]" name v)
      op.fixed_headers
  in
  let others =
    List.filter
      (fun p -> not (List.exists (fun (n, _) -> same n p) op.fixed_headers))
      header_params
  in
  let headers =
    content_type @ fixed @ List.map (param_code env entries) others
  in
  if headers <> [] then
    Printf.bprintf ml "    ~headers:(Stdlib.List.concat [\n%s    ])\n"
      (String.concat "" (List.map (fun c -> "      " ^ c ^ ";\n") headers));
  (match op.body with
  | Some (Json_body _) when patch <> None ->
      Printf.bprintf ml "    ~body:(%s.Json_body (%s.patch_jsont, body))\n"
        env.rt (Option.get patch)
  | Some (Json_body t) ->
      Printf.bprintf ml "    ~body:(%s.Json_body (%s, body))\n" env.rt
        (codec env t)
  | Some (Raw_body _) when content_type_arg op ->
      Printf.bprintf ml
        "    ~body:(%s.Raw_body { content_type; data = body })\n" env.rt
  | Some (Raw_body ct) ->
      Printf.bprintf ml
        "    ~body:(%s.Raw_body { content_type = %S; data = body })\n" env.rt ct
  | Some (Multipart_body m) ->
      Printf.bprintf ml "    ~body:(%s.Multipart_body (%s.to_parts body))\n"
        env.rt m
  | Some (Form_body m) ->
      Printf.bprintf ml "    ~body:(%s.Form_body (%s.to_form body))\n" env.rt m
  | None -> ());
  if op.secret then Buffer.add_string ml "    ~secret:true\n";
  (* Safe to retry when its idempotency key is given; otherwise as its
     method says. *)
  (match op.idempotency_key with
  | Some p when p.prequired -> Buffer.add_string ml "    ~idempotent:true\n"
  | Some p ->
      Printf.bprintf ml
        "    ?idempotent:(Stdlib.Option.map (fun _ -> true) %s)\n" p.label
  | None -> ());
  (match op.response with
  | Json_response t ->
      Printf.bprintf ml "    ~response:(%s.Json %s)\n" env.rt (codec env t)
  | Result_response (t, true) ->
      Printf.bprintf ml
        "    ~response:(%s.Json (%s.result_jsont ~zero:Stdlib.Option.None \
         (Jsont.option %s)))\n"
        env.rt env.rt (codec env t)
  | Result_response (t, false) ->
      Printf.bprintf ml "    ~response:(%s.Json (%s.result_jsont%s %s))\n"
        env.rt env.rt
        (match zero env t with Some z -> " ~zero:" ^ z | None -> "")
        (codec env t)
  | Page_response t ->
      (* Which query parameters select pages (see Cloudflare_runtime.paging). *)
      let accepts name =
        List.exists (fun p -> p.loc = Query && p.wire_name = name) op.params
      in
      let first names = List.find_opt accepts names in
      let opt = function
        | Some n -> Printf.sprintf "(Stdlib.Option.Some %S)" n
        | None -> "Stdlib.Option.None"
      in
      Printf.bprintf ml
        "    ~paging:{ %s.default_paging with cursor_param = %s; page_param = \
         %s; offset_param = %s }\n"
        env.rt
        (opt (first [ "cursor"; "page_token" ]))
        (opt (first [ "page" ]))
        (opt (first [ "offset" ]));
      Printf.bprintf ml "    ~response:(%s.Json (%s.page_jsont %s))\n" env.rt
        env.rt (codec env t)
  | List_page (t, p) ->
      Printf.bprintf ml
        "    ~paging:{ %s.default_paging with cursor_param = \
         Stdlib.Option.Some %S; page_param = Stdlib.Option.None; offset_param \
         = Stdlib.Option.None; backward = %s }\n"
        env.rt p.param
        (match p.backward with
        | Some (param, member)
          when List.exists
                 (fun q -> q.loc = Query && q.wire_name = param)
                 op.params ->
            Printf.sprintf "Stdlib.Option.Some (%S, %S)" param member
        | _ -> "Stdlib.Option.None");
      Printf.bprintf ml
        "    ~response:(%s.Json (%s.list_page_jsont ~items:%S ~next:%S%s%s%s%s \
         %s))\n"
        env.rt env.rt p.items p.next
        (match p.next_in with
        | [] -> ""
        | l ->
            Printf.sprintf " ~next_in:[ %s ]"
              (String.concat "; " (List.map (Printf.sprintf "%S") l)))
        (match p.more with
        | Some m -> Printf.sprintf " ~more:%S" m
        | None -> "")
        (if p.in_last_item then " ~in_last_item:true" else "")
        (if p.next_url then Printf.sprintf " ~url_param:%S" p.param else "")
        (codec env t)
  | Link_list (t, param, member) ->
      Printf.bprintf ml
        "    ~paging:{ %s.default_paging with cursor_param = \
         Stdlib.Option.Some %S; page_param = Stdlib.Option.None; offset_param \
         = Stdlib.Option.None }\n"
        env.rt param;
      Printf.bprintf ml "    ~response:(%s.Link_page (%s, %s))\n" env.rt
        (codec env t)
        (match member with
        | Some m -> Printf.sprintf "Stdlib.Option.Some %S" m
        | None -> "Stdlib.Option.None")
  | Unit_envelope ->
      Printf.bprintf ml "    ~response:(%s.Json %s.unit_result_jsont)\n" env.rt
        env.rt
  | Text_response -> Printf.bprintf ml "    ~response:%s.Text\n" env.rt
  | Empty_response -> Printf.bprintf ml "    ~response:%s.Empty\n" env.rt
  | Exists_response -> Printf.bprintf ml "    ~response:%s.Exists\n" env.rt
  | Redirect_response -> Printf.bprintf ml "    ~response:%s.Raw\n" env.rt
  | Custom_response c -> Printf.bprintf ml "    %s\n" c.custom_args);
  Buffer.add_string ml "    ()\n\n"

(* A synopsis for types the spec does not describe, from how they are used. *)
let fallback_docs env entries ops =
  let tbl = Hashtbl.create 64 in
  let add m d = if not (Hashtbl.mem tbl m) then Hashtbl.add tbl m d in
  let rec named = function
    | Named m -> Some m
    | List t | Map t | Nullable t -> named t
    | Prim _ | Self -> None
  in
  (* A type of parameters of several operations, of one name (an enum
     defined inline in each of them): all are named. *)
  let param_users = Hashtbl.create 64 in
  List.iter
    (fun op ->
      List.iter
        (fun p ->
          Option.iter
            (fun m ->
              let l =
                Option.value ~default:[] (Hashtbl.find_opt param_users m)
              in
              if not (List.mem (p.wire_name, op.fn) l) then
                Hashtbl.replace param_users m ((p.wire_name, op.fn) :: l))
            (named p.pty))
        op.params)
    ops;
  let param_doc m p op =
    let users =
      List.rev (Option.value ~default:[] (Hashtbl.find_opt param_users m))
    in
    let fns =
      if List.for_all (fun (w, _) -> w = p.wire_name) users then
        List.map snd users
      else [ op.fn ]
    in
    let refs = List.map (Printf.sprintf "{!val-%s}") fns in
    let list =
      match List.rev refs with
      | last :: (_ :: _ as rest) ->
          String.concat ", " (List.rev rest) ^ " and " ^ last
      | _ -> String.concat "" refs
    in
    Printf.sprintf "Type of the %s parameter of %s."
      (Markdown_odoc.code_span p.wire_name)
      list
  in
  List.iter
    (fun op ->
      Option.iter
        (fun m -> add m (Printf.sprintf "Request body of {!val-%s}." op.fn))
        (match op.body with
        | Some (Json_body t) -> named t
        | Some (Multipart_body m | Form_body m) -> Some m
        | _ -> None);
      (match op.response with
      | Json_response t | Result_response (t, _) ->
          let what =
            match t with List _ -> "An item of the response" | _ -> "Response"
          in
          Option.iter
            (fun m -> add m (Printf.sprintf "%s of {!val-%s}." what op.fn))
            (named t)
      | Page_response t | List_page (t, _) | Link_list (t, _, _) ->
          Option.iter
            (fun m ->
              add m
                (Printf.sprintf "An item of the response of {!val-%s}." op.fn))
            (named t)
      | Custom_response { custom_named = Some m; _ } ->
          add m (Printf.sprintf "Response of {!val-%s}." op.fn)
      | Text_response | Empty_response | Exists_response | Redirect_response
      | Unit_envelope | Custom_response _ ->
          ());
      List.iter
        (fun p ->
          Option.iter
            (fun m -> if not (Hashtbl.mem tbl m) then add m (param_doc m p op))
            (named p.pty))
        op.params)
    ops;
  List.iter
    (fun (e : entry) ->
      let e =
        { e with mname = Option.value ~default:e.mname (env.canonical e.mname) }
      in
      let fields =
        match e.def with
        | Record f -> f
        | Union u -> u.common
        | Parts p -> List.map fst p.parts
        | _ -> []
      in
      let what = match e.def with Parts _ -> "part" | _ -> "member" in
      List.iter
        (fun (f : field) ->
          Option.iter
            (fun m ->
              add m
                (Printf.sprintf "Type of the %s %s of {!%s.t}."
                   (Markdown_odoc.code_span f.json_name)
                   what e.mname))
            (named f.ty))
        fields;
      (match e.def with
      | Untagged cs ->
          List.iter
            (fun c ->
              Option.iter
                (fun m ->
                  add m (Printf.sprintf "An alternative of {!%s.t}." e.mname))
                (named c.uty))
            cs
      | _ -> ());
      match e.def with
      | Union u ->
          List.iter
            (fun c ->
              Option.iter
                (fun m ->
                  add m
                    (Printf.sprintf "Members specific to %s in {!%s.t}."
                       (Markdown_odoc.code_span
                          (Printf.sprintf "%s = %S" u.tag c.tag_value))
                       e.mname))
                c.case_module)
            u.cases
      | Variant u ->
          List.iter
            (fun c ->
              if not c.case_whole then
                Option.iter
                  (fun m ->
                    add m
                      (Printf.sprintf "The members of %s in {!%s.t}."
                         (Markdown_odoc.code_span
                            (Printf.sprintf "%s = %S" u.tag c.tag_value))
                         e.mname))
                  c.case_module)
            u.cases
      | _ -> ())
    entries;
  Hashtbl.find_opt tbl

(* The modules with merge-patch items in a group's module ([env.patches]
   for [generate]): those of its definitions, from its operations
   ([Normalise.patches]), and those of modules defined elsewhere, as
   [patches] says ([Shared.t.patched]). With [patch_body], a front end
   emitting operations of its own (gcloud's media variants) gives them the
   same bodies. *)
let group_patches ?(patches = fun _ -> false) entries ops =
  let local = Hashtbl.create 64 in
  List.iter (fun (e : entry) -> Hashtbl.replace local e.mname false) entries;
  List.iter
    (fun m -> Hashtbl.replace local m true)
    (Normalise.patches ~external_:patches entries (Normalise.patch_roots ops));
  fun m -> match Hashtbl.find_opt local m with Some b -> b | None -> patches m

(* A group's module. [aliases] (module, path) are module aliases at the
   start of its types (definitions it uses from other modules); [externals]
   are such definitions, by their paths ([Profile.external_schema]): they
   are not emitted, but their kinds are looked up (an enum parameter is
   sent with its [to_string]). [header]: the interface's first doc comment
   (odoc), instead of the default one; sections without contents are then
   left out. *)
let generate ?env ?(aliases = []) ?(externals = []) ?patches ?read_only ?header
    ~(profile : Profile.t) ~title ~group (entries, ops, skipped) =
  let env =
    match env with
    | Some e -> e
    | None ->
        {
          rt = profile.runtime;
          canonical = (fun _ -> None);
          in_group = [];
          bytes_codec = None;
          patches = (fun _ -> false);
          read_only = (fun _ -> []);
        }
  in
  let env =
    {
      env with
      patches =
        group_patches
          ~patches:(match patches with Some p -> p | None -> env.patches)
          entries ops;
      read_only =
        Normalise.read_only
          ~external_:
            (match read_only with Some r -> r | None -> env.read_only)
          entries;
    }
  in
  let mli = Buffer.create 65536 and ml = Buffer.create 65536 in
  let fallback = fallback_docs env entries ops in
  let front_end_header = header <> None in
  let header =
    match header with
    | Some header -> header
    | None ->
        (* The spec's names and the reasons are text: escaped. *)
        Printf.sprintf "%sThe operations of %s group %s.%s"
          (* The first paragraph, which odoc shows in the list of groups. *)
          (if title = group then "" else Markdown_odoc.escape title ^ "\n\n    ")
          profile.api
          (Markdown_odoc.code_span group)
          (match skipped with
          | [] -> ""
          | l ->
              "\n\n    Not generated:\n    {ul\n"
              ^ String.concat ""
                  (List.map
                     (fun s ->
                       Printf.sprintf "     {- %s (%s): %s.}\n"
                         (Markdown_odoc.escape s.sk_fn)
                         (Markdown_odoc.code_span
                            (String.uppercase_ascii s.sk_meth ^ " " ^ s.sk_path))
                         (Markdown_odoc.escape s.reason))
                     l)
              ^ "    }")
  in
  (* A comment if the lexer allows, else an attribute (odoc shows both as
     the module's preamble), after a plain comment that odoc ignores. *)
  Printf.bprintf mli "(* Generated by %s; do not edit. *)\n\n" profile.generator;
  if Markdown_odoc.comment_safe header then
    Printf.bprintf mli "(** %s *)\n\n" header
  else Printf.bprintf mli "[@@@ocaml.text %S]\n\n" header;
  (* With a front end's header, sections without contents are left out. *)
  let section nonempty = (not front_end_header) || nonempty in
  Printf.bprintf ml
    "(* Generated by %s; do not edit. *)\n\n[@@@warning \"-30\"]\n\n"
    profile.generator;
  if section (entries <> [] || aliases <> []) then
    Buffer.add_string mli "(** {1 Types} *)\n\n";
  List.iter
    (fun (m, path) ->
      Printf.bprintf mli "module %s = %s\n\n" m path;
      Printf.bprintf ml "module %s = %s\n\n" m path)
    aliases;
  emit_entries env ~fallback mli ml entries;
  if section (ops <> []) then
    Buffer.add_string mli
      "(** {1 Operations}\n\n\
      \    Each function returns an operation, which a runner sends. *)\n\n";
  List.iter (emit_op env (entries @ externals) mli ml) ops;
  (Buffer.contents mli, Buffer.contents ml)
