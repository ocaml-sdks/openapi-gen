(** Turn the OpenAPI schemas used by a group of operations into a small IR of
   named type definitions (records, enums, tagged unions) and operations.

   Passes, in order, for each schema:
   - [allOf] is flattened: properties are merged (recursively for object
     properties defined in several branches) and [required] lists are
     unioned.
   - Nested [oneOf]/[anyOf] are flattened into a single list of cases.
   - A tag is inferred: a property that every case defines as a one-value
     string enum, with distinct values ([type: "A"], [type: "MX"], ...).
   - Properties common to all cases (same schema) are hoisted into the
     union, as are properties defined next to the union in an [allOf].
   Schemas that are just a primitive (possibly with a description) are
   inlined at use sites. *)

type json = Yojson.Safe.t

type prim =
  | String
  | Int
  | Int64
  | Float
  | Bool
  | Json
  | Bytes  (** only from cloudflare-gen-workers ("x-bytes") *)
  | Scalar of Profile.scalar
      (** a format the profile maps ([Profile.formats]) *)

type ty =
  | Prim of prim
  | Named of string  (** a generated module, whose type is [t] *)
  | List of ty
  | Map of ty  (** [additionalProperties] *)
  | Self  (** the type being defined, which refers to itself *)
  | Nullable of ty  (** a list item or map value that may be null *)

(* What an absent member stands for, when the specification says
   ([x-zero-default]; Google's proto3 fields without presence). *)
type absent =
  | Zero
      (** the zero value of a scalar, list or map type ([""], [0], [false], [[]], an empty map) *)
  | First_value of string
      (** an enum's first value (proto3's zero), by its constructor *)

(* The value of a required member with a [default], which decodes from
   its absence and is the default of its argument of [make]. *)
type default = {
  value : default_value;
  json : json;  (** as the specification gives it *)
}

and default_value =
  | Literal of string  (** a string, number or boolean, as code *)
  | Constructor of string  (** an enum's value, by its constructor *)
  | Decoded  (** [json], decoded with the member's codec: an object or array *)

type field = {
  json_name : string;
  name : string;
  ty : ty;
  required : bool;
  nullable : bool;
  doc : string option;  (** Markdown *)
  example : json option;
  deprecated : bool;
  read_only : bool;  (** set by the server ([readOnly]) *)
  keeps_null : bool;
      (** optional and nullable, not set by the server, in a type sent in
          requests: [option option], [Some None] being [null] *)
  sent : bool;  (** in a type sent in requests *)
  absent : absent option;
      (** [x-zero-default]: absent (or [null]) is this value. The member is
          then plain, left out of the JSON while it holds that value, and
          defaults to it in [make]. *)
  constant : string option;
      (** a required string member with only one value ([const], or an
          [enum] of one value): [make] sets it *)
  default : default option;
      (** a required member, not nullable and not a constant, with a
          [default] *)
  alternative : alternative option;
      (** [x-oneof]: the member is one alternative of a group of members of
          which at most one is present (protobuf's [oneof]): the record has
          one field for the group, of a variant type (see [oneof_groups]) *)
}

(* A member of a group of alternatives ([x-oneof] on members of a record:
   at least two, none required or with [x-zero-default]). The group is one
   record field, [label], of type [type_name option], [type_name] being a
   variant declared with the record's type, one constructor per member. *)
and alternative = {
  group : string;  (** the group's name, as the specification gives it *)
  label : string;  (** the record field holding the group *)
  type_name : string;  (** its variant type *)
  constr : string;  (** this member's constructor *)
  null : bool;
      (** [x-oneof-null]: the member's value is [null] (protobuf's
          [NullValue]): a constant constructor, present when the member is,
          [null] included *)
}

type case = {
  tag_value : string;
  constr : string;
  case_module : string option;  (** [None] when the case has no own fields *)
  case_whole : bool;
      (** in a [Variant], whether [case_module] is the alternative's own
          type, which other places use, rather than a module of its members
          made for this union *)
}

type def =
  | Record of field list
  | Enum of enum_value list
  | Int_enum of enum_value list
      (** an integer enumeration whose values have names
          ([x-enum-varnames]); [value] is the integer, in decimal *)
  | Union of {
      tag : string;
      tag_field : string;
      common : field list;
      cases : case list;
    }
      (** a tagged union whose alternatives have members in common: a
          record of those, whose field [tag_field] holds the case, a
          variant of the other members *)
  | Variant of { tag : string; cases : case list; shared : field list }
      (** a tagged union that has no member of its own but the tag: a
          variant of the whole objects; [shared] are the members of every
          alternative, of the same type in each, which get accessors *)
  | Opaque of string list
      (** free-form object, or a union that could not be typed *)
  | Untagged of ucase list
      (** union without a tag: tried by kind and member names *)
  | Alias of string
      (** Another name for a definition: the body or response of an
          operation that reuses one first named after another operation. *)
  | Parts of {
      urlencoded : bool;
      parts : (field * part_kind) list;
      named : field option;
    }
      (** The fields of a [multipart/form-data] (or, with [urlencoded],
          [application/x-www-form-urlencoded]) body, and the field holding
          parts with arbitrary names ([additionalProperties]), if any. *)

and enum_value = {
  value : string;  (** in JSON *)
  value_constr : string;  (** the OCaml constructor *)
  value_doc : string option;  (** Markdown, from [x-enum-descriptions] *)
  value_deprecated : bool;  (** from [x-enum-deprecated] *)
}

and part_kind =
  | Text  (** a scalar, as text *)
  | Json_part  (** any other value, as JSON *)
  | Deep_part
      (** an object or array in the deepObject style: name[key]=v, a pair of a
          urlencoded form or a text part of a multipart body (Stripe's) *)
  | File  (** bytes, with an optional filename and content type *)
  | Files  (** several files, in parts with the field's name *)
  | Files_by_filename
      (** several files, each in a part named by its filename *)
  | Files_indexed
      (** several files, in parts named after the field and their index:
          files[0], files[1]... (Discord's) *)

and ukind =
  | UObject of string list * string list  (** known, required member names *)
  | UAny_object
  | UString
  | UEnum of string list
  | UNumber
  | UInteger
  | UBool
  | UArray
  | UAny

and ucase = { ucons : string; uty : ty; ukind : ukind; udoc : string option }
(** An alternative whose kind is a single string ([UEnum [v]], of type
    [Prim String]) is a constant constructor, [v] in JSON (see [constant]). *)

type entry = {
  mname : string;
  def : def;
  doc : string option;
  recursive : string list;
      (** The modules of a group of mutually recursive definitions this
          one belongs to, in order (empty if none). *)
}

type param_loc = Path | Query | Header

type param = {
  wire_name : string;
  label : string;
  loc : param_loc;
  pty : ty;
  prequired : bool;
  pexplode : bool;
  pdeep : bool;  (** style: deepObject (name[key]=v) *)
  reserved : bool;
      (** a path parameter keeping its slashes ([Profile.reserved_paths]) *)
  pencoder : string option;
      (** the runtime's function that encodes a path parameter, if not the
          default ([Profile.path_encoder]) *)
  pdefault : (string * string) option;
      (** A path parameter's default (a string or an integer), which makes
          it optional: the OCaml expression, and the value for the docs. *)
  pdoc : string option;
}

type body =
  | Json_body of ty
  | Raw_body of string  (** content type *)
  | Multipart_body of string  (** the module of a [Parts] definition *)
  | Form_body of string  (** the module of a [Parts] definition, urlencoded *)

type response =
  | Json_response of ty  (** a JSON body that is not an envelope *)
  | Result_response of ty * bool  (** the [result] of an envelope; nullable *)
  | Page_response of ty
      (** a paginated list: [result] items and [result_info] *)
  | Unit_envelope  (** an envelope without [result] *)
  | List_page of ty * Profile.list_pages
      (** a paginated list without envelope: its items' type *)
  | Link_list of ty * string * string option
      (** a list paginated by the Link header: its items' type, the cursor
          parameter, and the member holding the items (or the body) *)
  | Text_response
  | Empty_response
  | Exists_response  (** a GET's 204 (yes) or 404 (no): a [bool] *)
  | Redirect_response
      (** only a 3xx (a download's Location): the raw response *)
  | Custom_response of custom
      (** written by a front end after [run], for responses no profile
          describes (Google's pages and long-running operations) *)

and custom = {
  custom_ty : string;  (** the OCaml type of the result *)
  custom_args : string;
      (** the arguments of [make] that describe the response ([~response],
          and [~paging] if needed), as code *)
  custom_named : string option;
      (** the module of the type it decodes, for docs *)
}

type op = {
  fn : string;
  meth : string;
  base_url : string option;  (** [Profile.base_url] *)
  path : string;
  fixed_query : (string * string) list;
      (** a query in the specification's path (/v1/messages?beta=true) *)
  params : param list;
  body : body option;
  body_doc : string option;
  response : response;
  summary : string option;
  description : string option;
  deprecated : bool;
  extra_docs : string list;  (** paragraphs from the profile ([Profile.docs]) *)
  merge_patch : bool;
      (** its JSON body is a merge patch ([Profile.merge_patch]): sent as
          the [patch] of its schema's module if a record (see [patches]) *)
  json_content_type : string option;
      (** the media type of its JSON body when the body cannot be
          [application/json] (only [application/merge-patch+json], or
          another [+json] type, listed): the request's [Content-Type] *)
  accept : string option;
      (** the media type it asks for ([Accept]): one of the others that its
          response may have, besides JSON (see [alternative_responses]) *)
  fixed_headers : (string * string) list;  (** [Profile.operation_headers] *)
  secret : bool;
      (** its bodies hold secrets ([x-openapi-gen-secret]): the runners
          leave them out of their log events *)
  idempotency_key : param option;
      (** its header parameter that makes it idempotent when given
          ([Profile.idempotency_headers]) *)
}

type skipped = {
  sk_fn : string;
  sk_meth : string;
  sk_path : string;
  reason : string;
}

(* The value of an alternative that is a single string (a constant
   constructor), if it is one. *)
let constant c =
  match (c.ukind, c.uty) with UEnum [ v ], Prim String -> Some v | _ -> None

(* ---------------------------------------------------------------------- *)
(* JSON helpers *)

let member k (j : json) =
  match j with `Assoc l -> List.assoc_opt k l | _ -> None

let str k j = match member k j with Some (`String s) -> Some s | _ -> None
let bool k j = match member k j with Some (`Bool b) -> b | _ -> false

let strings k j =
  match member k j with
  | Some (`List l) ->
      List.filter_map (function `String s -> Some s | _ -> None) l
  | _ -> []

(* A segment of a JSON pointer in a URI fragment ([$ref]): percent-decoded
   (RFC 3986), then unescaped (RFC 6901: "~1" is "/", "~0" is "~"). *)
let pointer_segment s =
  let hex = function
    | '0' .. '9' as c -> Some (Char.code c - 48)
    | 'a' .. 'f' as c -> Some (Char.code c - 87)
    | 'A' .. 'F' as c -> Some (Char.code c - 55)
    | _ -> None
  in
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i < n then
      match s.[i] with
      | '%' when i + 2 < n -> (
          match (hex s.[i + 1], hex s.[i + 2]) with
          | Some h, Some l ->
              Buffer.add_char b (Char.chr ((h * 16) + l));
              go (i + 3)
          | _ ->
              Buffer.add_char b '%';
              go (i + 1))
      | c ->
          Buffer.add_char b c;
          go (i + 1)
  in
  go 0;
  let s = Buffer.contents b in
  Str.global_replace (Str.regexp_string "~0") "~"
    (Str.global_replace (Str.regexp_string "~1") "/" s)

let ref_target (j : json) =
  match str "$ref" j with
  | Some r -> (
      match String.split_on_char '/' r with
      | [ "#"; "components"; kind; name ] ->
          Some (pointer_segment kind, pointer_segment name)
      | _ -> failwith ("unsupported $ref " ^ r))
  | None -> None

(* ---------------------------------------------------------------------- *)
(* Identifiers *)

let keywords =
  [
    "and";
    "as";
    "asr";
    "assert";
    "begin";
    "class";
    "constraint";
    "do";
    "done";
    "downto";
    "else";
    "end";
    "exception";
    "external";
    "false";
    "for";
    "fun";
    "function";
    "functor";
    "if";
    "in";
    "include";
    "inherit";
    "initializer";
    "land";
    "lazy";
    "let";
    "lor";
    "lsl";
    "lsr";
    "lxor";
    "match";
    "method";
    "mod";
    "module";
    "mutable";
    "new";
    "nonrec";
    "object";
    "of";
    "open";
    "or";
    "private";
    "rec";
    "sig";
    "struct";
    "then";
    "to";
    "true";
    "try";
    "type";
    "val";
    "virtual";
    "when";
    "while";
    "with";
    "effect";
  ]

(* "dns-record-response" -> "dns_record_response", "AAAARecord" -> "aaaa_record",
   "name.exact" -> "name_exact" *)
let snake s =
  let n = String.length s in
  let is_up c = c >= 'A' && c <= 'Z'
  and is_letter c = c >= 'a' && c <= 'z'
  and is_low c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') in
  (* DoS and DDoS are one word, which the rules below cannot tell. *)
  let s =
    let b = Buffer.create n in
    let rec go i =
      if i < n then
        let word w =
          let l = String.length w in
          i + l <= n
          && String.sub s i l = w
          && not (i + l < n && is_letter s.[i + l])
        in
        if word "DDoS" then (
          Buffer.add_string b "Ddos";
          go (i + 4))
        else if word "DoS" && not (i > 0 && is_up s.[i - 1]) then (
          Buffer.add_string b "Dos";
          go (i + 3))
        else (
          Buffer.add_char b s.[i];
          go (i + 1))
    in
    go 0;
    Buffer.contents b
  in
  let b = Buffer.create (n + 4) in
  String.iteri
    (fun i c ->
      if is_up c then (
        let prev_low = i > 0 && is_low s.[i - 1] in
        let next_low = i + 1 < n && is_letter s.[i + 1] in
        let prev_up = i > 0 && is_up s.[i - 1] in
        (* The last capital of an acronym starts a word (HTTPServer:
           http_server), unless what follows is a suffix: a plural s (IPs,
           ips) or a version v (IPv4, ipv4; TLSvQUIC, tlsv_quic). *)
        let suffix =
          i + 1 < n
          && ((s.[i + 1] = 's' && not (i + 2 < n && is_letter s.[i + 2]))
             || s.[i + 1] = 'v'
                && i + 2 < n
                && ((s.[i + 2] >= '0' && s.[i + 2] <= '9') || is_up s.[i + 2]))
        in
        if prev_low || (prev_up && next_low && not suffix) then
          Buffer.add_char b '_';
        Buffer.add_char b (Char.lowercase_ascii c))
      else if is_low c then Buffer.add_char b c
      else Buffer.add_char b '_')
    s;
  let s = Buffer.contents b in
  (* collapse repeated / trailing underscores *)
  let parts = List.filter (( <> ) "") (String.split_on_char '_' s) in
  String.concat "_" parts

let value_name s =
  let s = snake s in
  let s = if s = "" then "x" else s in
  let s = if s.[0] >= '0' && s.[0] <= '9' then "v" ^ s else s in
  if List.mem s keywords then s ^ "_" else s

(* Modules the generated code refers to by name (Ptime: dates), which a
   schema's module must not hide: such a schema's gets a final "_". *)
let reserved_modules =
  [
    "Jsont";
    "Stdlib";
    "Ptime";
    "Cloudflare_runtime";
    "Openapi_runtime";
    "Openapi_runner";
    "Cloudflare_js";
    "Lwt";
    "Js_of_ocaml";
  ]

let module_name s =
  let s = snake s in
  let s = if s = "" || (s.[0] >= '0' && s.[0] <= '9') then "M" ^ s else s in
  let m = String.capitalize_ascii s in
  if List.mem m reserved_modules then m ^ "_" else m

(* Enum values and tags: keep upper-case values as they are ("AAAA"); the
   empty string (Stripe's "unset") is [Empty]. *)
let constr_name s =
  let ok =
    String.for_all
      (fun c -> (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_')
      s
  in
  if s = "" then "Empty"
  else if ok && s.[0] >= 'A' && s.[0] <= 'Z' then s
  else module_name s

let uniq used base =
  let rec go i =
    let n = if i = 1 then base else Printf.sprintf "%s_%d" base i in
    if List.mem n used then go (i + 1) else n
  in
  go 1

(* ---------------------------------------------------------------------- *)
(* State *)

type state = {
  spec : json;
  prefix : string;  (** stripped from component names *)
  strip_area : bool;  (** with an empty [prefix]: see [strip_prefix] *)
  mutable order : entry list;  (** reverse dependency order *)
  mutable used : string list;  (** module names *)
  keys : (string, string) Hashtbl.t;  (** schema key -> module name *)
  in_progress : (string, unit) Hashtbl.t;
  mutable defining : string list;
      (** the modules being defined, innermost first *)
  profile : Profile.t;
  externals : (string, string * bool) Hashtbl.t;
      (** the modules of component schemas defined elsewhere
          ([Profile.external_schema]): the name of the schema's module
          here, and whether it is an enum *)
  mutable tagged_unions : json list option;
      (** the component schemas that are tagged unions of one case (see
          [single_alternative]), once computed *)
  names : (string, string list) Hashtbl.t;
      (** the names an inline definition was given ([define]'s [mname]),
          the first last: [better_names] picks one *)
  inner : (string, string list) Hashtbl.t;
      (** the definitions made while making one *)
}

let component st kind name =
  match member "components" st.spec with
  | Some c -> (
      match Option.bind (member kind c) (member name) with
      | Some j -> j
      | None -> failwith ("missing component " ^ kind ^ "/" ^ name))
  | None -> failwith "no components"

(* A [oneOf]/[anyOf] whose alternatives only list required members (e.g.
   "either [a] or [b] is needed") constrains values without describing
   them. *)
let constraint_only l =
  List.for_all
    (function
      | `Assoc kv ->
          List.for_all
            (fun (k, _) ->
              List.mem k [ "required"; "not"; "description"; "title" ])
            kv
      | _ -> false)
    l

(* Does a schema have a member that is a string enum of one value, its own
   or from [allOf]? A union of it alone is then tagged (see [union_def]). *)
let one_value_member st j =
  let rec follow depth j =
    match ref_target j with
    | Some (k, n) when depth < 16 -> follow (depth + 1) (component st k n)
    | _ -> j
  in
  let rec go depth j =
    let j = follow depth j in
    depth < 16
    && ((match member "properties" j with
          | Some (`Assoc l) ->
              List.exists
                (fun (_, p) ->
                  List.length (strings "enum" (follow depth p)) = 1)
                l
          | _ -> false)
       ||
       match member "allOf" j with
       | Some (`List l) -> List.exists (go (depth + 1)) l
       | _ -> false)
  in
  go 0 j

(* The component schemas that are unions of one alternative with a tag. *)
let tagged_unions st =
  match st.tagged_unions with
  | Some l -> l
  | None ->
      let l =
        match Option.bind (member "components" st.spec) (member "schemas") with
        | Some (`Assoc cs) ->
            List.filter_map
              (fun (_, c) ->
                match (member "anyOf" c, member "oneOf" c) with
                | (Some (`List [ b ]), None | None, Some (`List [ b ]))
                  when one_value_member st b ->
                    Some c
                | _ -> None)
              cs
        | _ -> []
      in
      st.tagged_unions <- Some l;
      l

(* A union of one type is that type: an [anyOf]/[oneOf] with only one
   alternative, as the spec uses them to attach keys to a $ref (Stripe's
   [anyOf: [{$ref}]] with [nullable] and a description), is rewritten as
   OpenAPI 3.1's with a [null] alternative are (see Openapi31): a $ref in a
   single-branch [allOf], or the alternative's members, then the schema's
   own (its description, [nullable]...). A union whose alternative has a
   tag (a member with one value) stays a tagged union of one case, its
   constructor filling the tag (the alternative's own type has it as a
   string), when it is declared as one: a component (Cloudflare's queues'
   event-destination), an inline alternative, or a [discriminator]. A
   union of one $ref where it is used (Stripe's, of objects with an
   [object] member) is that type. *)
let single_alternative st j =
  match j with
  | `Assoc kv -> (
      match (List.assoc_opt "anyOf" kv, List.assoc_opt "oneOf" kv) with
      | (Some (`List [ b ]), None | None, Some (`List [ b ]))
        when not
               (constraint_only [ b ]
               || List.memq j (tagged_unions st)
               || (member "$ref" b = None || List.mem_assoc "discriminator" kv)
                  && one_value_member st b) -> (
          let outer =
            List.filter (fun (k, _) -> k <> "anyOf" && k <> "oneOf") kv
          in
          if
            List.exists
              (fun (k, _) ->
                List.mem k
                  [ "allOf"; "properties"; "additionalProperties"; "items" ])
              outer
          then None
          else
            match b with
            | `Assoc b' when List.mem_assoc "$ref" b' ->
                Some (`Assoc (outer @ [ ("allOf", `List [ b ]) ]))
            | `Assoc b ->
                Some
                  (`Assoc
                     (List.filter (fun (k, _) -> not (List.mem_assoc k outer)) b
                     @ outer))
            | _ -> None)
      | _ -> None)
  | _ -> None

(* Follow $ref, and unwrap single-branch [allOf] wrappers, which the spec
   uses to attach extra keys (description, x-...) to a $ref, and
   single-alternative unions. *)
let rec deref ?(seen = []) st j =
  match ref_target j with
  | Some (k, n) ->
      let key = k ^ "/" ^ n in
      if List.mem key seen then `Assoc []
      else deref ~seen:(key :: seen) st (component st k n)
  | None -> (
      match member "allOf" j with
      | Some (`List [ single ])
        when member "properties" j = None
             && member "oneOf" j = None
             && member "anyOf" j = None ->
          deref ~seen st single
      | _ -> (
          match single_alternative st j with
          | Some b -> deref ~seen st b
          | None -> j))

(* The single-alternative unions [deref] unwraps from [j] ([j] included):
   their keys describe the use, as the union's did (a description,
   [nullable]). *)
let union_wrappers st j =
  let rec go seen j acc =
    match ref_target j with
    | Some (k, n) ->
        let key = k ^ "/" ^ n in
        if List.mem key seen then acc
        else go (key :: seen) (component st k n) acc
    | None -> (
        match member "allOf" j with
        | Some (`List [ single ])
          when member "properties" j = None
               && member "oneOf" j = None
               && member "anyOf" j = None ->
            go seen single acc
        | _ -> (
            match single_alternative st j with
            | Some b -> go seen b (j :: acc)
            | None -> acc))
  in
  List.rev (go [] j [])

let rec schema_ref_name ?(seen = []) j =
  match ref_target j with
  | Some ("schemas", n) -> Some n
  | Some _ -> None
  | None -> (
      match member "allOf" j with
      | Some (`List [ single ])
        when member "properties" j = None && List.length seen < 32 ->
          schema_ref_name ~seen:(() :: seen) single
      | _ -> None)

(* The component a schema refers to, as [schema_ref_name], through unions
   of one type too (see [single_alternative]). *)
let rec ref_name ?(seen = []) st j =
  match ref_target j with
  | Some ("schemas", n) -> Some n
  | Some _ -> None
  | None -> (
      match member "allOf" j with
      | Some (`List [ single ])
        when member "properties" j = None && List.length seen < 32 ->
          ref_name ~seen:(() :: seen) st single
      | _ -> (
          match single_alternative st j with
          | Some b when List.length seen < 32 ->
              ref_name ~seen:(() :: seen) st b
          | _ -> None))

(* With an empty [prefix], strip the area prefix of the component name
   ("dns-records_dns-record-post" -> "dns-record-post", Cloudflare's), unless
   [strip_area] is false (Stripe's names: "deleted_customer" would be
   "customer", as the schema "customer"). *)
let strip_prefix st n =
  let p = String.length st.prefix in
  if p > 0 then
    if String.length n > p && String.sub n 0 p = st.prefix then
      String.sub n p (String.length n - p)
    else n
  else if not st.strip_area then n
  else
    match String.index_opt n '_' with
    | Some i when i > 0 && i < String.length n - 1 ->
        String.sub n (i + 1) (String.length n - i - 1)
    | _ -> n

(* ---------------------------------------------------------------------- *)
(* Flattening *)

(* The [type] of a schema, or the one its constraints imply when the spec
   leaves it out: an enum of strings, a length or a pattern, or (failing
   anything else) a string example. *)
let schema_type j =
  match str "type" j with
  | Some _ as t -> t
  | None -> (
      let has k = member k j <> None in
      if
        List.exists has
          [
            "properties";
            "items";
            "additionalProperties";
            "oneOf";
            "anyOf";
            "allOf";
            "$ref";
          ]
      then None
      else
        match member "enum" j with
        | Some (`List (_ :: _ as l)) ->
            if List.for_all (function `String _ -> true | _ -> false) l then
              Some "string"
            else None
        | _ -> (
            if List.exists has [ "minLength"; "maxLength"; "pattern" ] then
              Some "string"
            else
              match member "example" j with
              | Some (`String _) -> Some "string"
              | _ -> None))

let num_member k j =
  match member k j with
  | Some (`Float f) -> Some f
  | Some (`Int i) -> Some (float i)
  | _ -> None

type view = {
  props : (string * json) list;
  required : string list;
  union : json list option;
  descr : string option;
  prim_type : string option;
  items : json option;
  format : string option;
  maximum : float option;
  enum : string list;
  nullable : bool;
}

let has_props st j =
  let j = deref st j in
  member "properties" j <> None || member "allOf" j <> None

let rec flatten ?(seen = []) st j =
  match ref_target j with
  | Some (k, n) ->
      let key = k ^ "/" ^ n in
      if List.mem key seen then
        {
          props = [];
          required = [];
          union = None;
          descr = None;
          prim_type = None;
          items = None;
          format = None;
          maximum = None;
          enum = [];
          nullable = false;
        }
      else flatten ~seen:(key :: seen) st (component st k n)
  | None -> (
      let j = deref ~seen st j in
      let props =
        match member "properties" j with Some (`Assoc l) -> l | _ -> []
      in
      let union =
        let real k =
          match member k j with
          | Some (`List l) when not (constraint_only l) -> Some l
          | _ -> None
        in
        match real "oneOf" with Some l -> Some l | None -> real "anyOf"
      in
      let base =
        {
          props;
          required = strings "required" j;
          union;
          descr = str "description" j;
          prim_type = schema_type j;
          items = member "items" j;
          format = str "format" j;
          maximum = num_member "maximum" j;
          enum = strings "enum" j;
          nullable = bool "nullable" j;
        }
      in
      match member "allOf" j with
      | Some (`List l) ->
          List.fold_left
            (fun acc b -> merge ~seen st acc (flatten ~seen st b))
            base l
      | _ -> base)

and merge ~seen st a b =
  let props =
    List.fold_left
      (fun acc (k, s) ->
        match List.assoc_opt k acc with
        | None -> acc @ [ (k, s) ]
        | Some s' when s' = s -> acc
        | Some s' ->
            (* the same property defined in two branches: merge objects,
               otherwise the later, more specific, definition wins *)
            let s'' =
              if has_props st s' && has_props st s then
                `Assoc [ ("allOf", `List [ s'; s ]) ]
              else s
            in
            List.map (fun (k', v) -> if k' = k then (k, s'') else (k', v)) acc)
      a.props b.props
  in
  ignore seen;
  {
    props;
    required =
      a.required @ List.filter (fun r -> not (List.mem r a.required)) b.required;
    union = (match a.union with Some _ -> a.union | None -> b.union);
    descr = (match a.descr with Some _ -> a.descr | None -> b.descr);
    prim_type =
      (match a.prim_type with Some _ -> a.prim_type | None -> b.prim_type);
    items = (match a.items with Some _ -> a.items | None -> b.items);
    format = (match a.format with Some _ -> a.format | None -> b.format);
    maximum =
      (match (a.maximum, b.maximum) with
      | Some x, Some y -> Some (Float.min x y)
      | Some x, None | None, Some x -> Some x
      | None, None -> None);
    enum = (if a.enum <> [] then a.enum else b.enum);
    nullable = a.nullable || b.nullable;
  }

(* Is this schema a primitive, array, or map, as opposed to something that
   needs a named definition (object with properties, union, enum)? *)
(* A [oneOf]/[anyOf] whose alternatives are all scalars of one kind (e.g.
   a TTL that is "a number in 30..86400, or 1") is just that scalar. *)
let scalar_union st j =
  let real k =
    match member k j with
    | Some (`List l) when not (constraint_only l) -> Some l
    | _ -> None
  in
  match match real "oneOf" with Some l -> Some l | None -> real "anyOf" with
  | Some l when member "properties" j = None ->
      let kinds =
        List.map
          (fun b ->
            let b = deref st b in
            if
              member "properties" b <> None
              || member "oneOf" b <> None
              || member "anyOf" b <> None
            then None
            else schema_type b)
          l
      in
      if List.for_all (fun k -> k = Some "integer") kinds then Some "integer"
      else if
        List.for_all (fun k -> k = Some "integer" || k = Some "number") kinds
      then Some "number"
      else if List.for_all (fun k -> k = Some "string") kinds then Some "string"
      else if List.for_all (fun k -> k = Some "boolean") kinds then
        Some "boolean"
      else None
  | _ -> None

(* An integer: int64 for formats int64 and uint64, or a maximum beyond
   2^30, else as the profile says ([Profile.integer]). *)
let int_prim ~(profile : Profile.t) ~format ~maximum =
  match format with
  | Some ("int64" | "uint64") -> Prim Int64
  | _ -> (
      match maximum with
      | Some m when m > 1073741823. -> Prim Int64
      | _ -> (
          match profile.integer with `Int64 -> Prim Int64 | `Int -> Prim Int))

(* The type [ty] of the parameter or member [name], whose schema is [s],
   with an int for an int64 that the profile says is small
   ([Profile.small_integer]) and that neither a format nor a maximum
   makes an int64. *)
let small_integer ~(profile : Profile.t) ~name schema ty =
  let fits =
    profile.small_integer name
    && (match member "format" schema with
      | Some (`String ("int64" | "uint64")) -> false
      | _ -> true)
    &&
    match member "maximum" schema with
    | Some (`Int m) -> m <= 1073741823
    | Some (`Float m) -> m <= 1073741823.
    | _ -> true
  in
  let rec go = function
    | Prim Int64 -> Prim Int
    | Nullable t -> Nullable (go t)
    | t -> t
  in
  if fits then go ty else ty

(* The values of an integer enumeration whose values have names
   ([x-enum-varnames]), in decimal: a plain integer [enum] stays an
   integer. *)
let int_enum j =
  match (schema_type j, member "enum" j) with
  | Some "integer", Some (`List (_ :: _ :: _ as l)) ->
      let ints =
        List.filter_map
          (function `Int i -> Some (string_of_int i) | _ -> None)
          l
      in
      if
        List.length ints = List.length l
        && List.length (strings "x-enum-varnames" j) = List.length l
      then Some ints
      else None
  | _ -> None

let is_simple st j =
  let j = deref st j in
  if scalar_union st j <> None then true
  else if member "properties" j <> None || (flatten st j).union <> None then
    false
  else if member "allOf" j <> None then
    let v = flatten st j in
    v.props = [] && v.union = None
    &&
    match v.prim_type with
    | Some "string" -> List.length v.enum < 2
    | Some ("integer" | "number" | "boolean" | "array") -> true
    | _ -> false
  else
    match schema_type j with
    | Some "string" -> List.length (strings "enum" j) < 2
    | Some "integer" -> int_enum j = None
    | Some "array" -> true
    | _ -> true

(* ---------------------------------------------------------------------- *)
(* Definitions *)

let define st ~key ~mname (f : string -> def * string option) =
  let inline = String.starts_with ~prefix:"i:" key in
  match Hashtbl.find_opt st.keys key with
  | Some m when Hashtbl.mem st.in_progress key -> `Cycle m
  | Some m ->
      (* An inline schema met again, where it would take another name. *)
      if inline then
        Hashtbl.replace st.names m
          (mname :: Option.value ~default:[] (Hashtbl.find_opt st.names m));
      `Ok m
  | None ->
      let wanted = mname in
      let mname = uniq st.used mname in
      st.used <- mname :: st.used;
      Hashtbl.add st.keys key mname;
      if inline then Hashtbl.replace st.names mname [ wanted ];
      Hashtbl.add st.in_progress key ();
      let outer = st.defining in
      st.defining <- mname :: outer;
      let before = st.order in
      let def, doc = f mname in
      st.defining <- outer;
      Hashtbl.remove st.in_progress key;
      (* The definitions made meanwhile, prepended to [before]. *)
      let rec made = function
        | l when l == before -> []
        | e :: l -> e.mname :: made l
        | [] -> []
      in
      Hashtbl.replace st.inner mname (made st.order);
      st.order <- { mname; def; doc; recursive = [] } :: st.order;
      `Ok mname

(* A type that refers to itself directly is [Self]; one that refers to itself
   through other definitions belongs to a group of mutually recursive ones
   (see [entries]). *)
let named st = function
  | `Ok m -> Named m
  | `Cycle m -> (
      match st.defining with m' :: _ when m' = m -> Self | _ -> Named m)

(* [param]: the schema of a parameter (or its items, or a simple schema it
   refers to), whose formats may be the profile's [param_formats]; never
   the members of a definition, which bodies and responses may share. *)
let rec ty_of ?(param = false) st ~hint j : ty =
  match ref_name st j with
  | Some cname
    when (not (is_simple st j)) && st.profile.external_schema cname <> None ->
      let m = Option.get (st.profile.external_schema cname) in
      let v = flatten st j in
      let enum =
        v.prim_type = Some "string"
        && List.length v.enum >= 2
        && v.union = None && v.props = []
      in
      Hashtbl.replace st.externals m (module_name (strip_prefix st cname), enum);
      Named m
  | Some cname when not (is_simple st j) ->
      named st
        (define st ~key:("c:" ^ cname)
           ~mname:(module_name (strip_prefix st cname))
           (fun mname ->
             (* A component that is a union of one type keeps its doc; of a
                $ref, it is another name for the type referred to. *)
             let comp = component st "schemas" cname in
             let own_doc =
               List.find_map (str "description") (union_wrappers st comp)
             in
             let alias =
               let branch =
                 match member "anyOf" comp with
                 | Some _ as l -> l
                 | None -> member "oneOf" comp
               in
               match (single_alternative st comp, branch) with
               | Some _, Some (`List [ (`Assoc b as r) ])
                 when List.mem_assoc "$ref" b -> (
                   match ty_of st ~hint:mname r with
                   | Named m when m <> mname -> Some m
                   | _ -> None)
               | _ -> None
             in
             match alias with
             | Some m -> (Alias m, own_doc)
             | None -> (
                 let def, doc = def_of st ~mname (deref st j) in
                 (def, match own_doc with Some d -> Some d | None -> doc))))
  | Some cname ->
      simple ~param st ~hint:(module_name (strip_prefix st cname)) (deref st j)
  | None ->
      let j = deref st j in
      if is_simple st j then simple ~param st ~hint j
      else
        named st
          (define st
             ~key:("i:" ^ Yojson.Safe.to_string j)
             ~mname:hint
             (fun mname -> def_of st ~mname j))

and simple ~param st ~hint j =
  let prim_type, items, format, maximum, enum_vals =
    if member "allOf" j <> None then
      let v = flatten st j in
      (v.prim_type, v.items, v.format, v.maximum, v.enum)
    else
      ( schema_type j,
        member "items" j,
        str "format" j,
        num_member "maximum" j,
        strings "enum" j )
  in
  let scalar =
    match (prim_type, format) with
    | Some typ, Some format -> (
        match if param then st.profile.param_formats ~typ ~format else None with
        | Some s -> Some s
        | None -> st.profile.formats ~typ ~format)
    | _ -> None
  in
  match match scalar_union st j with Some k -> Some k | None -> prim_type with
  | _ when scalar <> None && List.length enum_vals < 2 ->
      Prim (Scalar (Option.get scalar))
  | Some "string" -> (
      match enum_vals with
      | _ :: _ :: _ as values ->
          named st
            (define st
               ~key:("e:" ^ hint ^ String.concat "|" values)
               ~mname:hint
               (fun _ -> (Enum (enum_values j values), str "description" j)))
      | _ -> Prim String)
  | Some "integer" -> (
      match int_enum j with
      | Some values ->
          named st
            (define st
               ~key:("ie:" ^ hint ^ String.concat "|" values)
               ~mname:hint
               (fun _ -> (Int_enum (enum_values j values), str "description" j)))
      | None -> int_prim ~profile:st.profile ~format ~maximum)
  | Some "number" -> Prim Float
  | Some "boolean" -> Prim Bool
  | Some "array" when bool "x-bytes" j -> Prim Bytes
  | Some "array" -> (
      match items with
      | Some items -> List (item_ty ~param st ~hint:(hint ^ "_item") items)
      | None -> List (Prim Json))
  | _ -> (
      match member "additionalProperties" j with
      | Some (`Assoc _ as s) ->
          Map (item_ty ~param st ~hint:(hint ^ "_value") s)
      | _ -> Prim Json)

(* A list item or map value, which may be null. *)
and item_ty ?param st ~hint s =
  let t = ty_of ?param st ~hint s in
  if List.exists (bool "nullable") ((s :: union_wrappers st s) @ [ deref st s ])
  then Nullable t
  else t

and enum_constrs ?names values =
  (* The constructors' names: [x-enum-varnames], else the values. A name
     in capitals (CHANNEL_MESSAGE_WITH_SOURCE) is an identifier, not a
     value to keep as it is: Channel_message_with_source. *)
  let labelled =
    match names with
    | Some names when List.length names = List.length values ->
        List.combine values
          (List.map
             (fun n ->
               if String.exists (function 'a' .. 'z' -> true | _ -> false) n
               then n
               else String.lowercase_ascii n)
             names)
    | _ -> List.map (fun v -> (v, v)) values
  in
  (* [""] takes a name no other value has ([Empty_2] if a value is
     "empty"), wherever it is in the list. *)
  let others =
    List.filter_map
      (fun (_, l) -> if l = "" then None else Some (constr_name l))
      labelled
  in
  List.fold_left
    (fun acc (v, l) ->
      let used = List.map snd acc @ [ "Other" ] in
      let used = if l = "" then used @ others else used in
      acc @ [ (v, uniq used (constr_name l)) ])
    [] labelled

(* The values of an enum, with their docs and deprecation if the schema
   lists them ([x-enum-descriptions], [x-enum-deprecated]: one per value,
   as Google's Discovery documents do). *)
and enum_values j values =
  let nth k i =
    match member k j with
    | Some (`List l) when List.length l = List.length values ->
        Some (List.nth l i)
    | _ -> None
  in
  List.mapi
    (fun i (value, constr) ->
      {
        value;
        value_constr = constr;
        value_doc =
          (match nth "x-enum-descriptions" i with
          | Some (`String d) when d <> "" -> Some d
          | _ -> None);
        value_deprecated = nth "x-enum-deprecated" i = Some (`Bool true);
      })
    (enum_constrs
       ?names:
         (match strings "x-enum-varnames" j with [] -> None | l -> Some l)
       values)

and def_of st ~mname j =
  let v = flatten st j in
  match (v.prim_type, v.enum) with
  | Some "string", (_ :: _ :: _ as values) when v.union = None && v.props = []
    ->
      (Enum (enum_values j values), v.descr)
  | Some "integer", _ when v.union = None && v.props = [] && int_enum j <> None
    ->
      (Int_enum (enum_values j (Option.get (int_enum j))), v.descr)
  | _ -> (
      match v.union with
      | Some branches ->
          let discriminator =
            Option.bind (member "discriminator" j) (str "propertyName")
          in
          union_def st ~mname ?discriminator v branches
      | None ->
          if v.props = [] then (Opaque [], v.descr)
          else
            ( Record
                (oneof_groups
                   (fields_of st ~parent:mname ~required:v.required v.props)),
              v.descr ))

and fields_of st ~parent ~required props =
  List.fold_left
    (fun acc (k, s) ->
      let name = uniq (List.map (fun f -> f.name) acc) (value_name k) in
      let target = deref st s in
      (* The member's schema, then the unions of one type it is, then their type. *)
      let schemas = (s :: union_wrappers st s) @ [ target ] in
      let doc = List.find_map (str "description") schemas in
      let example = List.find_map (member "example") schemas in
      let ty =
        small_integer ~profile:st.profile ~name:k target
          (ty_of st ~hint:(parent ^ "_" ^ snake k) s)
      in
      acc
      @ [
          {
            json_name = k;
            name;
            ty;
            required = List.mem k required;
            nullable = List.exists (bool "nullable") schemas;
            doc;
            example;
            deprecated = List.exists (bool "deprecated") schemas;
            read_only = List.exists (bool "readOnly") schemas;
            keeps_null = false;
            sent = false;
            absent =
              (if bool "x-zero-default" s then absent_value st ty target
               else None);
            constant =
              (if List.mem k required then constant_of ty schemas else None);
            default =
              (if
                 List.mem k required
                 && (not (List.exists (bool "nullable") schemas))
                 && constant_of ty schemas = None
               then default_of st ty target schemas
               else None);
            alternative =
              (match str "x-oneof" s with
              | Some g ->
                  Some
                    {
                      group = g;
                      label = "";
                      type_name = "";
                      constr = "";
                      null = bool "x-oneof-null" s;
                    }
              | None -> None);
          };
        ])
    [] props

(* The groups of alternatives of a record's fields ([x-oneof]): a group of
   at least two members, none required or with [x-zero-default], gets its
   label (after the group, unique among the record's labels), its type
   name (also escaped if it is a type the module's code refers to:
   [t], [patch], a predefined type) and constructors (after the members;
   [None] and [Some] escaped; unique among the record's constructors, as
   the record's code refers to them unqualified). Other marks are dropped:
   the members stay fields of their own. *)
and oneof_groups fields =
  let group (f : field) = Option.map (fun a -> a.group) f.alternative in
  let groups = List.sort_uniq compare (List.filter_map group fields) in
  let valid g =
    let ms = List.filter (fun f -> group f = Some g) fields in
    List.length ms >= 2
    && List.for_all (fun (f : field) -> (not f.required) && f.absent = None) ms
  in
  let valid = List.filter valid groups in
  let labels =
    ref
      (List.filter_map
         (fun (f : field) ->
           if group f <> None && List.mem (Option.get (group f)) valid then None
           else Some f.name)
         fields)
  in
  let types =
    ref
      [
        "t";
        "patch";
        "string";
        "int";
        "int32";
        "int64";
        "nativeint";
        "float";
        "bool";
        "char";
        "bytes";
        "unit";
        "list";
        "option";
        "array";
        "result";
        "exn";
        "ref";
        "lazy_t";
        "format";
        "format4";
        "format6";
        "in_channel";
        "out_channel";
        "seq";
      ]
  in
  let named =
    List.map
      (fun g ->
        let label = uniq !labels (value_name g) in
        labels := label :: !labels;
        let type_name =
          let n = value_name g in
          let n = if List.mem n !types then n ^ "_" else n in
          uniq !types n
        in
        types := type_name :: !types;
        (g, (label, type_name)))
      valid
  in
  let used = ref [] in
  List.map
    (fun (f : field) ->
      match f.alternative with
      | Some a when List.mem_assoc a.group named ->
          let label, type_name = List.assoc a.group named in
          let c = String.capitalize_ascii (snake f.json_name) in
          let c =
            if c = "" || (c.[0] >= '0' && c.[0] <= '9') then "V" ^ c else c
          in
          let c = if c = "None" || c = "Some" then c ^ "_" else c in
          let constr = uniq !used c in
          used := constr :: !used;
          {
            f with
            alternative = Some { a with label; type_name; constr };
            keeps_null = false;
          }
      | Some _ -> { f with alternative = None }
      | None -> f)
    fields

(* The value of a string member that has only one ([const], or an [enum]
   of one value). *)
and constant_of ty schemas =
  match ty with
  | Prim String ->
      List.find_map
        (fun s ->
          match (member "const" s, member "enum" s) with
          | Some (`String v), _ | _, Some (`List [ `String v ]) -> Some v
          | _ -> None)
        schemas
  | _ -> None

(* A member's [default], as [make] and the decoder take it, if its type
   has a literal for it ([null] has none: a nullable member is an option,
   absent when not given). *)
and default_of st ty target schemas =
  let json = List.find_map (member "default") schemas in
  let value =
    match (ty, json) with
    | _, (None | Some `Null) -> None
    | Prim String, Some (`String v) -> Some (Literal (Printf.sprintf "%S" v))
    | Prim Int, Some (`Int n) ->
        Some
          (Literal (if n < 0 then Printf.sprintf "(%d)" n else string_of_int n))
    | Prim Int64, Some (`Int n) -> Some (Literal (Printf.sprintf "(%dL)" n))
    | Prim Float, Some (`Int n) -> Some (Literal (Printf.sprintf "(%d.)" n))
    | Prim Float, Some (`Float f) ->
        Some (Literal ("(" ^ Float.to_string f ^ ")"))
    | Prim Bool, Some (`Bool b) -> Some (Literal (string_of_bool b))
    | List _, Some (`List []) -> Some (Literal "[]")
    | Named _, Some (`String v) -> (
        let f = flatten st target in
        match (f.prim_type, f.enum) with
        | Some "string", (_ :: _ :: _ as values)
          when f.union = None && f.props = [] ->
            Option.map
              (fun c -> Constructor c)
              (List.assoc_opt v (enum_constrs values))
        | _ -> None)
    | (Named _ | List _ | Map _), Some (`Assoc _ | `List _) -> Some Decoded
    | _ -> None
  in
  match (value, json) with
  | Some value, Some json -> Some { value; json }
  | _ -> None

(* What an absent member of type [ty] (schema [target]) stands for: its
   zero value, or an enum's first value; [None] for types without one
   (objects, untyped JSON, scalars without zero such as dates). *)
and absent_value st ty target =
  match ty with
  | Prim (String | Int | Int64 | Float | Bool | Bytes) | List _ | Map _ ->
      Some Zero
  | Prim (Scalar s) -> Option.map (fun _ -> Zero) s.zero
  | Named _ -> (
      let v = flatten st target in
      match (v.prim_type, v.enum) with
      | Some "string", (_ :: _ :: _ as values)
        when v.union = None && v.props = [] ->
          Some (First_value (snd (List.hd (enum_constrs values))))
      | _ -> None)
  | Prim Json | Self | Nullable _ -> None

(* The kind of JSON value an alternative of an untagged union takes, for
   decoding ([vb]: its flattened view, [target]: its schema). *)
and ukind_of st (vb : view) target =
  if vb.props <> [] then
    UObject
      ( List.map fst vb.props,
        List.filter (fun r -> List.mem_assoc r vb.props) vb.required )
  else
    match
      match scalar_union st target with
      | Some k -> Some k
      | None -> schema_type target
    with
    | Some "string" -> (
        match strings "enum" target with
        | [] -> UString
        | values -> UEnum values)
    | Some "integer" -> UInteger
    | Some "number" -> UNumber
    | Some "boolean" -> UBool
    | Some "array" -> UArray
    | Some "object" -> UAny_object
    | _ -> if vb.union <> None then UAny_object else UAny

and union_def st ~mname ?discriminator v branches =
  let rec expand bs =
    List.concat_map
      (fun b ->
        let vb = flatten st b in
        match vb.union with
        | Some sub when vb.props = [] -> expand sub
        | _ -> [ (b, vb) ])
      bs
  in
  let cases = expand branches in
  let single_enum s =
    match strings "enum" (deref st s) with [ x ] -> Some x | _ -> None
  in
  let tag =
    match cases with
    | [] -> None
    | (_, first) :: _ ->
        let candidates =
          List.filter_map
            (fun (p, s) -> if single_enum s <> None then Some p else None)
            first.props
        in
        (* The discriminator's member first, when it can be the tag. *)
        let candidates =
          match discriminator with
          | Some d when List.mem d candidates ->
              d :: List.filter (( <> ) d) candidates
          | _ -> candidates
        in
        List.find_opt
          (fun p ->
            let values =
              List.map
                (fun (_, vb) ->
                  Option.bind (List.assoc_opt p vb.props) single_enum)
                cases
            in
            List.for_all Option.is_some values
            && List.length (List.sort_uniq compare values) = List.length values)
          candidates
  in
  match tag with
  | None ->
      (* No tag: one constructor per alternative, chosen at decoding time by
         the value's kind and, for objects, member names. *)
      let used = ref [ "Other" ] in
      (* An object alternative without a title is named after a member only
         it has (a required one if possible): With_prompt, With_messages. *)
      (* Failing that, after its members, if no other alternative has the
         same ones and there are at most three: With_mode_and_region. *)
      let distinguishing i (vb : view) =
        let others =
          List.concat
            (List.mapi
               (fun j (_, vb') -> if j = i then [] else List.map fst vb'.props)
               cases)
        in
        let unique =
          List.filter (fun (p, _) -> not (List.mem p others)) vb.props
        in
        let unique = List.filter (fun (p, _) -> snake p <> "") unique in
        match List.find_opt (fun (p, _) -> List.mem p vb.required) unique with
        | Some (p, _) -> Some (snake p)
        | None -> (
            match unique with
            | (p, _) :: _ -> Some (snake p)
            | [] ->
                let members (vb : view) =
                  List.sort compare (List.map fst vb.props)
                in
                let same =
                  List.exists
                    (fun (j, (_, vb')) -> j <> i && members vb' = members vb)
                    (List.mapi (fun j c -> (j, c)) cases)
                in
                let n = List.length vb.props in
                if
                  n >= 1 && n <= 3 && (not same)
                  && List.for_all (fun (p, _) -> snake p <> "") vb.props
                then
                  Some
                    (String.concat "_and_"
                       (List.map (fun (p, _) -> snake p) vb.props))
                else None)
      in
      let ucases =
        List.mapi
          (fun i (b, vb) ->
            let target = deref st b in
            let with_member =
              match (str "title" target, ref_name st b) with
              | None, None -> distinguishing i vb
              | _ -> None
            in
            let hint =
              match (str "title" target, with_member) with
              | Some t, _ -> mname ^ "_" ^ snake t
              | None, Some p -> mname ^ "_with_" ^ p
              | None, None -> Printf.sprintf "%s_%d" mname (i + 1)
            in
            let uty = ty_of st ~hint b in
            let ukind = ukind_of st vb target in
            let base =
              match uty with
              | Named m -> (
                  match Hashtbl.find_opt st.externals m with
                  | Some (base, _) -> base
                  | None -> m)
              | Prim String -> "String"
              | Prim Int | Prim Int64 -> "Int"
              | Prim Float -> "Number"
              | Prim Bool -> "Bool"
              | Prim Json -> "Json"
              | Prim Bytes -> "Bytes"
              | Prim (Scalar _) -> (
                  match str "format" target with
                  | Some f -> module_name f
                  | None -> "Scalar")
              | List _ -> "List"
              | Map _ -> "Map"
              | Nullable _ -> "Nullable"
              | Self -> mname
            in
            let base =
              match (with_member, str "title" target, ref_name st b) with
              | Some p, _, _ -> module_name ("with_" ^ p)
              | None, Some t, None when snake t <> "" -> module_name (snake t)
              | _ -> base
            in
            (* A single string (Stripe's "" to unset a member) is a constant
               constructor, named after it: Empty (see [constant]). *)
            let base =
              match (ukind, uty) with
              | UEnum [ value ], Prim String -> constr_name value
              | _ -> base
            in
            let ucons = uniq !used base in
            used := ucons :: !used;
            (* The alternative's own description first: a sibling of its
               $ref (as OpenAPI 3.1 allows) describes this use. *)
            let udoc =
              match str "description" b with
              | Some d -> Some d
              | None -> (
                  match str "description" target with
                  | Some d -> Some d
                  | None -> str "title" target)
            in
            { ucons; uty; ukind; udoc })
          cases
      in
      (* A union covering every kind of JSON value is just "any value". *)
      let covers k = List.exists (fun c -> List.mem c.ukind k) ucases in
      let object_kind =
        List.exists
          (fun c ->
            match c.ukind with
            | UObject _ | UAny_object | UAny -> true
            | _ -> false)
          ucases
      in
      let string_kind =
        covers [ UString ]
        || List.exists
             (fun c -> match c.ukind with UEnum _ -> true | _ -> false)
             ucases
      in
      let rec untyped = function
        | Prim Json -> true
        | List t | Map t -> untyped t
        | _ -> false
      in
      if
        object_kind && string_kind
        && covers [ UNumber; UInteger ]
        && covers [ UBool ] && covers [ UArray ]
      then (Opaque [ "any JSON value" ], v.descr)
      else if List.for_all (fun c -> untyped c.uty) ucases then
        (* Alternatives that are all untyped (e.g. two free-form objects)
           tell nothing more than a JSON value. *)
        ( Opaque
            (List.sort_uniq compare
               (List.map
                  (fun c ->
                    match c.ukind with
                    | UArray -> "array"
                    | UObject _ | UAny_object -> "object"
                    | _ -> "any JSON value")
                  ucases)),
          v.descr )
      else (Untagged ucases, v.descr)
  | Some tag ->
      let in_all p s =
        List.for_all (fun (_, vb) -> List.assoc_opt p vb.props = Some s) cases
      in
      let hoisted =
        match cases with
        | (_, first) :: _ ->
            List.filter
              (fun (p, s) ->
                p <> tag && (not (List.mem_assoc p v.props)) && in_all p s)
              first.props
        | [] -> []
      in
      let common_props =
        List.filter (fun (p, _) -> p <> tag) v.props @ hoisted
      in
      (* A union with no member of its own but the tag is a variant of
         the whole objects, whose alternatives' own types serve; the
         members that they all have get accessors. *)
      let variant = List.for_all (fun (p, _) -> p = tag) v.props in
      let common_props = if variant then [] else common_props in
      let required_in_all p =
        List.for_all (fun (_, vb) -> List.mem p vb.required) cases
      and required_in_none p =
        List.for_all (fun (_, vb) -> not (List.mem p vb.required)) cases
      in
      let required =
        v.required
        @ List.filter_map
            (fun (p, _) -> if required_in_all p then Some p else None)
            hoisted
      in
      (* Groups of alternatives ([x-oneof]) are for records: the common
         members stay fields of their own. *)
      let common =
        List.map
          (fun (f : field) -> { f with alternative = None })
          (fields_of st ~parent:mname ~required common_props)
      in
      let used = ref [ "Other" ] in
      let cases =
        List.map
          (fun (b, vb) ->
            let tag_value =
              Option.get (single_enum (List.assoc tag vb.props))
            in
            let constr = uniq !used (constr_name tag_value) in
            used := constr :: !used;
            let own =
              List.filter
                (fun (p, _) -> p <> tag && not (List.mem_assoc p common_props))
                vb.props
            in
            let whole =
              if variant && own <> [] then
                match ref_name st b with
                | Some _ -> (
                    match ty_of st ~hint:(mname ^ "_" ^ constr) b with
                    | Named m -> Some m
                    | _ -> None)
                | None -> None
              else None
            in
            let case_module =
              if own = [] then None
              else if whole <> None then whole
              else
                (* Not the alternative's own name, which its whole type
                   keeps, for the unions whose cases hold it. *)
                let base =
                  match ref_name st b with
                  | Some n -> module_name (strip_prefix st n) ^ "_members"
                  | None -> mname ^ "_" ^ String.lowercase_ascii constr
                in
                let key =
                  "case:" ^ base ^ ":"
                  ^ String.concat ","
                      (List.map
                         (fun (k, s) -> k ^ "=" ^ Yojson.Safe.to_string s)
                         own)
                  ^ "|req:"
                  ^ String.concat "," (List.sort compare vb.required)
                in
                match
                  define st ~key ~mname:base (fun cm ->
                      ( (* Only the case's own [required]: case modules are shared between
                           unions (request and response bodies) whose union-level
                           [required] lists differ. *)
                        Record
                          (oneof_groups
                             (fields_of st ~parent:cm ~required:vb.required own)),
                        match vb.descr with
                        | Some d -> Some d
                        | None -> str "title" (deref st b) ))
                with
                | `Ok m -> Some m
                (* The case refers back to a union being defined: the
                   definitions are mutually recursive (see [entries]). *)
                | `Cycle m -> Some m
            in
            { tag_value; constr; case_module; case_whole = whole <> None })
          cases
      in
      if variant then
        (* The members that every alternative has, required in all or in
           none, and whose type is the same in each: no definition of its
           own, which would be one per alternative. *)
        let rec same_type s =
          ref_name st s <> None
          ||
          let s' = deref st s in
          (match (member "enum" s', member "const" s') with
            | None, None -> true
            | _ -> false)
          && member "properties" s' = None
          && member "allOf" s' = None
          && (match (member "anyOf" s', member "oneOf" s') with
            | Some (`List l), _ | None, Some (`List l) -> (
                (* Only [null] beside one type: a union of several would
                   be defined in each alternative. *)
                match
                  List.filter
                    (fun b -> str "type" (deref st b) <> Some "null")
                    l
                with
                | [ b ] -> same_type b
                | _ -> false)
            | _ -> true)
          && (match member "items" s' with
            | Some i -> same_type i
            | None -> true)
          &&
          match member "additionalProperties" s' with
          | Some (`Assoc _ as a) -> same_type a
          | _ -> true
        in
        let shared =
          List.filter
            (fun (p, s) ->
              single_enum s = None
              && same_type s
              && (required_in_all p || required_in_none p))
            hoisted
        in
        let shared =
          List.filter
            (fun (f : field) -> f.ty <> Self && f.alternative = None)
            (fields_of st ~parent:mname
               ~required:
                 (List.filter_map
                    (fun (p, _) -> if required_in_all p then Some p else None)
                    shared)
               shared)
        in
        (Variant { tag; cases; shared }, v.descr)
      else (Union { tag; tag_field = value_name tag; common; cases }, v.descr)

(* The type of an operation's body or response. An inline schema that an
   earlier operation defined (and named) gets an alias named after this
   operation: [module Update_body = Get_result]. *)
let role_ty st ~hint j =
  let jd = deref st j in
  if ref_name st j <> None || is_simple st jd then ty_of st ~hint j
  else
    let key = "i:" ^ Yojson.Safe.to_string jd in
    let reused =
      Hashtbl.mem st.keys key && not (Hashtbl.mem st.in_progress key)
    in
    match ty_of st ~hint j with
    | Named m when reused && m <> hint ->
        let mname = uniq st.used hint in
        st.used <- mname :: st.used;
        st.order <-
          { mname; def = Alias m; doc = None; recursive = [] } :: st.order;
        Named mname
    | t -> t

(* ---------------------------------------------------------------------- *)
(* Form bodies ([multipart/form-data], [application/x-www-form-urlencoded]) *)

(* [format: binary], or OpenAPI 3.1's [contentEncoding: binary], possibly
   as one alternative of an [anyOf]. *)
let is_binary st s =
  let bin b =
    let b = deref st b in
    str "format" b = Some "binary" || str "contentEncoding" b = Some "binary"
  in
  let s = deref st s in
  bin s
  ||
  match (member "oneOf" s, member "anyOf" s) with
  | Some (`List l), _ | None, Some (`List l) -> List.exists bin l
  | _ -> false

(* A string the spec shows uploaded with curl's [@file] syntax: an example
   such as "@document.pdf", or [--form 'file=@...'] in its description. *)
let curl_file st s =
  let d = deref st s in
  let first k = match member k s with Some v -> Some v | None -> member k d in
  str "type" d = Some "string"
  && ((match first "example" with
        | Some (`String e) -> String.starts_with ~prefix:"@" e
        | _ -> false)
     ||
     match first "description" with
     | Some (`String t) -> (
         try
           ignore (Str.search_forward (Str.regexp_string "=@") t 0);
           true
         with Not_found -> false)
     | _ -> false)

let is_enum_ty st = function
  | Named m -> (
      match Hashtbl.find_opt st.externals m with
      | Some (_, enum) -> enum
      | None ->
          List.exists
            (fun e ->
              e.mname = m
              && match e.def with Enum _ | Int_enum _ -> true | _ -> false)
            st.order)
  | _ -> false

let parts_def st ~mname ~urlencoded ~deep j =
  let v = flatten st j in
  let fields = fields_of st ~parent:mname ~required:v.required v.props in
  let parts =
    List.map2
      (fun (f : field) (_, s) ->
        let d = deref st s in
        let kind =
          if is_binary st s || curl_file st s then File
          else
            match (str "type" d, member "items" d) with
            | Some "array", Some items when is_binary st items -> (
                let naming =
                  match str "x-openapi-gen-part-name" s with
                  | Some n -> Some n
                  | None -> str "x-openapi-gen-part-name" d
                in
                match naming with
                | Some "filename" -> Files_by_filename
                | Some "indexed" -> Files_indexed
                | _ -> Files)
            | _ -> (
                match f.ty with
                | Prim (String | Int | Int64 | Float | Bool | Scalar _) -> Text
                | t when is_enum_ty st t -> Text
                | _ ->
                    if List.mem f.json_name deep then Deep_part else Json_part)
        in
        (f, kind))
      fields v.props
  in
  (* Parts with arbitrary names (e.g. a snippet's files, named by the user). *)
  let named =
    match member "additionalProperties" (deref st j) with
    | Some (`Assoc _ as s) ->
        Some
          {
            json_name = "";
            name = uniq (List.map (fun (f : field) -> f.name) fields) "files";
            ty = Prim String;
            required = false;
            nullable = false;
            doc = str "description" (deref st s);
            example = None;
            deprecated = false;
            read_only = false;
            keeps_null = false;
            sent = false;
            absent = None;
            constant = None;
            default = None;
            alternative = None;
          }
    | _ -> None
  in
  (Parts { urlencoded; parts; named }, v.descr)

let form_body st ~hint ~urlencoded ?(deep = []) = function
  | None -> Error "request body without schema"
  | Some s -> (
      let v = flatten st s in
      let additional =
        match member "additionalProperties" (deref st s) with
        | Some (`Assoc _) -> true
        | _ -> false
      in
      if v.union <> None then Error "form request body is a union"
      else if v.props = [] && not additional then
        Error "form request body without properties"
      else
        let key =
          Printf.sprintf "parts:%b:%s:%s" urlencoded (String.concat "," deep)
            (Yojson.Safe.to_string s)
        in
        match
          define st ~key ~mname:hint (fun mname ->
              parts_def st ~mname ~urlencoded ~deep s)
        with
        | `Ok m -> Ok (if urlencoded then Form_body m else Multipart_body m)
        | `Cycle _ -> Error "recursive form request body")

(* ---------------------------------------------------------------------- *)
(* Operations *)

let methods = [ "get"; "post"; "put"; "patch"; "delete" ]

let media_type ct =
  String.trim (String.lowercase_ascii (List.hd (String.split_on_char ';' ct)))

let is_json ct =
  let ct = media_type ct in
  ct = "application/json" || String.ends_with ~suffix:"+json" ct

(* The JSON content of a request body, of those listed: [application/json],
   else [application/merge-patch+json], else the first [+json] one. *)
let json_content l =
  let find p = List.find_opt (fun (ct, _) -> p (media_type ct)) l in
  match find (( = ) "application/json") with
  | Some c -> Some c
  | None -> (
      match find (( = ) "application/merge-patch+json") with
      | Some c -> Some c
      | None -> find is_json)

(* The name of a response's media type, for the operation that asks for
   it: [diff] for [application/vnd.github.diff], [star] for
   [application/vnd.github.v3.star+json], [ndjson] for
   [application/x-ndjson]. *)
let media_suffix mt =
  match mt with
  | "text/plain" -> "text"
  | "application/octet-stream" -> "bytes"
  | _ ->
      let after c s =
        match String.rindex_opt s c with
        | Some i -> String.sub s (i + 1) (String.length s - i - 1)
        | None -> s
      in
      let before c s =
        match String.index_opt s c with Some i -> String.sub s 0 i | None -> s
      in
      let sub = after '.' (before '+' (after '/' mt)) in
      snake
        (if String.starts_with ~prefix:"x-" sub then
           String.sub sub 2 (String.length sub - 2)
         else sub)

(* The result of an envelope, if the profile has one (Cloudflare's:
   {success, errors, messages, result, result_info}), or the body. *)
(* A JSON response's type: an option if the response says it may be null
   (a nullable $ref: [nullable] next to it, or OpenAPI 3.1's [anyOf] with
   [null]); not if the schema it refers to does (GitHub's
   nullable-integration, the response of GET /app). *)
let json_response_ty st ~hint s =
  let t = role_ty st ~hint:(hint ^ "_response") s in
  match t with
  | Prim Json -> t (* null included *)
  | _ -> if bool "nullable" s then Nullable t else t

let response_of st ~meth ~hint ~query_names ~link ~pages s =
  let v = flatten st s in
  let has p = List.mem_assoc p v.props in
  (* A DELETE whose result is an object without members: checked live
     (KV, D1, Queues, R2), the result is [null] or [{}]. Other methods keep
     it, as a JSON value: setting an R2 bucket lock returns the rules, for
     instance. *)
  let empty_object r =
    let vr = flatten st r in
    vr.props = [] && vr.union = None
    && vr.prim_type = Some "object"
    && member "additionalProperties" (deref st r) = None
  in
  match st.profile.envelope with
  | Some env when env.is_envelope has -> (
      match List.assoc_opt env.result v.props with
      | None -> Unit_envelope
      | Some r
        when env.empty_delete_is_unit && meth = "delete" && empty_object r ->
          Unit_envelope
      | Some r -> (
          let rd = deref st r in
          match (str "type" rd, member "items" rd) with
          | Some "array", Some items when has env.page_info ->
              Page_response (role_ty st ~hint:(hint ^ "_item") items)
          | _ ->
              Result_response
                ( role_ty st ~hint:(hint ^ "_result") r,
                  bool "nullable" rd || bool "nullable" r )))
  | _ -> (
      (* An object around the list: its one array member (with maybe a
         total_count). *)
      let array_members =
        List.filter_map
          (fun (k, p) ->
            let p = deref st p in
            match (str "type" p, member "items" p) with
            | Some "array", Some items -> Some (k, items)
            | _ -> None)
          v.props
      in
      (* The member that holds a page's items. *)
      let items_member (p : Profile.list_pages) =
        if p.any_items then
          match array_members with [ (k, _) ] -> Some k | _ -> None
        else Some p.items
      in
      (* Whether the response has the member [k], in the objects that
         [path] leads to. *)
      let rec holds props path k =
        match path with
        | [] -> List.mem_assoc k props
        | m :: rest -> (
            match List.assoc_opt m props with
            | Some s -> holds (flatten st s).props rest k
            | None -> false)
      in
      (* A paginated list: one of the profile's shapes, from an operation
         that takes its cursor. *)
      let page_style (p : Profile.list_pages) =
        (p.items <> "" || p.any_items)
        && (p.next_url || List.mem p.param query_names)
        && (match p.more with Some m -> has m | None -> true)
        &&
        match
          Option.bind (items_member p) (fun k -> List.assoc_opt k v.props)
        with
        | Some items when str "type" (deref st items) = Some "array" ->
            if p.in_last_item then
              (* The items have the cursor member. *)
              match member "items" (deref st items) with
              | Some i -> holds (flatten st i).props p.next_in p.next
              | None -> false
            else if p.next_in = [] then has p.next
            else holds v.props p.next_in p.next
        | _ -> false
      in
      let link_param =
        if link then
          List.find_opt (fun p -> List.mem p query_names) st.profile.link_pages
        else None
      in
      match
        ( link_param,
          str "type" (deref st s),
          member "items" (deref st s),
          array_members )
      with
      | Some param, Some "array", Some items, _ ->
          Link_list (role_ty st ~hint:(hint ^ "_item") items, param, None)
      | Some param, _, _, [ (k, items) ] ->
          Link_list (role_ty st ~hint:(hint ^ "_item") items, param, Some k)
      | _, Some "array", Some items, _ -> (
          (* A page that is the array of items, whose last one has the
             cursor. *)
          let bare (p : Profile.list_pages) =
            p.items = "" && (not p.any_items) && p.in_last_item
            && List.mem p.param query_names
            && holds (flatten st items).props p.next_in p.next
          in
          match List.find_opt bare pages with
          | Some p -> List_page (role_ty st ~hint:(hint ^ "_item") items, p)
          | None -> Json_response (json_response_ty st ~hint s))
      | _ -> (
          match List.find_opt page_style pages with
          | Some p -> (
              let k = Option.get (items_member p) in
              match member "items" (deref st (List.assoc k v.props)) with
              | Some items ->
                  List_page
                    ( role_ty st ~hint:(hint ^ "_item") items,
                      { p with items = k } )
              | None -> Json_response (json_response_ty st ~hint s))
          | None -> Json_response (json_response_ty st ~hint s)))

let operations st ~group =
  let paths =
    match member "paths" st.spec with Some (`Assoc l) -> l | _ -> []
  in
  let ops = ref [] and skipped = ref [] in
  List.iter
    (fun (spec_path, item) ->
      (* A query in a path ("/v1/messages?beta=true") is a fixed part of the
         operations' query. *)
      let path, fixed_query =
        match String.index_opt spec_path '?' with
        | None -> (spec_path, [])
        | Some i ->
            ( String.sub spec_path 0 i,
              List.filter_map
                (fun kv ->
                  match String.index_opt kv '=' with
                  | Some j ->
                      Some
                        ( String.sub kv 0 j,
                          String.sub kv (j + 1) (String.length kv - j - 1) )
                  | None -> if kv = "" then None else Some (kv, ""))
                (String.split_on_char '&'
                   (String.sub spec_path (i + 1)
                      (String.length spec_path - i - 1))) )
      in
      List.iter
        (fun meth ->
          match member meth item with
          | Some o when st.profile.group ~path:spec_path o = Some group -> (
              let methods_here =
                List.filter (fun m -> member m item <> None) methods
              in
              let fn =
                value_name
                  (Option.value ~default:"op"
                     (st.profile.method_name ~group ~path:spec_path
                        ~methods:methods_here o))
              in
              let hint = module_name fn in
              let skip reason =
                skipped :=
                  { sk_fn = fn; sk_meth = meth; sk_path = path; reason }
                  :: !skipped
              in
              (* A parameter of the path that no parameter declares: the
                 operation is skipped, before its types are defined. *)
              let undeclared =
                let declared =
                  List.filter_map
                    (fun p ->
                      let p = deref st p in
                      if str "in" p = Some "path" then str "name" p else None)
                    ((match member "parameters" o with
                       | Some (`List l) -> l
                       | _ -> [])
                    @
                    match member "parameters" item with
                    | Some (`List l) -> l
                    | _ -> [])
                in
                List.find_map
                  (function
                    | Str.Delim d ->
                        let name = String.sub d 1 (String.length d - 2) in
                        if List.mem name declared then None else Some name
                    | Str.Text _ -> None)
                  (Str.full_split (Str.regexp "{[^}]*}") path)
              in
              if undeclared <> None then
                skip ("path parameter not declared: " ^ Option.get undeclared)
              else
                let body_content =
                  Option.bind (member "requestBody" o) (fun rb ->
                      member "content" (deref st rb))
                in
                (* Form bodies are typed after all the other types of the
                 group (see [resolve] below), so that adding them does not
                 move existing definitions. *)
                let body, deferred =
                  match body_content with
                  | None -> (Ok None, None)
                  | Some (`Assoc l) -> (
                      let media ct =
                        String.trim
                          (String.lowercase_ascii
                             (List.hd (String.split_on_char ';' ct)))
                      in
                      let schema_of ct =
                        Option.map
                          (fun (_, c) -> member "schema" c)
                          (List.find_opt (fun (c, _) -> media c = ct) l)
                      in
                      let body_required =
                        match
                          Option.map (deref st) (member "requestBody" o)
                        with
                        | Some rb -> bool "required" rb
                        | None -> false
                      in
                      (* Fields of a form (urlencoded or multipart) in the
                       deepObject style. *)
                      let deep_of ct =
                        match List.find_opt (fun (c, _) -> media c = ct) l with
                        | Some (_, c) -> (
                            match member "encoding" c with
                            | Some (`Assoc e) ->
                                List.filter_map
                                  (fun (k, v) ->
                                    if str "style" v = Some "deepObject" then
                                      Some k
                                    else None)
                                  e
                            | _ -> [])
                        | None -> []
                      in
                      let form =
                        match schema_of "multipart/form-data" with
                        | Some s -> Some (false, s)
                        | None ->
                            Option.map
                              (fun s -> (true, s))
                              (schema_of "application/x-www-form-urlencoded")
                      in
                      (* An operation that also takes JSON or raw bytes keeps
                       that body, and gets a second function for the
                       multipart one. *)
                      let variant =
                        match form with
                        | Some (false, s) -> Some (`Variant s)
                        | _ -> None
                      in
                      match json_content l with
                      | Some (_, c) -> (
                          match member "schema" c with
                          | Some s ->
                              ( Ok
                                  (Some
                                     (Json_body
                                        (role_ty st ~hint:(hint ^ "_body") s))),
                                variant )
                          | None ->
                              (* No schema: an optional body is left out (GitHub's
                               repos/get-content declares one with examples
                               only); a required one is any JSON. *)
                              let required =
                                match
                                  Option.map (deref st) (member "requestBody" o)
                                with
                                | Some rb -> bool "required" rb
                                | None -> false
                              in
                              if required then
                                (Ok (Some (Json_body (Prim Json))), variant)
                              else (Ok None, variant))
                      | None -> (
                          (* Bytes or text: the caller provides the encoded body. *)
                          match
                            List.find_opt
                              (fun (ct, _) ->
                                let m = media ct in
                                not
                                  (String.starts_with ~prefix:"multipart/" m
                                  || m = "application/x-www-form-urlencoded"))
                              l
                          with
                          | Some (ct, _) -> (Ok (Some (Raw_body ct)), variant)
                          | None -> (
                              match form with
                              | Some (urlencoded, s) ->
                                  let deep =
                                    deep_of
                                      (if urlencoded then
                                         "application/x-www-form-urlencoded"
                                       else "multipart/form-data")
                                  in
                                  ( Ok None,
                                    Some
                                      (`Form (urlencoded, s, body_required, deep))
                                  )
                              | None ->
                                  ( Error
                                      ("request body is "
                                      ^ String.concat ", " (List.map fst l)),
                                    None ))))
                  | Some _ -> (Error "unexpected request body", None)
                in
                (* The other media types of a JSON response (GitHub's diff,
                 patch and sha of a commit, Cloudflare's CSV): an
                 operation each, which asks for it. *)
                let alternatives = ref [] in
                let response =
                  let responses =
                    Option.value ~default:(`Assoc []) (member "responses" o)
                  in
                  let codes =
                    match responses with `Assoc l -> List.map fst l | _ -> []
                  in
                  let success c = String.length c = 3 && c.[0] = '2' in
                  let chosen =
                    List.find_opt
                      (fun code -> List.mem code codes)
                      [ "200"; "201"; "202"; "2XX"; "204" ]
                  in
                  (* A GET that answers 204 for yes and 404 for no
                   (GitHub's "check" operations): a [bool]. *)
                  let exists =
                    meth = "get"
                    && List.filter success codes = [ "204" ]
                    && List.mem "404" codes
                  in
                  (* Another 2xx without content (GitHub's 204 when nothing
                   changed): the response is optional. *)
                  let other_empty =
                    List.exists
                      (fun c ->
                        success c && Some c <> chosen
                        &&
                        match
                          Option.bind (member c responses) (fun r ->
                              member "content" (deref st r))
                        with
                        | None | Some (`Assoc []) -> true
                        | _ -> false)
                      codes
                  in
                  let optional = function
                    | Ok (Json_response (Nullable _ | Prim Json) as r) -> Ok r
                    | Ok (Json_response t) when other_empty ->
                        Ok (Json_response (Nullable t))
                    | r -> r
                  in
                  (* Other 2xx responses with a JSON body of another schema
                   (GitHub's 202 [{}] while statistics are computed): the
                   response is a union of them, one constructor per status
                   (Success, Created, Accepted...), told apart by the body as untagged
                   unions are (runners do not pass the status to codecs). *)
                  let json_schema c =
                    Option.bind (member c responses) (fun r ->
                        match member "content" (deref st r) with
                        | Some (`Assoc l) -> (
                            match
                              List.find_opt (fun (ct, _) -> is_json ct) l
                            with
                            | Some (_, c) -> member "schema" c
                            | None -> None)
                        | _ -> None)
                  in
                  let others =
                    match Option.bind chosen json_schema with
                    | None -> []
                    | Some s0 ->
                        List.filter_map
                          (fun c ->
                            if success c && Some c <> chosen then
                              match json_schema c with
                              | Some s when s <> s0 -> Some (c, s)
                              | _ -> None
                            else None)
                          codes
                  in
                  let by_status = function
                    | Ok (Json_response t0) when others <> [] -> (
                        let name c =
                          match c with
                          | "200" | "2XX" ->
                              "Success" (* not Ok: the result's *)
                          | "201" -> "Created"
                          | "202" -> "Accepted"
                          | "203" -> "Non_authoritative"
                          | "206" -> "Partial_content"
                          | "207" -> "Multi_status"
                          | c -> "Status_" ^ c
                        in
                        let code0 = Option.get chosen
                        and s0 = Option.get (Option.bind chosen json_schema) in
                        let alternatives =
                          (code0, s0, t0)
                          :: List.map
                               (fun (c, s) ->
                                 ( c,
                                   s,
                                   role_ty st
                                     ~hint:(hint ^ "_" ^ snake (name c))
                                     s ))
                               others
                        in
                        let rec untyped = function
                          | Prim Json -> true
                          | List t | Map t -> untyped t
                          | _ -> false
                        in
                        if
                          List.for_all (fun (_, _, t) -> untyped t) alternatives
                        then Ok (Json_response t0)
                        else
                          (* 200 and 2XX are both Success: the second is Success_2. *)
                          let used = ref [ "Other" ] in
                          let ucases =
                            List.map
                              (fun (c, s, t) ->
                                let target = deref st s in
                                let ucons = uniq !used (name c) in
                                used := ucons :: !used;
                                {
                                  ucons;
                                  uty = t;
                                  ukind = ukind_of st (flatten st s) target;
                                  udoc =
                                    Some
                                      (Printf.sprintf "Status %s%s" c
                                         (match
                                            str "description"
                                              (deref st
                                                 (Option.get
                                                    (member c responses)))
                                          with
                                         | Some d when d <> "" -> ": " ^ d
                                         | _ -> "."));
                                })
                              alternatives
                          in
                          (* The operation's, by its path: names are made
                           distinct later (stats, stats_2). *)
                          match
                            define st
                              ~key:("status:" ^ meth ^ " " ^ spec_path)
                              ~mname:(hint ^ "_response")
                              (fun _ ->
                                ( Untagged ucases,
                                  Some "The response, by status." ))
                          with
                          | `Ok m -> Ok (Json_response (Named m))
                          | `Cycle _ -> Ok (Json_response t0))
                    | r -> r
                  in
                  optional @@ by_status
                  @@
                  match
                    Option.bind chosen (fun code -> member code responses)
                  with
                  | Some r -> (
                      match member "content" (deref st r) with
                      | None | Some (`Assoc []) ->
                          Ok
                            (if exists then Exists_response else Empty_response)
                      | Some (`Assoc l) -> (
                          let json =
                            match
                              List.find_opt
                                (fun (ct, _) ->
                                  media_type ct = "application/json")
                                l
                            with
                            | Some _ as j -> j
                            | None ->
                                List.find_opt (fun (ct, _) -> is_json ct) l
                          in
                          match json with
                          | Some (json_ct, c) -> (
                              match member "schema" c with
                              | Some s ->
                                  let pages =
                                    Option.value
                                      (st.profile.operation_pages o)
                                      ~default:st.profile.pages
                                  in
                                  let query_names =
                                    List.filter_map
                                      (fun p ->
                                        let p = deref st p in
                                        if str "in" p = Some "query" then
                                          str "name" p
                                        else None)
                                      ((match member "parameters" o with
                                         | Some (`List l) -> l
                                         | _ -> [])
                                      @
                                      match member "parameters" item with
                                      | Some (`List l) -> l
                                      | _ -> [])
                                  in
                                  (* A Link response header (pagination). *)
                                  let link =
                                    match member "headers" (deref st r) with
                                    | Some (`Assoc l) ->
                                        List.exists
                                          (fun (k, _) ->
                                            String.lowercase_ascii k = "link")
                                          l
                                    | _ -> false
                                  in
                                  alternatives :=
                                    List.filter_map
                                      (fun (ct, c) ->
                                        let mt = media_type ct in
                                        let schema = member "schema" c in
                                        if
                                          ct = json_ct
                                          || mt = "text/event-stream"
                                          || String.starts_with
                                               ~prefix:"multipart/" mt
                                          (* another JSON variant of the same schema *)
                                          || (is_json mt && schema = Some s)
                                        then None
                                        else
                                          let suffix = media_suffix mt in
                                          match schema with
                                          | Some s'
                                            when schema_type (deref st s')
                                                 <> Some "string" ->
                                              Some
                                                ( mt,
                                                  suffix,
                                                  response_of st ~meth
                                                    ~hint:(hint ^ "_" ^ suffix)
                                                    ~query_names ~link ~pages s'
                                                )
                                          | _ -> Some (mt, suffix, Text_response))
                                      l;
                                  Ok
                                    (response_of st ~meth ~hint ~query_names
                                       ~link ~pages s)
                              | None -> Ok (Json_response (Prim Json)))
                          | None -> Ok Text_response)
                      | Some _ -> Error "unexpected response content")
                  | None ->
                      if
                        List.exists
                          (fun c -> String.length c = 3 && c.[0] = '3')
                          codes
                      then Ok Redirect_response
                      else Ok Empty_response
                in
                match (body, response) with
                | Ok body, Ok response ->
                    (* Parameters may be declared on the path item and
                     refined by the operation. *)
                    let all =
                      let key p =
                        let p = deref st p in
                        (str "name" p, str "in" p)
                      in
                      let op_params =
                        match member "parameters" o with
                        | Some (`List l) -> l
                        | _ -> []
                      in
                      let path_params =
                        match member "parameters" item with
                        | Some (`List l) -> l
                        | _ -> []
                      in
                      List.filter
                        (fun p ->
                          not (List.exists (fun q -> key q = key p) op_params))
                        path_params
                      @ op_params
                    in
                    let params =
                      match Some (`List all) with
                      | Some (`List l) ->
                          List.filter_map
                            (fun p ->
                              let p = deref st p in
                              let loc =
                                match str "in" p with
                                | Some "path" -> Some Path
                                | Some "query" -> Some Query
                                (* Content-Length is computed by the transport *)
                                | Some "header"
                                  when let n =
                                         String.lowercase_ascii
                                           (Option.value ~default:""
                                              (str "name" p))
                                       in
                                       n <> "content-length"
                                       && not
                                            (List.mem_assoc n
                                               st.profile.client_headers) ->
                                    Some Header
                                | _ -> None
                              in
                              match (loc, str "name" p) with
                              | Some loc, Some wire_name ->
                                  let s =
                                    Option.value ~default:(`Assoc [])
                                      (member "schema" p)
                                  in
                                  let pty =
                                    small_integer ~profile:st.profile
                                      ~name:wire_name (deref st s)
                                      (ty_of ~param:true st
                                         ~hint:(hint ^ "_" ^ snake wire_name)
                                         s)
                                  in
                                  (* A path parameter with a default, of a
                                   string or integer type, is optional. *)
                                  let pdefault =
                                    if loc <> Path then None
                                    else
                                      match
                                        (pty, member "default" (deref st s))
                                      with
                                      | Prim String, Some (`String d) ->
                                          Some (Printf.sprintf "%S" d, d)
                                      | Prim Int, Some (`Int n) ->
                                          Some
                                            ( (if n < 0 then
                                                 Printf.sprintf "(%d)" n
                                               else string_of_int n),
                                              string_of_int n )
                                      | _ -> None
                                  in
                                  Some
                                    {
                                      wire_name;
                                      label = value_name wire_name;
                                      loc;
                                      pty;
                                      prequired =
                                        (bool "required" p || loc = Path)
                                        && pdefault = None;
                                      pdefault;
                                      (* A header's list is one comma-separated value
                                       (style simple), whatever [explode]. *)
                                      pexplode =
                                        (loc <> Header
                                        &&
                                        match member "explode" p with
                                        | Some (`Bool b) -> b
                                        | _ -> true);
                                      pdeep = str "style" p = Some "deepObject";
                                      reserved =
                                        loc = Path
                                        && (st.profile.reserved_paths
                                            && bool "allowReserved" p
                                           (* GitHub's mark of a parameter that spans
                                            segments: a Git ref, a file's path. *)
                                           || bool "x-multi-segment" p);
                                      pencoder = None;
                                      pdoc =
                                        (match str "description" p with
                                        | Some d -> Some d
                                        | None -> str "description" (deref st s));
                                    }
                              | _ -> None)
                            l
                      | _ -> []
                    in
                    let body_doc =
                      Option.bind (member "requestBody" o) (fun rb ->
                          str "description" (deref st rb))
                    in
                    (* The operation, as the profile's hooks see it. *)
                    let profile_op =
                      let body_members =
                        match (body, body_content) with
                        | Some (Json_body _), Some (`Assoc l) -> (
                            match json_content l with
                            | Some (_, c) -> (
                                match member "schema" c with
                                | Some s ->
                                    List.map
                                      (fun (k, v) -> (k, deref st v))
                                      (flatten st s).props
                                | None -> [])
                            | None -> [])
                        | _ -> []
                      in
                      {
                        Profile.meth;
                        path = spec_path;
                        operation = o;
                        parameters = List.map (deref st) all;
                        content_types =
                          (match body_content with
                          | Some (`Assoc l) ->
                              List.map (fun (c, _) -> media_type c) l
                          | _ -> []);
                        body_members;
                      }
                    in
                    let merge_patch =
                      match (body, body_content) with
                      | Some (Json_body _), Some (`Assoc _) ->
                          st.profile.merge_patch profile_op
                      | _ -> false
                    in
                    let params =
                      List.map
                        (fun p ->
                          if p.loc = Path then
                            {
                              p with
                              pencoder =
                                st.profile.path_encoder profile_op
                                  ~name:p.wire_name ~reserved:p.reserved;
                            }
                          else p)
                        params
                    in
                    let json_content_type =
                      match (body, body_content) with
                      | Some (Json_body _), Some (`Assoc l) -> (
                          match json_content l with
                          | Some (ct, _)
                            when media_type ct <> "application/json" ->
                              Some (media_type ct)
                          | _ -> None)
                      | _ -> None
                    in
                    let op =
                      {
                        fn;
                        meth;
                        path;
                        fixed_query;
                        params;
                        body;
                        body_doc;
                        response;
                        json_content_type;
                        base_url = st.profile.base_url ~spec:st.spec o;
                        summary = str "summary" o;
                        description = str "description" o;
                        deprecated = bool "deprecated" o;
                        extra_docs = st.profile.docs o;
                        merge_patch;
                        accept = None;
                        fixed_headers = st.profile.operation_headers profile_op;
                        secret = bool "x-openapi-gen-secret" o;
                        idempotency_key =
                          List.find_opt
                            (fun p ->
                              p.loc = Header
                              && List.exists
                                   (fun h ->
                                     String.lowercase_ascii h
                                     = String.lowercase_ascii p.wire_name)
                                   st.profile.idempotency_headers)
                            params;
                      }
                    in
                    let alternative (mt, suffix, response) =
                      let note =
                        Printf.sprintf
                          "Asks for the response as `%s` (the request's \
                           `Accept`)."
                          mt
                      in
                      ( {
                          op with
                          fn = fn ^ "_" ^ suffix;
                          response;
                          accept = Some mt;
                          description =
                            Some
                              (match op.description with
                              | Some d -> note ^ "\n\n" ^ d
                              | None -> note);
                        },
                        deferred )
                    in
                    ops :=
                      List.rev_append
                        (List.map alternative !alternatives)
                        ((op, deferred) :: !ops)
                | Error e, _ | _, Error e -> skip e)
          | _ -> ())
        methods)
    paths;
  let resolve ((op : op), deferred) =
    let skip fn reason =
      skipped :=
        { sk_fn = fn; sk_meth = op.meth; sk_path = op.path; reason } :: !skipped
    in
    match deferred with
    | None -> [ op ]
    | Some (`Form (urlencoded, s, required, deep)) -> (
        match
          form_body st ~hint:(module_name op.fn ^ "_body") ~urlencoded ~deep s
        with
        | Ok b -> [ { op with body = Some b } ]
        (* An optional form without fields (Stripe's GETs declare one): no
           body. *)
        | Error "form request body without properties" when not required ->
            [ op ]
        | Error e ->
            skip op.fn e;
            [])
    | Some (`Variant s) -> (
        let fn = op.fn ^ "_multipart" in
        match
          form_body st ~hint:(module_name fn ^ "_body") ~urlencoded:false s
        with
        | Ok b ->
            let note = "Sends the request body as `multipart/form-data`." in
            [
              op;
              {
                op with
                fn;
                body = Some b;
                description =
                  Some
                    (match op.description with
                    | Some d -> note ^ "\n\n" ^ d
                    | None -> note);
              };
            ]
        | Error e ->
            skip fn e;
            [ op ])
  in
  let ops = List.concat_map resolve (List.rev !ops) in
  (* Labels must be distinct: a query parameter may share its name with a
     path parameter. *)
  let dedupe_labels op =
    let used = ref [ "body" ] in
    let params =
      List.map
        (fun p ->
          let base =
            if List.mem p.label !used && p.loc <> Path then
              p.label ^ if p.loc = Query then "_query" else "_header"
            else p.label
          in
          let label = uniq !used base in
          used := label :: !used;
          { p with label })
        op.params
    in
    { op with params }
  in
  (* Function names must be distinct within a group: the same method name is
     often used for the account- and zone-scoped variants of an endpoint. *)
  (* Path parameters first, in the order of the path (/zones/{zone_id}/
     dns_records/{dns_record_id}: zone_id, then dns_record_id), then the
     others, in the spec's order. *)
  let path_order op =
    let pos p =
      try
        Str.search_forward
          (Str.regexp_string ("{" ^ p.wire_name ^ "}"))
          op.path 0
      with Not_found -> max_int
    in
    let path, others = List.partition (fun p -> p.loc = Path) op.params in
    {
      op with
      params =
        List.stable_sort (fun a b -> compare (pos a) (pos b)) path @ others;
    }
  in
  let ops = List.map (fun op -> dedupe_labels (path_order op)) ops in
  let scope op = st.profile.scope ~name:op.fn op.path in
  let count fn = List.length (List.filter (fun o -> o.fn = fn) ops) in
  let used = ref [] in
  let ops =
    List.map
      (fun op ->
        let base =
          if count op.fn > 1 then
            match scope op with "" -> op.fn | s -> op.fn ^ "_" ^ s
          else op.fn
        in
        let fn = uniq !used base in
        used := fn :: !used;
        { op with fn })
      ops
  in
  (ops, List.rev !skipped)

(* The definitions, dependencies first: the order in which they were
   defined, except for mutually recursive definitions (strongly connected
   components of the references), which go together, at the first place
   where all they depend on is defined. *)
let entries st =
  let order = Array.of_list (List.rev st.order) in
  let n = Array.length order in
  let index = Hashtbl.create n in
  Array.iteri (fun i e -> Hashtbl.replace index e.mname i) order;
  let rec refs acc = function
    | Named m -> (
        match Hashtbl.find_opt index m with Some i -> i :: acc | None -> acc)
    | List t | Map t | Nullable t -> refs acc t
    | Prim _ | Self -> acc
  in
  let fields acc = List.fold_left (fun acc (f : field) -> refs acc f.ty) acc in
  let deps =
    Array.map
      (fun e ->
        match e.def with
        | Record fs -> fields [] fs
        | Union { common; cases; _ } ->
            List.fold_left
              (fun acc c ->
                match c.case_module with
                | Some m -> refs acc (Named m)
                | None -> acc)
              (fields [] common) cases
        | Variant { cases; shared; _ } ->
            List.fold_left
              (fun acc c ->
                match c.case_module with
                | Some m -> refs acc (Named m)
                | None -> acc)
              (fields [] shared) cases
        | Untagged cases ->
            List.fold_left (fun acc c -> refs acc c.uty) [] cases
        | Parts { parts; named; _ } ->
            fields [] (List.map fst parts @ Option.to_list named)
        | Alias m -> refs [] (Named m)
        | Enum _ | Int_enum _ | Opaque _ -> [])
      order
  in
  (* Tarjan's algorithm *)
  let comp = Array.make n (-1)
  and low = Array.make n 0
  and num = Array.make n (-1) in
  let stack = ref []
  and on_stack = Array.make n false
  and counter = ref 0
  and ncomps = ref 0 in
  let rec visit v =
    num.(v) <- !counter;
    low.(v) <- !counter;
    incr counter;
    stack := v :: !stack;
    on_stack.(v) <- true;
    List.iter
      (fun w ->
        if num.(w) < 0 then (
          visit w;
          low.(v) <- min low.(v) low.(w))
        else if on_stack.(w) then low.(v) <- min low.(v) num.(w))
      deps.(v);
    if low.(v) = num.(v) then (
      let rec pop () =
        match !stack with
        | w :: rest ->
            stack := rest;
            on_stack.(w) <- false;
            comp.(w) <- !ncomps;
            if w <> v then pop ()
        | [] -> ()
      in
      pop ();
      incr ncomps)
  in
  for v = 0 to n - 1 do
    if num.(v) < 0 then visit v
  done;
  let members = Array.make !ncomps [] in
  for v = n - 1 downto 0 do
    members.(comp.(v)) <- v :: members.(comp.(v))
  done;
  (* Stable topological sort of the components, by their first member. *)
  let emitted = Array.make !ncomps false in
  let ready c =
    List.for_all
      (fun v ->
        List.for_all (fun w -> comp.(w) = c || emitted.(comp.(w))) deps.(v))
      members.(c)
  in
  let pending =
    ref
      (List.sort_uniq compare
         (List.init n (fun v -> (List.hd members.(comp.(v)), comp.(v)))))
  in
  let out = ref [] in
  while !pending <> [] do
    let ((_, c) as next) =
      match List.find_opt (fun (_, c) -> ready c) !pending with
      | Some x -> x
      | None -> List.hd !pending
    in
    pending := List.filter (fun x -> x <> next) !pending;
    emitted.(c) <- true;
    let group = members.(c) in
    let recursive =
      match group with
      | [ v ] when not (List.mem v deps.(v)) -> []
      | _ -> List.map (fun v -> order.(v).mname) group
    in
    List.iter (fun v -> out := { (order.(v)) with recursive } :: !out) group
  done;
  List.rev !out

(* The modules a definition refers to. *)
let deps e =
  let rec names acc = function
    | Named m -> m :: acc
    | List t | Map t | Nullable t -> names acc t
    | Prim _ | Self -> acc
  in
  let fields acc = List.fold_left (fun acc (f : field) -> names acc f.ty) acc in
  match e.def with
  | Record fs -> fields [] fs
  | Union u ->
      fields (List.filter_map (fun c -> c.case_module) u.cases) u.common
  | Variant u ->
      fields (List.filter_map (fun c -> c.case_module) u.cases) u.shared
  | Untagged cs -> List.fold_left (fun acc c -> names acc c.uty) [] cs
  | Alias m -> [ m ]
  | Parts p -> fields [] (List.map fst p.parts)
  | Enum _ | Int_enum _ | Opaque _ -> []

(* The modules of the types of operations' request bodies. *)
let body_modules ops =
  let rec names acc = function
    | Named m -> m :: acc
    | List t | Map t | Nullable t -> names acc t
    | Prim _ | Self -> acc
  in
  List.concat_map
    (fun op ->
      match op.body with
      | Some (Json_body t) -> names [] t
      | Some (Multipart_body m | Form_body m) -> [ m ]
      | Some (Raw_body _) | None -> [])
    ops

(* The definitions reachable from modules [roots] are sent in requests:
   their members that are optional, nullable and not set by the server
   keep [null] apart from absent ([keeps_null]), so that a request can send
   [null] (to clear a setting) and a value read can be sent back as it
   was. *)
let mark_sent entries roots =
  let tbl = Hashtbl.create 64 in
  List.iter (fun e -> Hashtbl.replace tbl e.mname e) entries;
  let sent = Hashtbl.create 64 in
  let rec visit m =
    if not (Hashtbl.mem sent m) then (
      Hashtbl.add sent m ();
      Option.iter (fun e -> List.iter visit (deps e)) (Hashtbl.find_opt tbl m))
  in
  List.iter visit roots;
  (* A member whose absence stands for a value ([absent]) is plain: no
     [null] to keep apart. *)
  let mark (f : field) =
    {
      f with
      keeps_null =
        (not f.required) && f.nullable && (not f.read_only) && f.absent = None
        && f.alternative = None;
      sent = true;
    }
  in
  List.map
    (fun e ->
      if not (Hashtbl.mem sent e.mname) then e
      else
        match e.def with
        | Record fs -> { e with def = Record (List.map mark fs) }
        | Union u ->
            { e with def = Union { u with common = List.map mark u.common } }
        | _ -> e)
    entries
  |> List.map (fun e ->
      (* A variant's accessors have the type of its alternatives' members:
         kept apart from [null] when the alternatives are sent, left out
         when only some are. *)
      match e.def with
      | Variant ({ shared = _ :: _; _ } as u) -> (
          let sent =
            List.sort_uniq compare
              (List.filter_map
                 (fun c -> Option.map (Hashtbl.mem sent) c.case_module)
                 u.cases)
          in
          match sent with
          | [ true ] ->
              {
                e with
                def = Variant { u with shared = List.map mark u.shared };
              }
          | [ false ] | [] -> e
          | _ ->
              {
                e with
                def =
                  Variant
                    {
                      u with
                      shared =
                        List.filter
                          (fun (f : field) -> not (mark f).keeps_null)
                          u.shared;
                    };
              })
      | _ -> e)

(* In the types reachable from a request body, see [mark_sent]. *)
let mark_nulls entries ops = mark_sent entries (body_modules ops)

(* Merge patches ([op.merge_patch]): the modules of the bodies of the
   operations whose body is one. *)
let patch_roots ops =
  List.filter_map
    (fun op ->
      match op.body with
      | Some (Json_body (Named m)) when op.merge_patch -> Some m
      | _ -> None)
    ops

(* The modules that get merge-patch items ([type patch], [patch_jsont],
   [patch], [patch_of]: see Emit): the records reachable from modules
   [roots] through members not read-only (not through lists or maps, sent
   whole), and the aliases of such records. [external_ m]: whether a
   module not in [entries] (defined elsewhere) has them, asked once for
   each one reached. *)
let patches ?(external_ = fun _ -> false) entries roots =
  let tbl = Hashtbl.create 64 in
  List.iter (fun e -> Hashtbl.replace tbl e.mname e) entries;
  let result = Hashtbl.create 64 in
  let rec visit m =
    match Hashtbl.find_opt result m with
    | Some b -> b
    | None -> (
        match Hashtbl.find_opt tbl m with
        | None ->
            let b = external_ m in
            Hashtbl.replace result m b;
            b
        | Some { def = Alias t; _ } ->
            Hashtbl.replace result m false;
            let b = visit t in
            Hashtbl.replace result m b;
            b
        | Some { def = Record fs; _ } ->
            Hashtbl.replace result m true;
            List.iter
              (fun (f : field) ->
                match f.ty with
                | Named n when not f.read_only -> ignore (visit n)
                | _ -> ())
              fs;
            true
        | Some _ ->
            Hashtbl.replace result m false;
            false)
  in
  List.iter (fun m -> ignore (visit m)) roots;
  List.filter (fun e -> Hashtbl.find_opt result e.mname = Some true) entries
  |> List.map (fun e -> e.mname)

(* The read-only members of a record with merge-patch items, as paths of
   member names, those of nested records included: what its [patch_of]
   leaves out. The walk stops where a definition repeats on the path, so a
   group of mutually recursive records has its paths up to that point.
   Lists and maps are sent whole: not walked. [external_ m]: the paths of a
   module not in [entries] (defined elsewhere). *)
let read_only ?(external_ = fun _ -> []) entries =
  let tbl = Hashtbl.create 64 in
  List.iter (fun e -> Hashtbl.replace tbl e.mname e) entries;
  let rec paths stack m =
    if List.mem m stack then []
    else
      match Hashtbl.find_opt tbl m with
      | None -> external_ m
      | Some { def = Alias t; _ } -> paths (m :: stack) t
      | Some { def = Record fs; _ } ->
          List.concat_map
            (fun (f : field) ->
              if f.read_only then [ [ f.json_name ] ]
              else
                match f.ty with
                | Named n | Nullable (Named n) ->
                    List.map (List.cons f.json_name) (paths (m :: stack) n)
                | _ -> [])
            fs
      | Some _ -> []
  in
  let memo = Hashtbl.create 64 in
  fun m ->
    match Hashtbl.find_opt memo m with
    | Some p -> p
    | None ->
        let p = paths [] m in
        Hashtbl.replace memo m p;
        p

(* The modules named in a type, a definition or an operation, renamed by
   [f] (for a front end placing definitions in other modules). *)
let rec map_ty f = function
  | Named m -> Named (f m)
  | List t -> List (map_ty f t)
  | Map t -> Map (map_ty f t)
  | Nullable t -> Nullable (map_ty f t)
  | (Prim _ | Self) as t -> t

let map_entry f e =
  let field (x : field) = { x with ty = map_ty f x.ty } in
  let def =
    match e.def with
    | Record fs -> Record (List.map field fs)
    | Union u ->
        Union
          {
            u with
            common = List.map field u.common;
            cases =
              List.map
                (fun c -> { c with case_module = Option.map f c.case_module })
                u.cases;
          }
    | Variant u ->
        Variant
          {
            u with
            shared = List.map field u.shared;
            cases =
              List.map
                (fun c -> { c with case_module = Option.map f c.case_module })
                u.cases;
          }
    | Untagged cs ->
        Untagged (List.map (fun c -> { c with uty = map_ty f c.uty }) cs)
    | Alias m -> Alias (f m)
    | Parts p ->
        Parts
          {
            p with
            parts = List.map (fun (x, k) -> (field x, k)) p.parts;
            named = Option.map field p.named;
          }
    | (Enum _ | Int_enum _ | Opaque _) as d -> d
  in
  { e with def }

let map_op f op =
  let t = map_ty f in
  {
    op with
    params = List.map (fun p -> { p with pty = t p.pty }) op.params;
    body =
      Option.map
        (function
          | Json_body ty -> Json_body (t ty)
          | Multipart_body m -> Multipart_body (f m)
          | Form_body m -> Form_body (f m)
          | Raw_body _ as b -> b)
        op.body;
    response =
      (match op.response with
      | Json_response ty -> Json_response (t ty)
      | Result_response (ty, n) -> Result_response (t ty, n)
      | Page_response ty -> Page_response (t ty)
      | List_page (ty, p) -> List_page (t ty, p)
      | Link_list (ty, p, m) -> Link_list (t ty, p, m)
      | Custom_response c ->
          Custom_response { c with custom_named = Option.map f c.custom_named }
      | ( Unit_envelope | Text_response | Empty_response | Exists_response
        | Redirect_response ) as r ->
          r);
  }

(* An enum defined inline in the parameters of several operations is
   defined once, under the name its first operation gave it
   ([List_for_org_direction]), which reads as a mistake in the others'
   signatures. It is renamed after its parameter ([Direction]) when no
   other inline enum of the group is the type of a parameter of that name;
   otherwise after the words that the operations' names start with and the
   parameter ([List_alerts_sort] for list_alerts_for_org and
   list_alerts_for_repo), without a trailing connective. A name already
   taken, or given to two enums, leaves both as they were. *)
let shared_enum_names st ops =
  let inline = Hashtbl.create 64 in
  Hashtbl.iter
    (fun k m ->
      if String.starts_with ~prefix:"i:" k then Hashtbl.replace inline m ())
    st.keys;
  let enums = Hashtbl.create 64 in
  List.iter
    (fun e ->
      match e.def with
      | (Enum _ | Int_enum _) when Hashtbl.mem inline e.mname ->
          Hashtbl.replace enums e.mname ()
      | _ -> ())
    st.order;
  let uses = Hashtbl.create 64 and order = ref [] in
  List.iter
    (fun op ->
      List.iter
        (fun p ->
          match p.pty with
          | Named m when Hashtbl.mem enums m ->
              let l = Option.value ~default:[] (Hashtbl.find_opt uses m) in
              if l = [] then order := m :: !order;
              Hashtbl.replace uses m ((op.fn, snake p.wire_name) :: l)
          | _ -> ())
        op.params)
    ops;
  let modules = List.rev !order in
  let uses m = List.rev (Hashtbl.find uses m) in
  let distinct l =
    List.fold_left
      (fun acc x -> if List.mem x acc then acc else acc @ [ x ])
      [] l
  in
  let typing p =
    List.length
      (List.filter
         (fun m -> List.exists (fun (_, q) -> q = p) (uses m))
         modules)
  in
  let connectives =
    [ "a"; "and"; "by"; "for"; "from"; "in"; "of"; "on"; "the"; "to"; "with" ]
  in
  let rec common = function
    | (w :: _) :: _ as l
      when List.for_all (function w' :: _ -> w' = w | [] -> false) l ->
        w :: common (List.map List.tl l)
    | _ -> []
  in
  let rec drop_connectives = function
    | w :: rest when List.mem w connectives -> drop_connectives rest
    | l -> l
  in
  let candidate m =
    let us = uses m in
    match (distinct (List.map fst us), distinct (List.map snd us)) with
    | (_ :: _ :: _ as fns), [ p ] -> (
        if typing p = 1 then Some (m, module_name p)
        else
          match
            List.rev
              (drop_connectives
                 (List.rev (common (List.map (String.split_on_char '_') fns))))
          with
          | [] -> None
          | prefix -> Some (m, module_name (String.concat "_" prefix ^ "_" ^ p))
        )
    | _ -> None
  in
  let chosen = List.filter_map candidate modules in
  let free (m, c) =
    c <> m
    && (not (List.mem c st.used))
    && List.length (List.filter (fun (_, c') -> c' = c) chosen) = 1
  in
  match List.filter free chosen with
  | [] -> ops
  | renames ->
      let f m = Option.value (List.assoc_opt m renames) ~default:m in
      st.used <- List.map snd renames @ st.used;
      st.order <-
        List.map (fun e -> { (map_entry f e) with mname = f e.mname }) st.order;
      List.map (map_op f) ops

(* An inline schema that several definitions share is defined once, with
   the name of the first that the generator meets, which depends on the
   order of the specification: Anthropic's message tools first met in
   CountMessageTokensParams, before CreateMessageParams. It takes instead
   the shortest of the names its uses would give it, the first in
   alphabetical order among equals (Create_message_params_tools_item;
   Model_info_lifecycle over Beta_model_info_lifecycle), if no other
   definition has it, and the definitions made with it whose names start
   with its own follow (Create_message_params_tools_item_custom). The
   renaming, to apply to operations too. *)
let better_names st =
  let free = Hashtbl.create 64 in
  let taken n = List.mem n st.used && not (Hashtbl.mem free n) in
  let renames = ref [] in
  let rename m n =
    renames := (m, n) :: !renames;
    st.used <- n :: st.used;
    Hashtbl.replace free m ()
  in
  List.iter
    (fun (m, names) ->
      match
        List.sort
          (fun a b -> compare (String.length a, a) (String.length b, b))
          (List.sort_uniq compare names)
      with
      | best :: _ when List.length names > 1 && best <> m && not (taken best) ->
          rename m best;
          let prefix = m ^ "_" in
          List.iter
            (fun i ->
              if String.starts_with ~prefix i then
                let n =
                  best ^ "_"
                  ^ String.sub i (String.length prefix)
                      (String.length i - String.length prefix)
                in
                if not (taken n) then rename i n)
            (Option.value ~default:[] (Hashtbl.find_opt st.inner m))
      | _ -> ())
    (List.sort compare
       (Hashtbl.fold (fun m names acc -> (m, names) :: acc) st.names []));
  match !renames with
  | [] -> Fun.id
  | renames ->
      (* A definition renamed twice, as one made with another and then
         under its own name, takes the last: [renames] has it first. *)
      let table = Hashtbl.create (List.length renames) in
      List.iter (fun (m, n) -> Hashtbl.replace table m n) (List.rev renames);
      let f m = Option.value (Hashtbl.find_opt table m) ~default:m in
      st.used <- List.filter (fun n -> not (Hashtbl.mem table n)) st.used;
      st.order <-
        List.map (fun e -> { (map_entry f e) with mname = f e.mname }) st.order;
      Hashtbl.filter_map_inplace (fun _ m -> Some (f m)) st.keys;
      f

(* A record union's case module of a [$ref] alternative is named after the
   schema with [_members] (see [union_def]), which leaves the schema's own
   name to its whole type. When no definition took that name, the case
   module takes it. The renaming, to apply to operations too. *)
let plain_members st =
  let suffix = "_members" in
  let renames =
    Hashtbl.fold
      (fun k m acc ->
        if String.starts_with ~prefix:"case:" k && String.ends_with ~suffix m
        then
          let n = String.sub m 0 (String.length m - String.length suffix) in
          if List.mem n st.used || List.exists (fun (_, n') -> n' = n) acc then
            acc
          else (m, n) :: acc
        else acc)
      st.keys []
  in
  match renames with
  | [] -> Fun.id
  | renames ->
      let f m = Option.value (List.assoc_opt m renames) ~default:m in
      st.used <-
        List.map snd renames
        @ List.filter (fun n -> not (List.mem_assoc n renames)) st.used;
      st.order <-
        List.map (fun e -> { (map_entry f e) with mname = f e.mname }) st.order;
      Hashtbl.filter_map_inplace (fun _ m -> Some (f m)) st.keys;
      f

(* [better_names], then [plain_members]. *)
let final_names st =
  let f = better_names st in
  let g = plain_members st in
  fun m -> g (f m)

(* The definitions and operations of a group. [reserved]: module names its
   definitions must not take (those of modules a front end adds to the
   group, such as aliases of schemas defined elsewhere). With an empty
   [prefix], component names lose their area prefix unless [strip_area] is
   false (see [strip_prefix]). *)
let run ?(reserved = []) ?(strip_area = true) ~(profile : Profile.t) ~spec
    ~group ~prefix () =
  let st =
    {
      spec;
      prefix;
      strip_area;
      order = [];
      used = reserved;
      keys = Hashtbl.create 64;
      in_progress = Hashtbl.create 8;
      defining = [];
      profile;
      externals = Hashtbl.create 8;
      tagged_unions = None;
      names = Hashtbl.create 64;
      inner = Hashtbl.create 64;
    }
  in
  let ops, skipped = operations st ~group in
  List.iter
    (fun name ->
      let r = `Assoc [ ("$ref", `String ("#/components/schemas/" ^ name)) ] in
      ignore (ty_of st ~hint:(module_name (strip_prefix st name)) r))
    (profile.extra_schemas group);
  let ops = List.map (map_op (final_names st)) ops in
  let ops = shared_enum_names st ops in
  (mark_nulls (entries st) ops, ops, skipped)

(* For other front ends (e.g. cloudflare-gen-workers): a state over a spec holding only
   components, the types of schemas, and the definitions they needed. *)
let make_state ?(strip_area = true) ~(profile : Profile.t) ~spec ~prefix () =
  {
    spec;
    prefix;
    strip_area;
    order = [];
    used = [];
    keys = Hashtbl.create 64;
    in_progress = Hashtbl.create 8;
    defining = [];
    profile;
    externals = Hashtbl.create 8;
    tagged_unions = None;
    names = Hashtbl.create 64;
    inner = Hashtbl.create 64;
  }

(* The definitions of component schemas [names] (and of the types they
   define inline), for a front end placing them in modules of their own
   (see [Profile.external_schema]): the definitions, in dependency order, and
   each schema's module (none for a schema inlined at its uses: a scalar, a
   list), for [names] and then for the component schemas that they reach.
   No definition is sent in requests: see [mark_sent]. *)
let schemas ?strip_area ~(profile : Profile.t) ~spec ~prefix names =
  let st = make_state ?strip_area ~profile ~spec ~prefix () in
  let modules =
    List.filter_map
      (fun name ->
        let r = `Assoc [ ("$ref", `String ("#/components/schemas/" ^ name)) ] in
        match ty_of st ~hint:(module_name (strip_prefix st name)) r with
        | Named m -> Some (name, m)
        | _ -> None)
      names
  in
  let reached =
    Hashtbl.fold
      (fun k m acc ->
        match String.index_opt k ':' with
        | Some 1 when k.[0] = 'c' ->
            let name = String.sub k 2 (String.length k - 2) in
            if List.mem_assoc name modules then acc else (name, m) :: acc
        | _ -> acc)
      st.keys []
  in
  let modules = modules @ List.sort compare reached in
  let f = final_names st in
  (entries st, List.map (fun (name, m) -> (name, f m)) modules)
