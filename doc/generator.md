# The generator

How the REST API bindings are generated from Cloudflare's OpenAPI specification.


`gen/gen-api.sh` regenerates `api/` from `gen/spec/openapi.json` (pinned, see
`gen/spec/VERSION`) and `gen/overrides.json`. The output is committed, so building
the packages needs neither. CI checks that regenerating changes nothing.

A weekly workflow (`.github/workflows/spec-update.yml`) runs
`gen/update-spec.sh` and opens (or updates) a pull request from the branch
`spec-update` with the summary, and starts CI on it.

`gen/update-spec.sh [REV]` updates the spec to `cloudflare/api-schemas` at
`REV` (by default its latest commit), regenerates `api/`, and prints what
changed in the interfaces: groups, operations and types removed or added
(`dev/tools/api_diff`; with `-v`, their names). Names are stable across
spec updates: regenerating from the spec of a week earlier renamed only
types whose schemas Cloudflare had renamed or changed; from a month
earlier, the only renames that did not follow a spec change were 4
numbered alternatives (`Storage_config_4` and `_5`) of a union whose other
alternatives changed.

- **Docs:** descriptions are Markdown, converted to odoc. All 49,865
  descriptions and summaries convert with no odoc warning (`dev/doccheck/`).
  Operation docs include the request line, accepted token permissions,
  plan availability and `@param` for each parameter. Field docs include
  the spec's example value.
- **Schemas:**
  - `allOf` is flattened, merging properties defined in several branches.
  - `oneOf`/`anyOf` become variants when a tag can be inferred (a
    property with a one-value enum in every case), with an `Other`
    fallback for tags added later.
    - `Other` holds the unknown object's members, tag included, and encodes
      back to them.
    - jsont does not pass the tag to case decoders, so the generated tag
      codec records it on a stack (`Cloudflare_runtime.Tagged`), which
      nested unions use in LIFO order. This costs no measurable decoding
      time.
  - Unions of scalars collapse to the scalar.
  - **Untagged unions** (463) become variants with one constructor per
    alternative, plus `Other of Jsont.json`. Decoding
    (`Cloudflare_runtime.Untagged`) only tries alternatives of the value's
    kind (string, number, object, …), and an enum alternative only for one
    of its values.
    - For objects, it ranks the alternatives by member names: first those
      with all their required members and no unknown one, then those with
      their required members (most known members first), then the rest.
    - The first alternative that decodes wins.
    - `test/test_untagged.ml` covers generated and synthetic cases.
  - **Unions covering every JSON kind, and free-form objects** (334 types)
    stay `Jsont.json`.
- **Operations:** path, query and header parameters become labelled
  arguments.
  - Bodies are JSON with a codec, raw bytes, or forms. All 3,686
    operations are generated; none is skipped.
  - **Form bodies** (`multipart/form-data`, 30 operations, and
    `application/x-www-form-urlencoded`, 1) get a record with one field
    per form field, and a `to_parts` (or `to_form`) function. Classified
    from the schema:
    - a scalar (string, number, boolean, enum) is a text part;
    - `format: binary`, or a string the spec shows uploaded with curl's
      `@file` syntax (an example such as `"@document.pdf"`, or
      `--form 'file=@…'` in its description), is a file part, a
      `Cloudflare_runtime.Multipart.file`: bytes, with an optional
      filename and content type;
    - an array of binary is a list of files, in parts with the same name;
      with `"x-cloudflare-gen-part-name": "filename"` (set in `gen/overrides.json` for
      Worker script uploads, as wrangler does), each part is named by its
      file's filename instead;
    - anything else (objects, arrays) is a JSON part (`application/json`),
      encoded with the jsont codec of its type;
    - `additionalProperties` (parts with names chosen by the user, e.g. a
      snippet's files) is a list of named parts.
    Text and JSON parts come before files. `Cloudflare_runtime.to_http`
    encodes the parts, with a deterministic boundary chosen not to occur
    in them, so runners send forms like any other body. Form bodies are
    typed after the group's other types, so that they do not move
    existing definitions.
  - **Operations that also take JSON or raw bytes** (6, e.g. the Workers
    script upload, whose raw body is a service-worker script) keep that
    body, and get a second function, suffixed `_multipart`, for the form
    (`Legacy.Scripts.update_multipart`).
  - `test/test_multipart.ml` prints the requests of a Worker upload, an
    Images upload, a DNS import, a Markdown conversion and the urlencoded
    body. Its output parses byte for byte with the WHATWG `FormData`
    parser (Node's `Response.formData()`, as in Workers).
- **Lenient decoding:** decoding follows the official Go SDK's leniency.
  A required scalar or list member decodes `null` or absence to its zero
  value, optional members accept both absent and `null`, enums have an
  `Other` case, and unknown members are ignored.
- **Types sent in requests** (reachable from a request body): an optional
  member that may be `null` and that the server does not set is an
  `'a option option` (`Cloudflare_runtime.nullable`), so that `null` can be
  sent and a value read is sent back as it was; a required member the
  server sets (`readOnly`) is optional in `make`, and left out of the JSON
  while it holds the zero value `make` gives it.
- **`gen/overrides.json`:** corrections to the spec, found against the live
  API. Each is a JSON Merge Patch (RFC 7386) at a JSON pointer (with
  RFC 6901 escapes: `~1` for `/` in a path). For example:
  - a DNS record's `comment` is nullable;
  - deleting a missing R2 object returns `"result": null`;
  - D1 query parameters can be any JSON value, not only strings;
  - Worker script uploads name each module's part by its filename.
- **Profiles** (`gen/src/profile.ml`): what the generator needs to know
  about an API beyond its specification. That is how operations are
  grouped and named, whether responses come in an envelope (and its
  members), extra documentation for operations, how operations with the
  same name are told apart, and the runtime module the generated code
  calls. `Profile.cloudflare` describes Cloudflare's API:
  - the `x-fern-sdk-*` groups and names;
  - the `{success, errors, messages, result, result_info}` envelope;
  - token permissions and plans in the docs;
  - `_account`/`_zone` suffixes.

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
    `Profile.anthropic`).

  `cloudflare-gen --plain PROFILE SPEC OUTDIR LIBRARY` generates a plain
  specification as one library, with one module per group, and
  `--plain-group PROFILE SPEC GROUP MODULE OUTDIR` generates one group.
  The profiles are `default` and `anthropic`. Until the
  runtime is split, the code generated this way calls `Cloudflare_runtime`
  (only its general parts). The rest of the driver (`main.ml`) is
  Cloudflare's: its library layout and `groups.json`.
- **The runtime** is split. `Openapi_runtime` (`runtime/core/`) is what
  generated code needs whatever the API:
  - operations;
  - path and query encoding;
  - multipart bodies;
  - union and lenient codecs;
  - pages;
  - server-sent events (`Sse`).

  `Cloudflare_runtime` includes it, and adds Cloudflare's base URL, its
  envelope, credentials and errors, and the transport helpers, retries,
  logs and settings that the runners use. Code generated for plain specs
  links with `Openapi_runtime` alone. It runs with the same runners, given
  `Headers` credentials (other APIs' errors decode as `Status`).
  `extra_schemas` in a profile generates schemas no operation refers to.
  Anthropic's names its stream events, which `Sse.decode` decodes.
- **OpenAPI 3.1** (`gen/src/openapi31.ml`): 3.1 schemas are rewritten
  into the 3.0 forms the generator reads:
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
- **Grouping:** operations are generated by group
  (`x-fern-sdk-group-name`). Of the spec's 3,951 operations, 273 have no
  group:
  - 271 are account- or zone-specific copies of operations that also exist
    with a combined `/{account_or_zone}/{account_or_zone_id}` path. That
    form is grouped and generated, with an `account_or_zone` argument
    (e.g. `Cloudflare_api_rulesets.list ~account_or_zone
    ~account_or_zone_id`), so the copies are left out.
  - The other 2 (NEL settings) get a group from `gen/groups.json`, by tag.
    Their method names are derived from the HTTP method and the path, in
    the style of Cloudflare's SDKs (`list`, `get`, `create`, `update`,
    `edit`, `delete`, or an action's name). A name already taken in the
    group gets the scope as a suffix, so existing functions keep theirs.
