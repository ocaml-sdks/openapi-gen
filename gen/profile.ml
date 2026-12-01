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

type t = {
  runtime : string;  (** The module the generated code calls. *)
  generator : string;  (** The generator's name, in the headers of generated files. *)
  api : string;  (** The API's name, in the headers: "the Cloudflare API". *)
  spec : string;  (** Where the specification comes from, in the headers. *)
  group : json -> string option;  (** An operation's group (one module per group). *)
  method_name : json -> string option;  (** An operation's function name, if not derived. *)
  envelope : envelope option;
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
    group = str "x-fern-sdk-group-name";
    method_name = str "x-fern-sdk-method-name";
    envelope =
      Some
        {
          (* {success, errors, messages, result, result_info} *)
          is_envelope = (fun has -> has "success" || (has "errors" && has "messages"));
          result = "result";
          page_info = "result_info";
          empty_delete_is_unit = true;
        };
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

(* A plain OpenAPI specification: one group per tag (the first one, or
   "api"), names from operationIds, responses as they are. *)
let default =
  {
    runtime = "Openapi_runtime";
    generator = "openapi-gen";
    api = "the API";
    spec = "its OpenAPI specification";
    group = (fun o -> match strings "tags" o with t :: _ -> Some t | [] -> Some "api");
    method_name = str "operationId";
    envelope = None;
    docs = (fun _ -> []);
    scope = (fun path -> match List.filter (( <> ) "") (String.split_on_char '/' path) with s :: _ -> s | [] -> "other");
  }
