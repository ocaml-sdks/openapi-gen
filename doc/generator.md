# The generator

How `openapi-gen` turns an OpenAPI specification (3.0 or 3.1) into OCaml
bindings. It was written for Cloudflare's API (3,951 operations, the
bindings of [cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare)),
then checked on Anthropic's and GitHub's specifications; the numbers below
are Cloudflare's.

```
openapi-gen [--overrides FILE] [--int64] [--chunk N] PROFILE SPEC OUTDIR LIBRARY
openapi-gen [--overrides FILE] [--int64] --group PROFILE SPEC GROUP MODULE OUTDIR
```

The first form generates one library, with one module per group of
operations, the schemas they share, and its `dune` file (see **Shared
schemas** below); the second generates the module of one group, with its
own copy of the schemas it uses. The profiles are `default`,
`anthropic`, `github` and `stripe`; other front ends (such as
`cloudflare-gen`) use the `openapi-gen` library with their own.

- **Docs:** descriptions are Markdown, converted to odoc
  (`Markdown_odoc`). All 49,865 descriptions and summaries of Cloudflare's
  specification convert with no odoc warning. Operation docs include the
  request line, the profile's additions and `@param` for each parameter.
  Field docs include the spec's example value.
- **Schemas:**
  - Component schemas are modules named after them, without the area
    prefix of Cloudflare's names (`dns-records_dns-record-post`:
    `Dns_record_post`) by default (`Normalise.run ?strip_area`, for
    cloudflare-gen); `openapi-gen` keeps them whole (Stripe's
    `deleted_customer` and `bank_account`: `customer` and `account` are
    other schemas; Anthropic's `BashTool_20250124`).
  - `$ref`s are JSON pointers in a URI fragment: percent-decoded, then
    unescaped (RFC 6901: `~1` is `/`, `~0` is `~`), so that a component
    named `Owner/record` is `#/components/schemas/Owner~1record`.
  - Keywords next to a `$ref` (as OpenAPI 3.1 allows, and as 3.0
    specifications write them anyway) describe its use, not the type: a
    `description` is the member's doc (or the union alternative's),
    `nullable` makes the member, list item or response an option (3.1's
    `anyOf` of a `$ref` and `null` becomes that). A JSON response is an
    option only then, not when the schema it refers to is nullable itself
    (GitHub's `nullable-integration` for `GET /app`). Other keywords are
    the referenced schema's.
  - `allOf` is flattened, merging properties defined in several branches.
  - `oneOf`/`anyOf` become variants when a tag can be inferred (a
    property with a one-value enum in every case), with an `Other`
    fallback for tags added later.
    - `Other` holds the unknown object's members, tag included, and encodes
      back to them.
    - jsont does not pass the tag to case decoders, so the generated tag
      codec records it on a stack (`Openapi_runtime.Tagged`), which
      nested unions use in LIFO order. This costs no measurable decoding
      time.
  - Unions of scalars collapse to the scalar, and a union of one type
    (an `anyOf`/`oneOf` with one alternative: Stripe's `anyOf: [{$ref}]`
    with `nullable`, 342 of its types) is that type, keeping the union's
    description and `nullable`. A union whose alternative has a tag (a
    member with one value) is still a tagged union of one case when it is
    declared as one (a component, an inline alternative, a
    `discriminator`), not when it is a `$ref` where it is used. A
    component that is such a union of a `$ref` is an alias of that type
    (`module X = Y`).
  - **Untagged unions** (463 in Cloudflare's API) become variants with one
    constructor per alternative, plus `Other of Jsont.json`. Decoding
    (`Openapi_runtime.Untagged`) only tries alternatives of the value's
    kind (string, number, object, …), and an enum alternative only for one
    of its values.
    - An alternative that is a single string is a constant constructor
      named after it (Stripe's `""` to unset a member: `Empty`).
    - For objects, it ranks the alternatives by member names: first those
      with all their required members and no unknown one, then those with
      their required members (most known members first), then the rest.
    - The first alternative that decodes wins.
  - **Unions covering every JSON kind, and free-form objects** stay
    `Jsont.json`.
  - **Alternatives between lists of objects** (`Alternatives`) become a
    list of the alternatives between the objects, each item told apart
    by its members (GitHub's stargazers: users, or users with a date).
    Otherwise a list would decode as the first alternative, absent required
    members taking their zero value. Lists of numbers or lists stay
    alternatives: decoding tells them apart by kind.
  - **Recursive types** (and mutually recursive ones) are generated in
    recursive modules.
- **Operations:** path, query and header parameters become labelled
  arguments.
  - **Responses by status**: an operation answering other 2xx statuses
    with JSON of other schemas (GitHub's statistics: 200 with a list, 202
    `{}` while it is being computed; 9 of GitHub's operations, 6 of
    Cloudflare's) returns a union, one constructor per status (`Success`
    for 200, `Created`, `Accepted`, `Multi_status`, `Status_NNN`), told
    apart by the body as untagged unions are, with an `Other` fallback.
    Operations with a single 2xx schema are unchanged, as are responses
    in an envelope (Cloudflare's other 6).
  - Bodies are JSON with a codec, raw bytes, or forms.
  - **Form bodies** (`multipart/form-data` and
    `application/x-www-form-urlencoded`) get a record with one field per
    form field, and a `to_parts` (or `to_form`) function. Classified from
    the schema:
    - a scalar (string, number, boolean, enum) is a text part;
    - `format: binary`, or a string the spec shows uploaded with curl's
      `@file` syntax (an example such as `"@document.pdf"`, or
      `--form 'file=@…'` in its description), is a file part, a
      `Openapi_runtime.Multipart.file`: bytes, with an optional
      filename and content type;
    - an array of binary is a list of files, in parts with the same name;
      with `"x-openapi-gen-part-name": "filename"` (e.g. set by overrides
      for Cloudflare's Worker script uploads, as wrangler does), each part
      is named by its file's filename instead;
    - anything else (objects, arrays) is a JSON part (`application/json`),
      encoded with the jsont codec of its type;
    - `additionalProperties` (parts with names chosen by the user) is a
      list of named parts.
    Text and JSON parts come before files. `Openapi_runner.to_http`
    encodes the parts, with a random boundary chosen not to occur
    in them, so runners send forms like any other body. Form bodies are
    typed after the group's other types, so that they do not move
    existing definitions.
  - **Operations that also take JSON or raw bytes** keep that body, and
    get a second function, suffixed `_multipart`, for the form.
  - **A JSON body without a schema** is left out if it is optional (as
    GitHub's `repos/get-content` declares one, with examples only), and is
    any JSON (`Jsont.json`) if it is required.
- **Lenient decoding:** decoding follows the leniency of Cloudflare's
  official Go SDK. A required scalar or list member decodes `null` or
  absence to its zero value, optional members accept both absent and
  `null`, enums have an `Other` case, and unknown members are ignored.
- **Members whose absence stands for a value** (`"x-zero-default": true`
  on a property; gcloud's front end sets it for proto3 fields without
  presence): the member is plain, absent or `null` decodes as the zero
  value of its type (`""`, `0`, `false`, `[]`, an empty map) or, for an
  enum, its first value; it is left out of the JSON while it holds that
  value, and `make` defaults to it. Types without a zero (objects, untyped
  JSON, dates) ignore the extension. Even nullable, such a member is not an `option option` in
  types sent in requests: absent and `null` are the same value.
- **Docs of enum values** (`x-enum-descriptions`, `x-enum-deprecated`:
  arrays as long as the enum, as Google's Discovery documents give them):
  each constructor's doc, and **Deprecated.** on deprecated values.
- **The generator as a library** (`Openapi_gen`): `Normalise.run`,
  then `Emit.generate` (or `Emit.emit_entries` and `Emit.emit_op` with an
  `Emit.env`: the runtime module, `@canonical` paths, the codec of
  `x-bytes` arrays); no global state, so that runs can be nested or run
  in parallel, and an exception leaves nothing behind.
- **Responses written by a front end** (`Normalise.Custom_response`): a
  front end using the library may replace an operation's response, after
  `Normalise.run`, by one whose OCaml type and `make` arguments
  (`~response`, `~paging`) it writes as code (gcloud's pages and
  long-running operations).
- **Dates and times:** `date-time` strings are `Ptime.t`, `date` strings
  `Ptime.date` (`Profile.formats`, see below; `Openapi_runtime.date_time`
  and `date`).
  - Decoding takes RFC 3339 with any UTC offset (or `-00:00`), any number
    of fractional digits (kept to the picosecond), `t`, `z` or a space,
    and, leniently, no offset, read as UTC (Cloudflare Pages' examples:
    `2021-03-09T00:58:59.045655`);
    encoding is in UTC with `Z` and the fractional digits needed, at most
    9 (`2026-12-02T09:15:40.5Z`). Dates are `YYYY-MM-DD`. Parameters and
    form fields take the same strings.
  - They have no zero value: their members are options even when
    required, `null`, absent and `""` being `None`
    (`Openapi_runtime.optional`); a malformed value fails decoding, with
    a message naming it. Only a form body's required fields (never
    decoded) are plain. Types sent in requests are no exception, as
    responses may use them too (Cloudflare's Spectrum applications have a
    required `created_on` there).
  - `test/dates` tests the codecs natively and with js_of_ocaml (and
    wasm_of_ocaml, by hand); `gen/test/dates` the generated code.
- **Integers:** an OCaml `int` has 63 bits natively, but 32 with
  js_of_ocaml and 31 with wasm_of_ocaml: a larger value fails decoding
  there (the whole response). An `integer` without a format saying
  otherwise (`int32` included, which wasm_of_ocaml's ints do not hold)
  is what the profile says (`Profile.integer`): an `int` in the default
  profile (and Anthropic's, Stripe's, Cloudflare's), an `int64` in
  GitHub's, whose ids are beyond 2^30 already (1,085 id members without
  format). `openapi-gen --int64` makes them `int64`s whatever the
  profile, for programs compiled with js_of_ocaml or wasm_of_ocaml.
  Formats that may not fit are other types in any case:
  - `int64` (and `uint64`, or a `maximum` beyond 2^30) is `int64`
    (`Openapi_runtime.int64`): a JSON number or a decimal string (as some
    APIs send them); beyond 2^53 a JSON number is not exact (jsont reads
    numbers as floats) and decodes to the nearest float's value rather
    than failing. Its zero is `0L`, so required members stay plain;
  - `uint32` is `Openapi_runtime.Uint32.t`, a private `int64`
    (`(x :> int64)`) checked to be in [0, 2^32-1], zero
    `Uint32.zero` (`Profile.integer_formats`);
  - `unix-time` (Stripe's, 528 members) is a `Ptime.t`
    (`Openapi_runtime.unix_time`): seconds since the epoch, encoded back
    as an integer (fractions of a second dropped), parameters in decimal
    seconds; without zero value, as dates (`Profile.integer_formats`).

  `test/integers` tests the codecs natively and with js_of_ocaml (and
  wasm_of_ocaml, by hand); `gen/test/integers` the generated code, with
  and without `--int64`.
- **Types sent in requests** (reachable from a request body): an optional
  member that may be `null` and that the server does not set is an
  `'a option option` (`Openapi_runtime.nullable`), so that `null` can be
  sent and a value read is sent back as it was; a required member the
  server sets (`readOnly`) is optional in `make`, and left out of the JSON
  while it holds the zero value `make` gives it.
- **JSON media types**: a request body is JSON if it can be
  `application/json` or a `+json` type; of those listed, its schema is
  `application/json`'s, else `application/merge-patch+json`'s, else the
  first `+json` one's. The runners send `Content-Type: application/json`
  for a JSON body (`Openapi_runtime.Json_body`); when the body cannot be
  `application/json`, the operation carries a `Content-Type` header with
  its own type (`op.json_content_type`), which replaces it, as a
  `Content-Type` header parameter would (none is added then), and a
  call's headers replace in turn (`add_headers`): Cloudflare's SCIM
  operations send `application/scim+json` (they sent
  `application/json`, which they do not list), an operation listing only
  `application/merge-patch+json` sends it. The body stays a `Json_body`,
  so that code matching on it (gcloud's `with_nulls`, Log) sees JSON.
- **Merge patches** (RFC 7396): the operations whose JSON body is a merge
  patch (`Profile.merge_patch`, see below; `openapi-gen --merge-patch`:
  every `PATCH` too) take a patch of their body's schema, when it is a
  record, instead of the record: Cloudflare's six Workers operations
  whose body can be `application/merge-patch+json` (the `edit`s of
  workers, previews, their deployments and versions, the secrets'
  `bulk_edit`s). Each record reachable
  from such a body through its members (not through lists or map values,
  sent whole; aliases followed) has four more items in its module:

  ```ocaml
  module Widget : sig
    type t = { ... }                              (* unchanged *)
    ...
    type patch = private Jsont.json
    val patch_jsont : patch Jsont.t
    val patch :
      ?name:string option ->
      ?labels:(string option Openapi_runtime.String_map.t) option ->
      ?parts:(Part.t list) option ->
      ?owner:Owner.patch option ->
      ...
      unit -> patch
    val patch_of : ?before:t -> t -> patch
  end

  val patch : name:string -> body:Widget.patch -> unit -> Widget.t Openapi_runtime.op
  ```

  - `patch`'s arguments are the members not read-only. Left out, a member
    is unchanged; `~x:None` sends `null` (removes it); `~x:(Some v)` sets
    it. A map is a map of options: `Some (Some v)` sets an entry, `Some
    None` removes it, entries not named are unchanged, `~labels:None`
    removes the map, `Some String_map.empty` changes nothing (a map whose
    values may be `null` takes the same: an entry `null` is removed); a
    map of records takes records, each sent whole. A nested record takes its own
    patch; a list is replaced whole. `None` is a request, not a
    guarantee: some servers ignore `null` for some members, or clear a
    member only when given its zero value (`false`, `""`; Google's Storage
    and BigQuery, seen live by gcloud).
  - `patch_of ~before after` is RFC 7396's patch generation on the two
    records' JSON (`Openapi_runtime.Patch.diff`): members equal in both
    left out, those `after` lacks `null`, objects diffed member by
    member, anything else `after`'s value. `after` is meant to be a
    changed copy of `before`: a record built from scratch removes
    everything it lacks. Without `before`, the members `after` has are
    set (a merge, as sending the record would be).
  - A patch is JSON (`Openapi_runtime.Patch`: `value`, `map`, `make`,
    `diff`), abstract outside its module and coercible to read it
    (`(p :> Jsont.json)`); the constructor is one line per member, and a
    nested patch is sent as it is. In a group of mutually recursive
    records, the codec of a nested patch of the group is `Jsont.json`
    (their `patch_jsont` may not be defined yet), elsewhere its module's
    `patch_jsont`.
  - The operation's body is replaced, not doubled: a record is sent as
    `patch_of r`. Operations not selected, and bodies that are not records
    (a map, a union), keep their type. The request says the media type
    of the body (see **JSON media types**).
  - A record's module defines only `t`, `jsont` and `make` besides, so
    the names do not clash (a member named `patch` is a label); a schema
    named `Patch` gives `Patch.patch`, the runtime's module being always
    qualified (`Openapi_runtime.Patch`). The codecs in `patch` name no
    value an argument could shadow: a list of the type itself is
    `Jsont.list jsont'`, `jsont'` bound before the arguments (members
    named `jsont` or `self`). `gen/test/patch` has these names.
  - A front end emitting operations of its own (gcloud's media variants)
    finds their bodies with `Emit.patch_body` and `Emit.group_patches`,
    as `Emit.generate` does.
  - The patched modules are computed from the operations
    (`Normalise.patch_roots`, `Normalise.patches`) by `Emit.generate`; a
    front end with shared schemas gives `Shared.plan ~patch_roots` the
    component schemas that merge-patch bodies reach, and the groups
    `Emit.generate ~patches:shared.patched`, as `openapi-gen`'s library
    mode does. `gen/test/patch` checks the JSON bodies (those of gcloud's
    test, byte for byte), `gen/test/patch/cli` the library and `--group`
    modes.
- **Shared schemas** (library mode): the component schemas that the
  operations use are generated once, not in each group using them.
  Stripe's bindings had 89,236 type modules across 78 groups (4.2 million
  lines, 46 minutes of CPU to build); they now have 2,930 shared ones and
  2,708 in the groups (640,000 lines, 3 minutes). GitHub's: 181,000 lines
  and 86 s of CPU before, 147,000 lines and 68 s after.
  - The groups refer to them (`Profile.external_schema`: the module to
    refer to for a component schema), and keep an alias for each one they
    use, directly or not, as when they had their own copies:
    `Github_api.Issues.Issue.t` is still there. Inline types (bodies,
    responses, parameters defined in place) stay in the groups, named so
    as not to take the aliases' names. Names are now unique in the
    library, so some change: inline types that schemas define identically
    are one type, named after the first in the specification's order, and
    names numbered apart (`Balance_3`: the default profile drops a
    component name's first word, so `cash_balance` and `balance` meet) are
    numbered library-wide. Of the names in GitHub's groups, 95 of 2,830
    are gone and 2 name other types; of Stripe's, 1,458 of 89,244 are gone
    and 1,399 name other types (`Customers.Balance` is now
    `Customers.Balance_3`).
  - The schemas (with the types they define inline) are in units of at
    most 100 (`--chunk N`, N ≥ 1), grouped by the set of groups using them
    (directly or not), so that a program links the schemas of the groups
    it uses and no others. A unit used by one group is named after it
    (`Schemas_issues`), else after a digest of the groups' sorted names
    (`Schemas_2aaa9c09`): adding a group renames only the units of the
    schemas it uses, and the order of the groups does not matter. Units are cut in dependency order, keeping mutually
    recursive schemas together (Stripe has a unit of 339, one recursive
    group), and the next one of a class is `_2`, `_3`...
    Not one unit for all: with OCaml 5.4, a reference into a submodule of
    a unit costs typing time quadratic in its number of submodules. Not one
    unit each: each compiler run has a fixed cost.
  - The library's main module (`github_api.ml`) has the groups, `Api`,
    and an alias for each schema (`Github_api.Issue`; a schema named like
    a group or a unit gets a `_schema` suffix), where odoc documents it
    (`@canonical`, `Emit.env ~canonical`): the units are hidden.
  - A schema is sent in requests (see below) if a group sends it.
  - The units' layout is a library function (`Shared.plan`, and
    `Shared.emit_units` for their code), for front ends with groups of
    their own: gcloud's (Discovery resources, several path tables each,
    schemas no method uses in `Schemas_unused`). The group aliases and
    the main module are `openapi-gen`'s (`main.ml`).
  - `--group` and `--api`, and front ends calling `Normalise.run` with
    their own profile, are unchanged: `external_schema` is `None` in the
    profiles.
  - `gen/test/shared` tests two groups sharing schemas (with a recursive
    pair and an enum), in units of one schema.
- **Overrides** (`--overrides FILE`, `Overrides`): corrections to the
  specification, e.g. found against the live API. Each is a JSON Merge
  Patch (RFC 7386) at a JSON pointer (with RFC 6901 escapes: `~1` for `/`
  in a path); members whose name starts with `_` are comments.
- **Profiles** (`Profile`): what the generator needs to know about an API
  beyond its specification. That is how operations are grouped and named,
  whether responses come in an envelope (and its members), extra
  documentation for operations, how operations with the same name are
  told apart, the retry rules of the generated `Api`, and the runtime
  module the generated code calls.

  `Profile.default` is for a plain OpenAPI specification. It takes groups
  from tags or, without tags, from the first path segment after the
  version (`/v1/messages` gives `messages`). A query in a path
  (`?beta=true`) gives a group of its own (`beta_messages`) and fixed query
  parameters. There is no envelope.
  - **Names** come from `operationId`s, within their group.
    - Words are split at underscores, hyphens, slashes, dots, spaces and
      case changes.
    - The group's words are dropped: its leading words, then a run of all
      the others.
    - A final `post` after a resource is `create` on a path that can be
      listed, and elsewhere the action it names.
    - The FastAPI form (`FUNCTION_v1_PATH_METHOD`) gives the function's
      name.
    - Operations that still share a name are told apart by the segments of
      their paths.

    So `messages_post` gives `create`, `message_batches_list` gives
    `batches_list`, `BetaCreateMemoryStore` gives `create` and
    `BetaCreateMemory` gives `create_memory` (in group
    `beta_memory_stores`), and GitHub's `repos/list-for-org` gives
    `list_for_org`.
  - **Paginated lists** (`pages`): `{data, next_page}` with a page token
    (or number), or `{data, has_more, first_id, last_id}` with `after_id`
    (or backward, with `before_id`). Lists paginated by the `Link` header
    (`link_pages`, GitHub's: an operation declaring a `Link` response
    header) are `Link_page` responses: the body is the list, or an object
    whose one array member is (with `total_count`, as GitHub's
    `{total_count, workflow_runs}`). All return `'a page`, which
    `next_page`, `fold_pages` and `all` follow.
  - **Client headers** (`client_headers`): headers the client sends with
    every request, left out of the operations (`anthropic-version` in
    `Profile.anthropic`; in `Profile.github`, as GitHub recommends,
    `Accept: application/vnd.github+json` and `X-GitHub-Api-Version:
    2022-11-28`, the documentation's default version, GitHub's
    description not saying which it describes). Credentials and an
    operation's headers take precedence.
  - **Extra schemas** (`extra_schemas`): schemas no operation refers to,
    generated nonetheless: Anthropic's stream events, which `Sse.decode`
    decodes.
  - **Pacing** (`pacing`): the `Api`'s (`Openapi_runner.Pacing.t`), an
    OCaml expression; by default `Pacing.none`. `Profile.github`: at most
    4 requests at once, mutations one at a time and a second apart.
  - **Retry rules** (`retry_rules`): the `Api`'s
    (`Openapi_runner.Retry.rules`), an OCaml expression; by default
    `Retry.default_rules`. `Profile.anthropic` retries 409 and every
    method (as Anthropic's SDKs); `Profile.github` (`default` otherwise)
    waits at least 60 s after any rate limit without a delay, then twice
    as long, and takes GraphQL's rate limits (a 200 with an error whose
    code is `RATE_LIMITED`: `Graphql_select_openapi.classify`) for rate
    limits;
    `Profile.stripe` (`default` otherwise) sends an `Idempotency-Key`.
  - **Libraries** (`libraries`): other libraries the generated code uses,
    in generated dune files (`Profile.github`'s retry rules:
    `graphql-select-openapi`).
  - **External schemas** (`external_schema`): component schemas defined
    in another module, and the module to refer to (see **Shared
    schemas**).
  - **Integers** (`integer`): what an `integer` without format is, `int`
    or `int64` (see **Integers**).
  - **Formats** (`formats`): OCaml types for a schema's type and format
    (`Profile.scalar`: the type, its codec, its text form for parameters,
    and its zero value if any). `Profile.date_formats` maps `date-time`
    and `date` to Ptime (see **Dates and times**),
    `Profile.integer_formats` `uint32` and `unix-time` (see
    **Integers**); `Profile.standard_formats`, both, is in all the
    profiles here and Cloudflare's. They name the codecs in
    `Openapi_runtime`; `date_formats_in ~runtime` (and
    `integer_formats_in`, `standard_formats_in`) in a module including
    it, for code that names only its own runtime (gcloud's
    `Gcloud_runtime`). Another profile can map its own formats to the
    same codecs.
  - **Parameter formats** (`param_formats`): the same, for the schemas
    of parameters (and their items, and simple schemas they refer to),
    tried before `formats`; members of types never use them, even those
    of a type a parameter refers to. None by default. gcloud's: `uint32`
    parameters are `int`s, range-checked when the request is built
    (`~max_results:10`), while members stay `Uint32.t`s.
  - **Base URLs of operations** (`base_url`): the base URL an operation
    carries (`Openapi_runtime.make ~base_url`, `op.base_url`), from the
    specification and the operation object, for APIs whose operations are
    not all on one host (Google's Discovery front end: one root URL per
    API). The runners send it to the client's base URL if it has one (an
    emulator), else to its own, else to the API's. `None` in the profiles
    here.
  - **Reserved expansion** (`reserved_paths`): a path parameter with
    `allowReserved` keeps its slashes (`Openapi_runtime.path_reserved`:
    Google's resource names, `projects/p/topics/t`), and the characters a
    segment may hold (RFC 3986's pchar: `!$&'()*+,;=:@` besides the
    unreserved ones); everything else is encoded, `%` included, as
    Google's Go client does (Pub/Sub takes `%2B` literally). Not RFC
    6570's `{+name}`, which also keeps `?`, `#`, `[`, `]` and `%XX`.
    Off in the profiles here (Cloudflare's R2 object keys declare
    `allowReserved`, and their encoding would change).
  - **Merge patches** (`merge_patch`): whether an operation's JSON body
    is a merge patch (see **Merge patches**), from a
    `Profile.operation`: its method, path and operation object, its
    parameters (with the path item's, `$ref`s followed, so their
    `schema`'s `format` is there), its body's media types, and the
    members of its JSON body's schema (`allOf` merged, `$ref`s
    followed). Default (`Profile.content_type_merge_patch`): the body can
    be `application/merge-patch+json`. gcloud's rule (a `PATCH` of an API
    it lists, with members, and no field mask as a parameter or a member)
    is written with it in `gen/test/patch/patch_gen.ml`.

  Cloudflare's profile (in `cloudflare-gen`) adds its `x-fern-sdk-*`
  groups and names, the `{success, errors, messages, result,
  result_info}` envelope, token permissions and plans in the docs, and
  `_account`/`_zone` suffixes.
- **`Api`** (`Api_emit`): every generated library has a module `Api`, an
  `Openapi_runner.API` for the runners (`Openapi_lwt.Make (Lib.Api)`):
  - its base URL is the first server's (variables replaced by their
    defaults);
  - its credentials come from environment variables: the profile's
    (`credentials`), else those of the security schemes (`NAME_TOKEN` for
    a bearer token, OAuth2 or OpenID Connect, `NAME_API_KEY` for an API key
    in a header), else `NAME_TOKEN`; `NAME` is the profile's `env`, else
    the library's name without `_api`;
  - it sends the profile's client headers (with their values) unless the
    credentials or the operation set them;
  - `NAME_BASE_URL` and `NAME_LOG` set the base URL and the logs;
  - its retry rules and pacing are the profile's (`retry_rules`,
    `pacing`).

  `openapi-gen --api PROFILE SPEC LIBRARY OUTDIR` generates it alone.
- **The runtime** (`openapi-runtime`), two libraries with nothing in
  common:
  - `Openapi_runtime` (`openapi-runtime`) is what generated code needs,
    whatever the API: operations, path and query encoding, multipart
    bodies, union and lenient codecs, formats (dates, integers, base64),
    pages, server-sent events. Generated code refers to nothing else but
    in its `Api`.
  - `Openapi_runner` (`openapi-runtime.runner`) is what the runners share:
    errors (`error`, `exception Error`), credentials (`auth`), HTTP
    requests and responses (`to_http`, `of_http`), retries, redirects,
    pacing, the response cache, logs, settings (`Config`), and the
    `API`s they are instantiated with. The runners (`openapi-lwt`,
    `openapi-eio`, `openapi-async`) are functors over an
    `Openapi_runner.API`: its default base URL, `User-Agent`, logger,
    settings from the environment, and retry rules. `Env_api` makes one
    from environment variables (`GITHUB_TOKEN`, ...); generated `Api`s
    are such instances, and refer to `Openapi_runner` (their
    `retry_rules` and `pacing` expressions are in its scope), so a
    generated library depends on both.

  An SDK's runtime (the profile's `runtime`) that keeps the runners' errors
  includes both (Cloudflare's); one with errors or credentials of its own
  includes `Openapi_runtime` only, refers to `Openapi_runner`, or aliases
  the modules it keeps (`module Retry = Openapi_runner.Retry`), so that no
  definition is shadowed (odoc 3.2.1 keeps a shadowed exception in an
  include's expansion, and `{!Sdk_runtime.Error}` would be ambiguous).
  `test/doc` checks both shapes' documentation.
- **Bodies cut short** (the connection ends before the end of a chunked
  body, or before its `Content-Length`) are transport errors, retried
  where allowed, with every backend: curl and fetch report them; the
  cohttp backends (`openapi-lwt-cohttp`, `openapi-eio`) read responses
  themselves to see it, as cohttp takes the end of the connection for the
  end of the body.
- **Secrets in logs**: log events' URLs have the values of an API's query
  parameters replaced (`API.log_redact`, by default `Log.default_redact`:
  `key`, `api_key`, `access_token`, `token`, `upload_id`, signatures,
  ...). Request headers are never logged.
- **Retries** (`Openapi_runner.Retry`): the runtime decides, the runners
  only call it (`Retry.prepare` before the first attempt, `Retry.decode`
  or `Retry.failure` on a response, `Retry.decide` after a failure), so
  that all runners, and their `download`, behave the same.
  - The API's rules classify a failed response from its status, headers
    and body (`classify`, a `Retry.verdict`): `Rate_limit` (429; with
    GitHub's rules, `Retry.github_rules`, or any classification wrapped
    with `Retry.forbidden_rate_limits`, also a 403 with
    `x-ratelimit-remaining: 0`, a `Retry-After` or a message about a
    secondary rate limit: elsewhere a 403 is a permission error),
    `Retry` (408, 5xx; 409 if the API
    says so, Cloudflare's), or `Fail`. An API can read a delay elsewhere
    (Google's `RetryInfo` in the error body) by wrapping
    `Retry.classify`.
  - Delays: `Retry-After` (or `retry-after-ms`); for a rate limit with
    `x-ratelimit-remaining: 0`, a second after `x-ratelimit-reset` (epoch
    seconds; small values are seconds from now); without either, a
    minimum doubling at each attempt: the policy's
    (`Retry.t.rate_limit_delay`) if set, else 60 s after a message about
    a secondary rate limit (GitHub's; a 429's with any rules), else the rules'
    `rate_limit_delay` (GitHub's: 60 s), or exponential backoff with
    jitter when it is 0. A wait longer than the policy's
    `max_retry_after` (60 s) fails at once.
  - A rate-limited request was not performed: it is retried whatever its
    method. After a 408, a 5xx or a transport error (which may have been
    performed), only idempotent requests are: the caller's `~idempotent`,
    else the operation's (`make ~idempotent`), else `true` with an
    idempotency key, for APIs retrying every method (Cloudflare's,
    Anthropic's), and for `GET`, `PUT` and `DELETE`.
  - With `idempotency_key` (Stripe's `Idempotency-Key`), `Retry.prepare`
    adds a new key (a UUID) to each `POST` and `PATCH` that does not set
    one, and the runners send the same request at every attempt.
  - Errors: a rate limit is `Rate_limited { error; retry_after; reset;
    headers }`, around the response's error, with its rate-limit headers
    and request ids (`rate_limit_headers`); `Log.Response` has them too.
- **The runners' loop** (`Openapi_runner.Loop`, a functor over each
  runner's monad): attempts, retries, redirects, pacing and logs, the
  runners only making one attempt (an exchange with their backend).
  - **Redirects** (`Openapi_runner.Redirect`; the backends never follow
    them): 301, 302, 307 and 308 keep the method and body, 303 becomes a
    `GET` without body; the `Location` is resolved against the request's
    URL (RFC 3986); credentials (`Authorization`, `Cookie`, the headers of
    `Headers` credentials) are dropped on a redirect to another origin
    (scheme, host, port); more than 5 in a row fail; each is logged
    (`Log.Redirect`) and is not a retry. A 303 after a `POST` makes the
    request idempotent. By default `run` follows them unless the
    operation's response is `Raw`, `download` follows them, `exchange`
    does not, `upload` never does (`?follow_redirects`).
  - **Pacing** (`Openapi_runner.Pacing`, `API.pacing`): a cap on requests
    in flight, another on mutations in flight, and a minimum interval
    between the starts of mutations, with each runner's primitives
    (`Lwt_pool`, `Eio.Semaphore`, Async's `Throttle`). Every attempt is
    paced, outside its timeout; each `Client.t` has its own pacing, the
    functions without client share one per `Make` instance.
- **OpenAPI 3.1** (`Openapi31`): 3.1 schemas are rewritten into the 3.0
  forms the generator reads:
  - `anyOf`/`oneOf` with `{"type": "null"}` becomes `nullable`;
  - `type: [t, "null"]` becomes `type: t` and `nullable`;
  - `const` becomes a one-value `enum`;
  - `examples` becomes `example`.

  Null alternatives may carry annotations (a title), and list items and
  map values that may be null are `option`s. Data is left as it is:
  defaults, examples, enums, discriminator mappings. `gen/test/spec31.json`
  tests these cases; `gen/test/anthropic` checks Anthropic's
  specification, whose groups are generated, compiled and used without
  calling the API.
