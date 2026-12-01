(* What a generator run needs to know about an API beyond its OpenAPI
   specification: how its operations are grouped and named, how its
   responses are wrapped, what to add to their documentation, and which
   runtime the generated code calls. [cloudflare] is Cloudflare's API;
   [default] is for a plain OpenAPI specification. *)

type json = Yojson.Safe.t

let member k (j : json) = match j with `Assoc l -> List.assoc_opt k l | _ -> None
let str k j = match member k j with Some (`String s) -> Some s | _ -> None

let strings k j =
  match member k j with
  | Some (`List l) -> List.filter_map (function `String s -> Some s | _ -> None) l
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
  page_info : string;  (** With a list result, the member that makes it a page. *)
  empty_delete_is_unit : bool;
      (** A DELETE whose result is an object without members returns [unit]
          (checked on the API: the result is [null] or [{}]). *)
}

(* A paginated list without envelope: the items in a member, and the
   cursor of the next page in another (only while [more], if given, is
   true), which a query parameter takes. *)
type list_pages = { items : string; next : string; more : string option; param : string }

type t = {
  runtime : string;  (** The module the generated code calls. *)
  generator : string;  (** The generator's name, in the headers of generated files. *)
  api : string;  (** The API's name, in the headers: "the Cloudflare API". *)
  spec : string;  (** Where the specification comes from, in the headers. *)
  group : path:string -> json -> string option;
      (** An operation's group (one module per group), from its path and
          its operation object. *)
  method_name : group:string -> path:string -> methods:string list -> json -> string option;
      (** An operation's function name, from its group, its path, the
          methods its path has, and its operation object. *)
  envelope : envelope option;
  pages : list_pages list;
      (** Without an envelope: the shapes of paginated lists, tried in order
          (a response with these members, from an operation taking [param]). *)
  extra_schemas : string -> string list;
      (** Schemas (component names) to generate in a group although no
          operation refers to them (e.g. the events of a stream). *)
  client_headers : string list;
      (** Header parameters the client sends with every request (an API
          version): left out of the operations (lowercase names). *)
  docs : json -> string list;
      (** Paragraphs (odoc) added to an operation's documentation, after its
          request line. *)
  scope : string -> string;
      (** A suffix telling apart operations of a group with the same name,
          from their path. *)
}

let cloudflare =
  {
    runtime = "Cloudflare_runtime";
    generator = "cloudflare-gen";
    api = "the Cloudflare API";
    spec = "Cloudflare's OpenAPI specification";
    group = (fun ~path:_ -> str "x-fern-sdk-group-name");
    method_name = (fun ~group:_ ~path:_ ~methods:_ -> str "x-fern-sdk-method-name");
    envelope =
      Some
        {
          (* {success, errors, messages, result, result_info} *)
          is_envelope = (fun has -> has "success" || (has "errors" && has "messages"));
          result = "result";
          page_info = "result_info";
          empty_delete_is_unit = true;
        };
    pages = [];
    extra_schemas = (fun _ -> []);
    client_headers = [];
    docs =
      (fun o ->
        let token_groups = strings "x-api-token-group" o in
        let plans =
          match member "x-cfPlanAvailability" o with
          | Some (`Assoc l) -> List.filter_map (fun (k, v) -> if v = `Bool true then Some k else None) l
          | _ -> []
        in
        (if token_groups = [] then []
         else
           [ "{b Accepted API token permissions} (at least one required){b :} " ^ String.concat ", " token_groups ^ "." ])
        @ if plans = [] then [] else [ "{b Plans:} " ^ String.concat ", " plans ^ "." ]);
    (* The same method name is often used for the account- and zone-scoped
       variants of an endpoint. *)
    scope =
      (fun path ->
        match String.split_on_char '/' path with
        | _ :: "accounts" :: _ -> "account"
        | _ :: "zones" :: _ -> "zone"
        | _ :: "user" :: _ -> "user"
        | _ -> "other");
  }

(* The first segment of a path that is not a version ([v1], [v2]) or a
   parameter, after the path's query if it has one:
   /v1/messages/batches -> messages, /v1/messages?beta=true -> beta_messages. *)
let path_group spec_path =
  let path, query =
    match String.index_opt spec_path '?' with
    | Some i -> (String.sub spec_path 0 i, String.sub spec_path (i + 1) (String.length spec_path - i - 1))
    | None -> (spec_path, "")
  in
  let version s = String.length s >= 2 && s.[0] = 'v' && String.for_all (fun c -> c >= '0' && c <= '9') (String.sub s 1 (String.length s - 1)) in
  let segment =
    match List.filter (fun s -> s <> "" && not (version s) && s.[0] <> '{') (String.split_on_char '/' path) with
    | s :: _ -> s
    | [] -> "api"
  in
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

(* A name from an operationId, within its group.
   - Words are split at underscores and case changes, and the group's
     words (also in the singular) are dropped: messages_post in group
     messages, message_batches_list, BetaListAgents in group beta_agents.
   - A final [post]: on a path that can also be listed, it creates (create,
     batches_create); elsewhere, the name is the action (count_tokens,
     batches_cancel).
   - Of the form FUNCTION_v1_PATH_METHOD (FastAPI's): the function's name,
     without the group's words (list_files in group files: list).
   Both are in Anthropic's specification. *)
let operation_name ~group ~path ~methods o =
  match str "operationId" o with
  | None -> None
  | Some id ->
      (* Words, split at underscores and at case changes (BetaListAgents). *)
      let words =
        let b = Buffer.create 16 and acc = ref [] in
        let flush () = if Buffer.length b > 0 then (acc := String.lowercase_ascii (Buffer.contents b) :: !acc; Buffer.clear b) in
        String.iteri
          (fun i c ->
            if c = '_' || c = '-' then flush ()
            else (
              if c >= 'A' && c <= 'Z' && i > 0 && (let p = id.[i - 1] in p >= 'a' && p <= 'z') then flush ();
              Buffer.add_char b c))
          id;
        flush ();
        List.rev !acc
      in
      let group_words = List.filter (( <> ) "") (String.split_on_char '_' (String.lowercase_ascii group)) in
      let singular w = if String.length w > 1 && w.[String.length w - 1] = 's' then String.sub w 0 (String.length w - 1) else w in
      let version w = String.length w >= 2 && w.[0] = 'v' && String.for_all (fun c -> c >= '0' && c <= '9') (String.sub w 1 (String.length w - 1)) in
      let rec before_version = function [] -> None | w :: _ when version w -> Some [] | w :: ws -> Option.map (fun l -> w :: l) (before_version ws) in
      match before_version words with
      | Some (_ :: _ as fn) ->
          (* FastAPI's form, FUNCTION_v1_PATH_METHOD: the function's name,
             without the group's words (list_files in group files: list). *)
          let kept = List.filter (fun w -> not (List.exists (fun g -> w = g || w = singular g) group_words)) fn in
          Some (String.concat "_" (if kept = [] then fn else kept))
      | _ ->
      let is_group w = List.exists (fun g -> w = g || w = singular g) group_words in
      let rest = List.filter (fun w -> not (is_group w)) words in
      let rest = if rest = [] then words else rest in
      let path = match String.index_opt path '?' with Some i -> String.sub path 0 i | None -> path in
      let ends_param = match List.rev (String.split_on_char '/' path) with s :: _ -> String.length s > 0 && s.[0] = '{' | [] -> false in
      let name =
        match List.rev rest with
        | "post" :: before ->
            let before = List.rev before in
            let collection = (not ends_param) && List.mem "get" methods in
            if before = [] then "create"
            else if collection then String.concat "_" before ^ "_create"
            else String.concat "_" before
        | _ -> String.concat "_" rest
      in
      Some name

(* A plain OpenAPI specification: one group per tag (the first one), or,
   without tags, per first segment of the path; names from operationIds;
   responses as they are. *)
let default =
  {
    runtime = "Openapi_runtime";
    generator = "openapi-gen";
    api = "the API";
    spec = "its OpenAPI specification";
    group = (fun ~path o -> match strings "tags" o with t :: _ -> Some t | [] -> Some (path_group path));
    method_name = operation_name;
    envelope = None;
    (* {data, next_page} with a page token, and {data, has_more, first_id,
       last_id} with after_id, as in Anthropic's specification. *)
    pages =
      [
        { items = "data"; next = "next_page"; more = None; param = "page" };
        { items = "data"; next = "last_id"; more = Some "has_more"; param = "after_id" };
      ];
    extra_schemas = (fun _ -> []);
    client_headers = [];
    docs = (fun _ -> []);
    scope = (fun path -> match List.filter (( <> ) "") (String.split_on_char '/' path) with s :: _ -> s | [] -> "other");
  }

(* Anthropic's API (its specification is plain): the version header is the
   client's. *)
let anthropic =
  {
    default with
    api = "the Anthropic API";
    spec = "Anthropic's OpenAPI specification";
    client_headers = [ "anthropic-version" ];
    (* The events of streamed messages (stream: true), which the
       specification describes but no operation returns. *)
    extra_schemas =
      (function "messages" -> [ "MessageStreamEvent" ] | "beta_messages" -> [ "BetaMessageStreamEvent" ] | _ -> []);
  }

let of_name = function "default" -> Some default | "anthropic" -> Some anthropic | "cloudflare" -> Some cloudflare | _ -> None
