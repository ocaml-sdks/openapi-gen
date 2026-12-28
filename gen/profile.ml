(** What a generator run needs to know about an API beyond its OpenAPI
   specification: how its operations are grouped and named, how its
   responses are wrapped, what to add to their documentation, and which
   runtime the generated code calls. [default] is for a plain OpenAPI
   specification, [stripe] for Stripe's (Cloudflare's, Google's, GitHub's
   and Anthropic's are in their SDKs' front ends). *)

type json = Yojson.Safe.t

let member k (j : json) =
  match j with `Assoc l -> List.assoc_opt k l | _ -> None

let str k j = match member k j with Some (`String s) -> Some s | _ -> None

let strings k j =
  match member k j with
  | Some (`List l) ->
      List.filter_map (function `String s -> Some s | _ -> None) l
  | _ -> []

(* Responses wrapped in an envelope, from which operations return one
   member (the result), or a page when another member describes pages.
   The runtime then provides [result_jsont], [unit_result_jsont] and
   [page_jsont] for this envelope. *)
type envelope = {
  is_envelope : (string -> bool) -> bool;
      (** Whether a response object, given a test for its members, is an
          envelope. *)
  result : string;  (** The member holding the result. *)
  page_info : string;
      (** With a list result, the member that makes it a page. *)
  empty_delete_is_unit : bool;
      (** A DELETE whose result is an object without members returns [unit]
          (checked on the API: the result is [null] or [{}]). *)
}

(* A paginated list without envelope: the items in a member, and the
   cursor of the next page in another (only while [more], if given, is
   true), which a query parameter takes. *)
type list_pages = {
  items : string;
      (** The member that holds the items; [""] for a page that is the
          array of items, as Discord's, which goes with [in_last_item] (unless
          [any_items]). *)
  any_items : bool;
      (** The items are the page's one array member, whatever its name, as
          in Hetzner's [{servers, meta}] and [{images, meta}]: [items] is
          then unused. *)
  next : string;
  more : string option;
  param : string;
  backward : (string * string) option;
      (** A query parameter paging backward, and the member it takes
          (before_id, first_id): see Openapi_runtime.paging. *)
  in_last_item : bool;
      (** The cursor [next] is a member of the last item (Stripe's id), not
          of the page; with [next_in], of the object they lead to from the
          last item (Discord's guild members, [user.id]). *)
  next_url : bool;
      (** [next] is the URL of the next page (Stripe's v2 [next_page_url]),
          and the cursor is its query parameter [param]. The operation
          need not declare [param]. *)
  next_in : string list;
      (** The members that lead to the object that holds [next], from the
          page: Hetzner's next page number is in [meta.pagination], so
          [["meta"; "pagination"]]. *)
}

(* A scalar type that a profile maps a schema's format to (e.g. [int64]
   carried as a JSON string), instead of the schema's plain type. *)
type scalar = {
  ocaml : string;  (** The OCaml type. *)
  codec : string;  (** Its JSON codec. *)
  to_text : string;
      (** A function to its text form, for query and path parameters. *)
  zero : string option;
      (** What an absent required member decodes to, if anything. *)
}

(* An operation, as [merge_patch] sees it. *)
type operation = {
  meth : string;  (** Its method, in lowercase ([patch]). *)
  path : string;  (** Its path, as in the specification. *)
  operation : json;  (** The operation object. *)
  parameters : json list;
      (** Its parameters and its path's (the operation's winning), [$ref]s
          followed: each [schema] (with its [format]) as given. *)
  content_types : string list;
      (** The media types of its request body, in lowercase, without
          parameters ([application/merge-patch+json]). *)
  body_members : (string * json) list;
      (** The members of the schema of its JSON request body (the one
          generated), [allOf] merged and [$ref]s followed; [] without JSON
          body. *)
}

(* How an environment variable gives credentials. *)
type credential =
  | Bearer  (** a bearer token *)
  | Header of string  (** the value of this header (an API key) *)
  | Scheme of string
      (** a token sent in the [Authorization] header after this scheme,
          such as Discord's [Bot]: [Authorization: Bot <token>]. A value
          that already starts with the scheme and a space is sent as it
          is. *)

type t = {
  runtime : string;  (** The module the generated code calls. *)
  runtime_library : string;
      (** Its library (public name), for generated dune files. *)
  libraries : string list;
      (** Other libraries the generated code uses (public names), for
          generated dune files, such as those of its [retry_rules]. *)
  generator : string;
      (** The generator's name, in the headers of generated files. *)
  api : string;  (** The API's name, in the headers: "the Cloudflare API". *)
  spec : string;  (** Where the specification comes from, in the headers. *)
  group : path:string -> json -> string option;
      (** An operation's group (one module per group), from its path and
          its operation object. *)
  method_name :
    group:string -> path:string -> methods:string list -> json -> string option;
      (** An operation's function name, from its group, its path, the
          methods its path has, and its operation object. *)
  envelope : envelope option;
  pages : list_pages list;
      (** Without an envelope: the shapes of paginated lists, tried in order
          (a response with these members, from an operation taking [param]). *)
  operation_pages : json -> list_pages list option;
      (** The shapes of paginated lists to try for an operation, from its
          operation object, instead of [pages]: Discord's messages come
          newest first, and page with [before], while its other lists page
          with [after]. Default: [None]. *)
  link_pages : string list;
      (** Lists paginated by the Link header (GitHub's): the query parameters
          that can take its cursor, in order of preference; [] for none. *)
  extra_schemas : string -> string list;
      (** Schemas (component names) to generate in a group although no
          operation refers to them (e.g. the events of a stream). *)
  client_headers : (string * string) list;
      (** Header parameters the client sends with every request (an API
          version), with their value: left out of the operations (lowercase
          names), and sent by the generated [Api]. *)
  operation_headers : operation -> (string * string) list;
      (** Headers that an operation always sends, with their value, such
          as the [anthropic-beta] features that Anthropic's operations
          require ([x-anthropic-beta-required]). If the operation has a
          header parameter of the same name, the values given to it
          follow, comma-separated. Default: none. *)
  idempotency_headers : string list;
      (** Header parameters that make an operation idempotent when they are
          given: an operation with one of them is safe to retry when the
          caller passes it, as Resend's [Idempotency-Key] makes sending an
          email. Matched without regard to case. Default:
          [["Idempotency-Key"]]. *)
  env : string option;
      (** The prefix of the environment variables of the generated [Api]
          (NAME_TOKEN, NAME_BASE_URL, NAME_LOG); default: from the library's
          name ([github_api] gives GITHUB). *)
  credentials : (string * credential) list option;
      (** Environment variables holding credentials, by preference; default:
          from the specification's security schemes, else NAME_TOKEN (a
          bearer token). *)
  retry_rules : string option;
      (** The generated [Api]'s retry rules ([retry_rules], an
          [Openapi_runner.Retry.rules]): an OCaml expression, in the scope
          of [Openapi_runner] (e.g. ["{ Retry.default_rules with
          rate_limit_delay = 60. }"]); default: [Retry.default_rules]. *)
  pacing : string option;
      (** The generated [Api]'s pacing ([pacing], an
          [Openapi_runner.Pacing.t]): an OCaml expression, in the scope of
          [Openapi_runner]; default: [Pacing.none]. *)
  user_agent : string option;
      (** The generated [Api]'s part of the [User-Agent] ([user_agent], a
          string): an OCaml expression, in the scope of [Openapi_runner],
          for an API that asks for one of its own, such as Discord's
          [DiscordBot (url, version)]; default: [default_user_agent]. *)
  timeout : float option;
      (** The generated [Api]'s default timeout of each attempt
          ([timeout]), in seconds; default: 60. *)
  docs : json -> string list;
      (** Paragraphs (odoc) added to an operation's documentation, after its
          request line. *)
  scope : name:string -> string -> string;
      (** A suffix telling apart operations of a group with the same name,
          from the name and the path ("" for none). *)
  external_schema : string -> string option;
      (** Component schemas defined in another module (shared by several
          groups): the module to refer to, instead of a definition in the
          group's. *)
  formats : typ:string -> format:string -> scalar option;
      (** Scalars for schemas of a type ([string], [integer]...) and format
          ([date-time], [int64]...); [None]: the type's usual one. *)
  param_formats : typ:string -> format:string -> scalar option;
      (** Scalars for the schemas of parameters (and of their items), tried
          before [formats]; [None]: [formats]'s. Members of types (named
          or not) never use them, even when a parameter's schema refers
          to the type. Google's: [uint32] parameters are range-checked
          [int]s ([~max_results:10]), members stay [Uint32.t]s (decoded,
          beyond 2{^30} in Compute). Default: none. *)
  integer : [ `Int | `Int64 ];
      (** What an [integer] is when neither its format ([int64], or one
          [formats] maps) nor its [maximum] says: an OCaml [int] (63 bits
          natively, but 32 with js_of_ocaml and 31 with wasm_of_ocaml), or
          an [int64]. [int32] included, as wasm_of_ocaml's ints do not hold
          it. *)
  small_integer : string -> bool;
      (** Parameters and members, by name, whose integers are OCaml [int]s
          whatever [integer] says, unless their format or maximum says
          otherwise: values that are small by nature, such as page sizes
          and page numbers ([per_page], [page]), or GitHub's issue numbers
          ([number], [issue_number]), so that a member and the parameter
          it is passed to have the same type. Default: none. *)
  base_url : spec:json -> json -> string option;
      (** The base URL an operation carries ([op.base_url]), from the
          specification and the operation object, for APIs whose operations
          are not all on one host (Google's: one root URL per API); [None]:
          the API's ([Api.base_url]). Default: the URL of the operation's
          own [servers], when it has no variables (GitHub's
          [https://uploads.github.com]). *)
  reserved_paths : bool;
      (** Path parameters with [allowReserved] keep their slashes
          (Google's resource names, [projects/p/topics/t]), encoded by
          [Openapi_runtime.path_reserved] as Google's Go client does: not
          RFC 6570's [{+name}], which also keeps [?], [#], [\[], [\]] and
          [%XX]; otherwise they are encoded as one segment. *)
  path_encoder : operation -> name:string -> reserved:bool -> string option;
      (** The function that percent-encodes the path parameter [name] of an
          operation, a value of the runtime module ([runtime]) that takes
          and returns a string, such as ["path_strict"]
          ([Openapi_runtime.path_strict]: only letters, digits, [-._~] and,
          when [reserved], slashes kept), or a function of the runtime's
          own. [reserved] is the parameter's [allowReserved], when
          [reserved_paths] is set. [None]: [path_reserved] when [reserved],
          [path_segment] otherwise. For an API that reads some characters
          of a path its own way, such as Firestore, which takes [+] for a
          space and a final [:verb] for a method. Default: [None]. *)
  merge_patch : operation -> bool;
      (** Whether an operation's JSON body is a merge patch (RFC 7396: a
          member left out is unchanged, one [null] removed, objects
          merged). Its body is then built by the [patch] constructor of its
          schema's module (or [patch_of]) instead of being the schema's
          record, when that schema is a record; the records it reaches
          through their members get these constructors too. Default
          ([content_type_merge_patch]): the request body can be
          [application/merge-patch+json]. *)
}
(** What the generator knows about an API. A profile should start from
   {!default} or another profile, as [{ Profile.default with api = ... }]:
   fields are added with defaults that keep the generated code as it was,
   and a profile that lists every field would stop compiling. *)

(* OpenAPI's [date-time] and [date] strings, as Ptime values (see
   Openapi_runtime.date_time): without a zero value, so that members of
   these types are options even when required. *)
let date_formats_in ~runtime ~typ ~format =
  match (typ, format) with
  | "string", "date-time" ->
      Some
        {
          ocaml = "Ptime.t";
          codec = runtime ^ ".date_time";
          to_text = runtime ^ ".date_time_to_string";
          zero = None;
        }
  | "string", "date" ->
      Some
        {
          ocaml = "Ptime.date";
          codec = runtime ^ ".date";
          to_text = runtime ^ ".date_to_string";
          zero = None;
        }
  | _ -> None

let date_formats = date_formats_in ~runtime:"Openapi_runtime"

(* Integers an OCaml int does not hold on every target (31 bits with
   wasm_of_ocaml): [uint32] as Openapi_runtime.Uint32.t, and Unix times
   ([unix-time], Stripe's) as Ptime values (without zero value, as dates).
   [int64] needs no format: it is an int64 whatever the profile
   (Openapi_runtime.int64), and [int32] stays an int. *)
let integer_formats_in ~runtime ~typ ~format =
  match (typ, format) with
  | "integer", "uint32" ->
      Some
        {
          ocaml = runtime ^ ".Uint32.t";
          codec = runtime ^ ".Uint32.jsont";
          to_text = runtime ^ ".Uint32.to_string";
          zero = Some (runtime ^ ".Uint32.zero");
        }
  | "integer", "unix-time" ->
      Some
        {
          ocaml = "Ptime.t";
          codec = runtime ^ ".unix_time";
          to_text = runtime ^ ".unix_time_to_string";
          zero = None;
        }
  | _ -> None

let integer_formats = integer_formats_in ~runtime:"Openapi_runtime"

(* Both. The [_in] functions name the codecs in [runtime], a module that
   has Openapi_runtime's (Gcloud_runtime, Cloudflare_runtime include it);
   the others in Openapi_runtime. *)
let standard_formats_in ~runtime ~typ ~format =
  match date_formats_in ~runtime ~typ ~format with
  | Some s -> Some s
  | None -> integer_formats_in ~runtime ~typ ~format

let standard_formats = standard_formats_in ~runtime:"Openapi_runtime"

(* The first segment of a path that is not a version ([v1], [v2]) or a
   parameter, after the path's query if it has one:
   /v1/messages/batches -> messages, /v1/messages?beta=true -> beta_messages. *)
(* Words of an identifier: split at underscores, hyphens, slashes, dots and
   spaces, and at case changes (BetaListAgents, repos/list-for-org). *)
let words id =
  let b = Buffer.create 16 and acc = ref [] in
  let flush () =
    if Buffer.length b > 0 then (
      acc := String.lowercase_ascii (Buffer.contents b) :: !acc;
      Buffer.clear b)
  in
  String.iteri
    (fun i c ->
      match c with
      | '_' | '-' | '/' | '.' | ' ' -> flush ()
      | c ->
          if
            c >= 'A' && c <= 'Z' && i > 0
            &&
            let p = id.[i - 1] in
            (p >= 'a' && p <= 'z') || (p >= '0' && p <= '9')
          then flush ();
          Buffer.add_char b c)
    id;
  flush ();
  List.rev !acc

let version w =
  String.length w >= 2
  && w.[0] = 'v'
  && String.for_all
       (fun c -> c >= '0' && c <= '9')
       (String.sub w 1 (String.length w - 1))

let split_query p =
  match String.index_opt p '?' with
  | Some i -> (String.sub p 0 i, String.sub p (i + 1) (String.length p - i - 1))
  | None -> (p, "")

(* The literal segments of a path, after its version segment if it has one
   (/api/v1/users/{id}: users). *)
let path_segments path =
  let segs = List.filter (( <> ) "") (String.split_on_char '/' path) in
  let rec after_version = function
    | [] -> None
    | s :: rest when version s -> Some rest
    | _ :: rest -> after_version rest
  in
  let segs = match after_version segs with Some rest -> rest | None -> segs in
  List.filter (fun s -> s.[0] <> '{') segs

(* The first segment of a path after its version ([v1], [v2]), with the
   path's query if it has one as a prefix: /v1/messages/batches -> messages,
   /v1/messages?beta=true -> beta_messages. *)
let path_group spec_path =
  let path, query = split_query spec_path in
  let segment = match path_segments path with s :: _ -> s | [] -> "api" in
  (* Operations with a query in their path (beta=true) are a group of their
     own: beta_messages. *)
  let prefix =
    List.filter_map
      (fun kv ->
        match String.split_on_char '=' kv with
        | [ k; ("true" | "") ] | [ k ] -> if k = "" then None else Some k
        | [ k; v ] -> Some (k ^ "_" ^ v)
        | _ -> None)
      (String.split_on_char '&' query)
  in
  String.concat "_" (prefix @ [ segment ])

let singular w =
  if String.length w > 1 && w.[String.length w - 1] = 's' then
    String.sub w 0 (String.length w - 1)
  else w

let same g w = w = g || w = singular g || singular w = singular g

(* An identifier's words without its group's: the group's leading words
   (beta), then a run of all its other words (memory store), once. Nothing
   is dropped when nothing would be left. *)
let without_group group ws =
  let rec lead gs ws =
    match (gs, ws) with
    | g :: gs', w :: ws' when same g w -> lead gs' ws'
    | _ -> (gs, ws)
  in
  let gs, rest = lead (words group) ws in
  let rec run gs ws =
    (* Remove the first occurrence of the run [gs] in [ws]. *)
    let rec prefix gs ws =
      match (gs, ws) with
      | [], ws -> Some ws
      | g :: gs', w :: ws' when same g w -> prefix gs' ws'
      | _ -> None
    in
    match ws with
    | [] -> None
    | w :: ws' -> (
        match prefix gs ws with
        | Some after -> Some after
        | None -> Option.map (fun r -> w :: r) (run gs ws'))
  in
  let rest =
    if gs = [] then rest
    else match run gs rest with Some r -> r | None -> rest
  in
  if rest = [] then ws else rest

let verbs =
  [
    "create";
    "get";
    "list";
    "update";
    "delete";
    "remove";
    "add";
    "set";
    "put";
    "patch";
    "post";
    "retrieve";
  ]

(* A name from an operationId, within its group.
   - The group's words are dropped (see [without_group]): messages_post in
     group messages, message_batches_list, BetaCreateMemoryStore in group
     beta_memory_stores (but BetaCreateMemory: create_memory),
     repos/list-for-org in group repos.
   - A final [post] after a resource (messages_post, not create_blog_post):
     on a path that can also be listed, it creates (create, batches_create);
     elsewhere, the name is the action (count_tokens, batches_cancel).
   - Of the form FUNCTION_v1_PATH_METHOD (FastAPI's): the function's name
     (list_files in group files: list).
   Anthropic's specification has the three forms, GitHub's the fourth. *)
(* An operationId that is the method and the words of the path (Stripe's
   GetCustomersCustomerBalanceTransactions): a name from the method and the
   shape of the path, after the group's segment. On the group's resource:
   list, create (a collection), get, update, delete, replace (an item); on
   a sub-collection: list_balance_transactions, create_balance_transaction,
   get_/update_/delete_balance_transaction (an item); a last segment that is
   not a plural: a resource if its path has GET and other methods
   (get_cash_balance, delete_subscription_discount), else an action, by its
   name (confirm, search), after the resource before it if any
   (verify_bank_account). *)
let verb_path_name ~path ~methods ws =
  let path, _ = split_query path in
  let segs = List.filter (( <> ) "") (String.split_on_char '/' path) in
  let rec after_version = function
    | [] -> None
    | s :: rest when version s -> Some rest
    | _ :: rest -> after_version rest
  in
  let segs = match after_version segs with Some rest -> rest | None -> segs in
  let is_param s = String.length s > 1 && s.[0] = '{' in
  let strip s =
    if is_param s then String.sub s 1 (String.length s - 2) else s
  in
  match ws with
  | (("get" | "post" | "put" | "patch" | "delete") as meth) :: rest
    when segs <> [] && rest = List.concat_map (fun s -> words (strip s)) segs ->
      let item = is_param (List.nth segs (List.length segs - 1)) in
      (* The literal segments after the group's (the first). *)
      let literal = List.filter (fun s -> not (is_param s)) (List.tl segs) in
      let one s =
        String.concat "_"
          (match List.rev (words s) with
          | w :: r -> List.rev (singular w :: r)
          | [] -> [])
      in
      let plural s =
        match List.rev (words s) with
        | w :: _ -> String.length w > 1 && w.[String.length w - 1] = 's'
        | [] -> false
      in
      let on_item r =
        match meth with
        | "get" -> "get" ^ r
        | "delete" -> "delete" ^ r
        | "put" -> "replace" ^ r
        | _ -> "update" ^ r
      in
      let name =
        match List.rev literal with
        | [] -> (
            if item then on_item ""
            else match meth with "get" -> "list" | "post" -> "create" | m -> m)
        | r :: _ when item -> on_item ("_" ^ one r)
        | r :: _ when plural r -> (
            match meth with
            | "get" -> "list_" ^ String.concat "_" (words r)
            | "post" -> "create_" ^ one r
            | m -> m ^ "_" ^ one r)
        | r :: before when List.mem "get" methods && List.length methods > 1 ->
            (* A resource of its own (one per parent). *)
            on_item
              ("_"
              ^ (match before with b :: _ -> one b ^ "_" | [] -> "")
              ^ String.concat "_" (words r))
        | r :: before -> (
            (* An action, on the resource before it if any. *)
            let action = String.concat "_" (words r) in
            match before with b :: _ -> action ^ "_" ^ one b | [] -> action)
      in
      Some name
  | _ -> None

let operation_name ~group ~path ~methods o =
  match str "operationId" o with
  | None -> None
  | Some id when verb_path_name ~path ~methods (words id) <> None ->
      verb_path_name ~path ~methods (words id)
  | Some id ->
      let ws = words id in
      let rec before_version = function
        | [] -> None
        | w :: _ :: _ when version w -> Some []
        | w :: ws -> Option.map (fun l -> w :: l) (before_version ws)
      in
      let name =
        match (String.contains id '_', before_version ws) with
        | true, Some (_ :: _ as fn) ->
            String.concat "_" (without_group group fn)
        | _ -> (
            let rest = without_group group ws in
            let path, _ = split_query path in
            let ends_param =
              match List.rev (String.split_on_char '/' path) with
              | s :: _ -> String.length s > 0 && s.[0] = '{'
              | [] -> false
            in
            match List.rev rest with
            | "post" :: (_ :: _ as before)
              when not (List.mem (List.hd rest) verbs) ->
                let before = List.rev before in
                if (not ends_param) && List.mem "get" methods then
                  String.concat "_" before ^ "_create"
                else String.concat "_" before
            | [ "post" ] -> "create"
            | _ -> String.concat "_" rest)
      in
      Some name

(* Telling apart operations of a group with the same name: the segments of
   the path not already in the name ("" if none). *)
let path_scope ~name path =
  let path, _ = split_query path in
  let nws = String.split_on_char '_' name in
  let segs = List.concat_map words (path_segments path) in
  let segs = match segs with _ :: rest -> rest | [] -> [] in
  String.concat "_" (List.filter (fun w -> not (List.exists (same w) nws)) segs)

(* The default rule for merge patches: the request body can be
   [application/merge-patch+json] (Cloudflare's Workers declare it next
   to [application/json]). *)
let content_type_merge_patch o =
  List.mem "application/merge-patch+json" o.content_types

(* The URL of an operation's own server, when its [servers] give one
   without variables (GitHub's uploads.github.com). *)
let operation_server ~spec:_ o =
  match member "servers" o with
  | Some (`List (s :: _)) -> (
      match str "url" s with
      | Some u
        when (String.starts_with ~prefix:"https://" u
             || String.starts_with ~prefix:"http://" u)
             && not (String.contains u '{') ->
          Some u
      | _ -> None)
  | _ -> None

(* A plain OpenAPI specification: one group per tag (the first one), or,
   without tags, per first segment of the path; names from operationIds;
   responses as they are. *)
let default =
  {
    runtime = "Openapi_runtime";
    runtime_library = "openapi-runtime";
    libraries = [];
    generator = "openapi-gen";
    api = "the API";
    spec = "its OpenAPI specification";
    group =
      (fun ~path o ->
        match strings "tags" o with
        | t :: _ -> Some t
        | [] -> Some (path_group path));
    method_name = operation_name;
    operation_pages = (fun _ -> None);
    envelope = None;
    (* {data, next_page} with a page token, and {data, has_more, first_id,
       last_id} with after_id, as in Anthropic's specification. *)
    pages =
      [
        {
          items = "data";
          next = "next_page";
          more = None;
          param = "page";
          backward = None;
          in_last_item = false;
          next_url = false;
          any_items = false;
          next_in = [];
        };
        {
          items = "data";
          next = "last_id";
          more = Some "has_more";
          param = "after_id";
          backward = Some ("before_id", "first_id");
          in_last_item = false;
          next_url = false;
          any_items = false;
          next_in = [];
        };
        (* {data, has_more} with starting_after the last item's id, as in
           Stripe's specification. *)
        {
          items = "data";
          next = "id";
          more = Some "has_more";
          param = "starting_after";
          backward = None;
          in_last_item = true;
          next_url = false;
          any_items = false;
          next_in = [];
        };
      ];
    link_pages = [ "after"; "page"; "cursor" ];
    extra_schemas = (fun _ -> []);
    client_headers = [];
    operation_headers = (fun _ -> []);
    idempotency_headers = [ "Idempotency-Key" ];
    env = None;
    credentials = None;
    retry_rules = None;
    pacing = None;
    user_agent = None;
    timeout = None;
    docs = (fun _ -> []);
    scope = path_scope;
    (* openapi-gen's library mode sets it, see main.ml. *)
    external_schema = (fun _ -> None);
    formats = standard_formats;
    param_formats = (fun ~typ:_ ~format:_ -> None);
    integer = `Int;
    small_integer = (fun _ -> false);
    base_url = operation_server;
    reserved_paths = false;
    path_encoder = (fun _ ~name:_ ~reserved:_ -> None);
    merge_patch = content_type_merge_patch;
  }

(* Stripe's API:
   - the key in STRIPE_API_KEY, as Stripe's tools read it;
   - v2's lists, {data, next_page_url} with a page token in the URL, after
     v1's {data, has_more} (in [default]);
   - an Idempotency-Key with each POST, which may then be retried, and the
     retries of Stripe's SDKs: as Stripe-Should-Retry says, else a 409 or a
     5xx (and rate limits, which Stripe's SDKs leave to that header);
   - 80 s for each attempt, as Stripe's SDKs. *)
let stripe =
  {
    default with
    api = "the Stripe API";
    spec = "Stripe's OpenAPI specification";
    env = Some "STRIPE";
    credentials = Some [ ("STRIPE_API_KEY", Bearer) ];
    pages =
      default.pages
      @ [
          {
            items = "data";
            next = "next_page_url";
            more = None;
            param = "page";
            backward = None;
            in_last_item = false;
            next_url = true;
            any_items = false;
            next_in = [];
          };
        ];
    retry_rules =
      Some
        "{ Retry.default_rules with classify = Retry.should_retry_header \
         \"Stripe-Should-Retry\" (Retry.classify ~conflict:true); \
         idempotency_key = Some \"Idempotency-Key\" }";
    timeout = Some 80.;
  }

let of_name = function
  | "default" -> Some default
  | "stripe" -> Some stripe
  | _ -> None
