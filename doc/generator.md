# The generator

How `openapi-gen` turns an OpenAPI specification (3.0 or 3.1) into OCaml
bindings. It was written for Cloudflare's API (3,951 operations, the
bindings of [cloudflare-ocaml](https://github.com/vouillon/cloudflare)),
then checked on Anthropic's and GitHub's specifications; the numbers below
are Cloudflare's.

```
openapi-gen [--overrides FILE] PROFILE SPEC OUTDIR LIBRARY
openapi-gen [--overrides FILE] --group PROFILE SPEC GROUP MODULE OUTDIR
```

The first form generates one library, with one module per group of
operations, and its `dune` file; the second generates the module of one
group. The profiles are `default` and `anthropic`; other front ends (such
as `cloudflare-gen`) use the `openapi-gen` library with their own.

- **Docs:** descriptions are Markdown, converted to odoc
  (`Markdown_odoc`). All 49,865 descriptions and summaries of Cloudflare's
  specification convert with no odoc warning. Operation docs include the
  request line, the profile's additions and `@param` for each parameter.
  Field docs include the spec's example value.
- **Schemas:**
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
  - Unions of scalars collapse to the scalar.
  - **Untagged unions** (463 in Cloudflare's API) become variants with one
    constructor per alternative, plus `Other of Jsont.json`. Decoding
    (`Openapi_runtime.Untagged`) only tries alternatives of the value's
    kind (string, number, object, …), and an enum alternative only for one
    of its values.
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
    Text and JSON parts come before files. `Openapi_runtime.to_http`
    encodes the parts, with a deterministic boundary chosen not to occur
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
- **Types sent in requests** (reachable from a request body): an optional
  member that may be `null` and that the server does not set is an
  `'a option option` (`Openapi_runtime.nullable`), so that `null` can be
  sent and a value read is sent back as it was; a required member the
  server sets (`readOnly`) is optional in `make`, and left out of the JSON
  while it holds the zero value `make` gives it.
- **Overrides** (`--overrides FILE`, `Overrides`): corrections to the
  specification, e.g. found against the live API. Each is a JSON Merge
  Patch (RFC 7386) at a JSON pointer (with RFC 6901 escapes: `~1` for `/`
  in a path); members whose name starts with `_` are comments.
- **Profiles** (`Profile`): what the generator needs to know about an API
  beyond its specification. That is how operations are grouped and named,
  whether responses come in an envelope (and its members), extra
  documentation for operations, how operations with the same name are
  told apart, and the runtime module the generated code calls.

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
  - **Extra schemas** (`extra_schemas`): schemas no operation refers to,
    generated nonetheless: Anthropic's stream events, which `Sse.decode`
    decodes.

  Cloudflare's profile (in `cloudflare-gen`) adds its `x-fern-sdk-*`
  groups and names, the `{success, errors, messages, result,
  result_info}` envelope, token permissions and plans in the docs, and
  `_account`/`_zone` suffixes.
- **`Api`** (`Api_emit`): every generated library has a module `Api`, an
  `Openapi_runtime.API` for the runners (`Openapi_lwt.Make (Lib.Api)`):
  - its base URL is the first server's (variables replaced by their
    defaults);
  - its credentials come from environment variables: the profile's
    (`credentials`), else those of the security schemes (`NAME_TOKEN` for
    a bearer token, OAuth2 or OpenID Connect, `NAME_API_KEY` for an API key
    in a header), else `NAME_TOKEN`; `NAME` is the profile's `env`, else
    the library's name without `_api`;
  - it sends the profile's client headers (with their values) unless the
    credentials or the operation set them;
  - `NAME_BASE_URL` and `NAME_LOG` set the base URL and the logs.

  `openapi-gen --api PROFILE SPEC LIBRARY OUTDIR` generates it alone.
- **The runtime** (`openapi-runtime`): `Openapi_runtime` is what generated
  code needs, whatever the API (operations, path and query encoding,
  multipart bodies, union and lenient codecs, pages, server-sent events),
  and what the runners share (requests and responses, errors, retries,
  logs, settings). The runners (`openapi-lwt`, `openapi-eio`,
  `openapi-async`) are functors over an `Openapi_runtime.API`: its default
  base URL, `User-Agent`, logger and settings from the environment.
  `Env_api` makes one from environment variables (`GITHUB_TOKEN`, ...).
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
