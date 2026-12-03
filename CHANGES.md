## 0.1.0

First release, extracted from
[cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare), whose bindings
it generates. Ten packages: the generator (`openapi-gen`), the runtime of
generated code (`openapi-runtime`), the runners (`openapi-lwt` with its
backends `openapi-lwt-curl`, `openapi-lwt-cohttp` and `openapi-lwt-js`,
`openapi-eio`, `openapi-async`), and typed GraphQL (`graphql-select`,
`graphql-select-openapi`).

OCaml versions: OCaml >= 4.14 for `openapi-runtime`, `openapi-gen`,
`graphql-select`, `graphql-select-openapi`, `openapi-lwt` and its
backends; OCaml >= 5.1 for `openapi-eio` and `openapi-async`.

The notes below also say what changed for users of the development
versions pinned from git ("was ...", "now ...", "no longer ...").

### openapi-gen

- Bindings for OpenAPI specifications (3.0 and 3.1), one module per group
  of operations, with profiles (`default`, `anthropic`, `github`,
  `stripe`) and overrides; also a library, for other front ends. Tried on
  Cloudflare's, Anthropic's and GitHub's specifications.
- Generated libraries have an `Api` module for the runners
  (`Openapi_lwt.Make (Github_api.Api)`): the base URL from the
  specification's servers, credentials from environment variables (from
  its security schemes, or the profile's), and the profile's client
  headers (`anthropic-version`).
- Library mode: the schemas the groups use are generated once, in units of
  about 100 grouped by the groups using them (`--chunk`), not in each
  group; the groups keep an alias for each schema they use, and the
  library's main module has the groups, `Api` and each schema
  (`Github_api.Issue`). `Profile.external_schema`: component schemas
  defined in another module. Stripe's bindings: 640,000 lines instead of
  4.2 million, built in 3 minutes of CPU instead of 46.
- The library mode's units of shared schemas are a library function
  (`Shared.plan`, `Shared.emit_units`), for other front ends; `openapi-gen`
  uses it (output unchanged).
- Merge patches (RFC 7396): operations whose JSON body is a merge patch
  (`Profile.merge_patch`, by default a body that can be
  `application/merge-patch+json`; `openapi-gen --merge-patch` adds every
  `PATCH`) take `M.patch`, built by `M.patch` (an optional argument per
  member: `None` sends `null`, maps set or remove entries one by one,
  nested records take their patch) or `M.patch_of ~before after` (RFC
  7396's diff), in the module of each record their body reaches;
  `Openapi_runtime.Patch` underneath. From gcloud's patch constructors
  (same JSON bodies), which edited generated code to add them.
- A JSON request body that cannot be `application/json` (only
  `application/merge-patch+json`, or another `+json` type, listed:
  Cloudflare's SCIM operations, `application/scim+json`) is sent with its
  own `Content-Type`, an operation header; it was sent as
  `application/json`. Of several JSON types, `application/json` is
  preferred, then `application/merge-patch+json`.
- Dates and times: `date-time` is `Ptime.t` and `date` is `Ptime.date`
  (`Profile.formats`, `Profile.date_formats`), with codecs and text forms
  in `openapi-runtime` (see below). Their members are options even when
  required, except in form bodies.
- Integers an OCaml `int` does not hold everywhere (31 bits with
  wasm_of_ocaml): `int64`, `uint32` (`Openapi_runtime.Uint32.t`) and
  Stripe's `unix-time` (`Ptime.t`), with the runtime's codecs
  (`Profile.integer_formats`, `Profile.standard_formats`).
- Integers without a format saying otherwise (and `int32`) are what the
  profile says (`Profile.integer`): `int` by default, `int64` in GitHub's
  profile (its ids are beyond 2^30); `openapi-gen --int64` makes them
  `int64`s whatever the profile, for js_of_ocaml and wasm_of_ocaml.
- `Profile.param_formats`: scalars for parameters' formats, tried before
  `formats` (gcloud's `uint32` parameters are `int`s, its members
  `Uint32.t`s); none by default.
- Alternatives between lists of objects are lists of alternatives (GitHub's
  stargazers); an optional request body without a schema is left out, so
  all 1,288 of GitHub's operations generate.
- Operations may carry their own base URL (`Profile.base_url` in
  generated code; `op.base_url` in the runtime).
- Path parameters with `allowReserved` may keep their slashes
  (`Profile.reserved_paths`, `Openapi_runtime.path_reserved`: Google's
  resource names, as its Go client sends them; not RFC 6570's `{+name}`,
  which also keeps `?`, `#`, `[`, `]` and `%XX`); off in the profiles
  here.
- Enum values may have docs and be deprecated (`x-enum-descriptions`,
  `x-enum-deprecated`); `Normalise.Enum` holds `enum_value` records
  instead of pairs.
- `Normalise.Custom_response`: a response whose type and `make` arguments
  a front end writes (gcloud's pages and long-running operations).
- Members whose absence stands for their zero value (`x-zero-default`,
  `Normalise.field.absent`): plain, absent or `null` decoded as the zero
  (an enum's first value), the zero not sent, `make` defaulting to it.
- `Emit.generate ?header`: a front end's doc comment for a group's module.
- `Profile.libraries` (other libraries of generated code), and
  `Profile.date_formats_in ~runtime` (`integer_formats_in`,
  `standard_formats_in`) naming the codecs in another runtime module.
- Retry rules of the profiles: `github` (60 s after any rate limit without
  a delay; its `libraries` is `graphql-select-openapi`) and `stripe`
  (`Idempotency-Key`); `anthropic` retries 409 and every method; a
  profile's `retry_rules` is the generated `Api`'s. Pacing in the `github`
  profile: 4 requests at once, mutations one at a time and a second apart.
- GitHub:
  - The `github` profile sends `Accept: application/vnd.github+json` and
    `X-GitHub-Api-Version: 2022-11-28`.
  - Operations answering other 2xx statuses with other schemas return a
    union by status (`Success`, `Created`, `Accepted`...): GitHub's
    statistics (202 while computed) and 8 more.
- From a review of the generator:
  - a form's fields with any names (`additionalProperties`) whose doc is
    not comment-safe made an `.mli` that did not parse;
  - an `x-zero-default` member that may be `null`, in a type sent in
    requests, was documented as an `option option`;
  - `--chunk 0` made empty units (`--chunk` must be at least 1;
    `Shared.plan` raises `Invalid_argument`);
  - `$ref`s are percent-decoded and RFC 6901-unescaped; a `description`
    next to a `$ref` documents a union alternative too, and a `nullable`
    one (OpenAPI 3.1's `anyOf` with `null`) makes a JSON response an
    option (Anthropic's `GET /v1/environments/{id}/work/poll`);
  - `Emit` has no global state: an `Emit.env` (runtime module,
    `@canonical` paths, the codec of `x-bytes` arrays, which was
    Cloudflare's) is passed along (`Emit.rt`, `Emit.canonical` are gone);
  - a group's doc escapes the specification's names and the reasons of
    operations not generated, and has no "Operations:" without
    operations; unit digests sort the groups' names;
  - CI builds the documentation, with no odoc warning.
- Names and types in Stripe's bindings:
  - The enum value `""` (Stripe's "unset") is the constructor `Empty` (it
    was `M`), after the other values' names (`Empty_2` if a value is
    `"empty"`).
  - Component names keep their first word with `openapi-gen`'s profiles
    (`deleted_customer` was `Customer_2`, `bank_account` `Account_4`;
    Anthropic's `BashTool_20250124` was `M20250124`, GitHub's
    `get_all_budgets` `All_budgets`): the area prefix of Cloudflare's
    names is not one of theirs.
    `Normalise.run`, `Normalise.make_state`, `Normalise.schemas` and
    `Shared.plan` take `?strip_area` (default `true`, as before).
  - A union of one type (an `anyOf`/`oneOf` with one alternative) is that
    type, not a variant of one constructor and `Other` (342 of Stripe's
    types, 2 of GitHub's, 14 of Cloudflare's); its description and
    `nullable` describe the use, as a single-branch `allOf`'s. A union
    whose alternative has a tag (a member with one value) stays a tagged
    union of one case, its tag a constructor, when it is declared as one: a
    component, an inline alternative or a `discriminator` (Cloudflare's 15,
    as before); a union of one `$ref` where it is used is that type even
    then (Stripe's, of objects with an `object` member: `discount :
    Discount.t option`). `Normalise.ref_name` is `schema_ref_name` through
    unions of one type. A component that is an untagged union of one
    `$ref` is another name for that type (`module X = Y`), not a second
    identical record (Cloudflare's
    `cc_ApplicationDurableObjectsConfiguration` and 3 more).
  - An alternative of an untagged union that is a single string is a
    constant constructor named after it: Stripe's `anyOf: [{...}, {enum:
    [""]}]` ("set to "" to unset") is `Empty` (330 of them; it was `String
    of string`, which took any string), its `trial_end` takes `Now`;
    Cloudflare's `"off"`, `"true"`/`"false"`... are `Off`, `True`, `False`.
    Another string decodes to `Other`.
  - Docs with well-formed string literals (balanced quotes: `"male" or
    "female"`) are doc comments, not `[@ocaml.doc]` attributes
    (`Markdown_odoc.comment_safe`): Stripe 172 attributes -> 6, GitHub
    723 -> 4, Cloudflare 2,415 -> 12; those left have an odd quote.

### openapi-runtime

- `Openapi_runtime`, what generated code refers to: operations, codecs
  (tagged and untagged unions, lenient decoding, `null` in requests),
  pages (cursors, page numbers, backward paging, `Link` headers),
  server-sent events; and, in `openapi-runtime.runner`, `Openapi_runner`,
  what the runners share: errors, credentials, requests, retries, logs,
  settings, and `API` (`Env_api`: an API configured by environment
  variables). The two have nothing in common, so that an SDK's runtime
  can include the first and define its own errors without shadowing any
  (odoc 3.2.1 kept both `Error` exceptions, and references to its own
  were ambiguous: `test/doc`), or include both.
- On OCaml 4.14, the runtime's per-domain values (random state, tag
  stack) are global and its response cache (`Cache.lru`) has no lock: use
  it from one thread, as the Lwt runners do. `Openapi_runtime.rng` is
  `unit -> Random.State.t` (it was a `Domain.DLS.key`).
- Dates and times: codecs and text forms (`Openapi_runtime.date_time`,
  `date`, `optional`...; a `ptime` dependency): RFC 3339 with any offset
  (none: UTC), encoded in UTC with `Z`.
- Integers: `int64` is read leniently (`Openapi_runtime.int64`: JSON
  numbers or decimal strings), `uint32` is `Openapi_runtime.Uint32.t` (a
  private `int64`; `Uint32.of_int_exn`), and Stripe's `unix-time` is
  `Ptime.t` (`Openapi_runtime.unix_time`).
- Codecs for scalars carried as strings: `Openapi_runtime.int64_string`,
  `uint64_string` (and `uint64_to_string`), `base64` (and
  `base64_encode`: read in the standard or URL-safe alphabet), for
  profiles' `formats` (Google's 64-bit integers and bytes).
- `int64`, `int64_string`, `uint64_string` and `Uint32.jsont` reject a
  number with a fraction (`1.5` read as `1` before); `unix_time` keeps
  fractions.
- `Openapi_runtime.Patch`: merge patches (RFC 7396), for the generator's
  patch constructors.
- Paths: `path_segment` and `path_reserved` raise `Invalid_argument` on a
  segment `.` or `..`: libcurl and fetch resolve such segments, encoded
  (`%2E%2E`) or not, so that a parameter would name another resource
  (`DELETE /b/my-bucket/o/..` sent as `DELETE /b/my-bucket/`).
  `path_reserved` keeps RFC 3986's pchar (`!$&'()*+,;=:@` and the
  unreserved characters) and `/`, and encodes everything else, `%`
  included, as Google's Go client (Pub/Sub takes `%2B` literally).
- Operations may carry their own base URL (`op.base_url`, `make
  ?base_url`), used by the runners unless the client has one
  (`Openapi_runtime.request_base_url`: the client's, the operation's, the
  API's). `Config.base_url` is now only the client's:
  `Env_api.config_from_env` no longer copies the API's into it. Code
  building `op` records literally needs the new field.
- Pages: `list_page_jsont ~in_last_item:true` (Stripe's lists) read
  `has_more` in the last item instead of the page: every page seemed to
  have a next one. `Link_page`: several `Link` headers are one list, `rel`
  is matched in any case, a fragment is dropped from the next page's
  query.
- Server-sent events: a byte order mark arriving byte by byte is skipped
  (the first event was lost).
- Multipart boundaries start with `ocaml-openapi-` (not
  `ocaml-cloudflare-`).
- Rate limits and retries (`Openapi_runner.Retry`), after GitHub's
  guidance; every runner (`run`, `download`, ...) behaves the same, the
  decisions being the runtime's:
  - The API's rules (`Retry.rules`, a new `API.retry_rules`; `Env_api`
    gives `Retry.default_rules`) classify a failed response from its
    status, headers and body (`classify`, a `Retry.verdict`), which
    replaces `Retry.t.retryable` (and `Retry.retryable_status`).
  - Rate limits are recognised: 429, and, with GitHub's rules
    (`Retry.github_rules`), GitHub's 403 with
    `x-ratelimit-remaining: 0`, a `Retry-After` or a secondary-limit
    message. They are retried whatever the method, after `Retry-After`, or
    a second after `x-ratelimit-reset` when the remaining count is 0, or
    else after a minimum delay, doubling (60 s after GitHub's
    secondary-limit message, else the API's `rate_limit_delay`), or
    backoff (`Retry.t.rate_limit_delay` overrides both). A wait longer
    than `max_retry_after` fails at once.
  - A 403 is a rate limit only with GitHub's rules
    (`Retry.forbidden_rate_limits`, a wrapper over a classification:
    `Retry.github_rules` uses it over the default one); `Retry.classify`
    (the default) no longer takes one for a rate limit.
  - A message about a secondary rate limit (GitHub's "secondary rate
    limit", or the older "abuse detection") without `Retry-After` means
    waiting at least 60 s (then twice as long) whatever the API's
    `rate_limit_delay` (the verdict's new `minimum`); with the default
    rules this applies to a 429 only, a 403 being a rate limit with
    GitHub's rules only; `Retry.t.rate_limit_delay` still overrides it.
  - New error `Rate_limited { error; retry_after; reset; headers }`, around
    the response's error: when the limit resets, and the rate-limit
    headers and request ids (`rate_limit_headers`). A 429 that was
    `Api`/`Status { status = 429 }` is now inside it.
  - Requests that are not idempotent (`POST`, `PATCH`) are no longer
    retried after a 408, a 5xx or a transport error (they may have been
    performed), unless the call (`run ~idempotent`, also
    `Client.run`, `fold_pages`, `all`, `download`) or the operation
    (`make ~idempotent`, a new `op.idempotent`) says they are idempotent,
    or the API retries every method (`retry_all_methods`: Cloudflare's,
    Anthropic's) or takes an idempotency key (`idempotency_key`: Stripe's
    `Idempotency-Key`, one per request, the same at each attempt; an
    operation's own key is kept).
  - 409 is retried only by APIs that say so (`Retry.classify
    ~conflict:true`: Cloudflare's, Anthropic's).
  - `Retry.decode` returns the verdict with the error, and takes `~now`
    and `?rules`; `Retry.failure` too; new `Retry.prepare`,
    `Retry.decide`, `Retry.transport`.
  - `Log.Response` has the response's rate-limit headers and request ids
    (`headers`), e.g. to pace requests on `x-ratelimit-remaining`.
- Redirects (`Openapi_runner.Redirect`), followed the same way with every
  backend: 301, 302, 307, 308 with the same method and body, 303 as a
  `GET`; at most 5; only to `http` and `https` URLs (a `Location` to
  `file:`, `ftp:`, ... is the answer); credentials (`Authorization`,
  `Cookie`, `Headers` credentials) only on the same origin; logged (a new
  `Log.Redirect` event). Not for operations whose response is `Raw` (they
  return the redirect), nor `exchange` and `upload`.
- Pacing, per API (`API.pacing`, `Openapi_runner.Pacing`; none by
  default): requests and mutations in flight at most, and an interval
  between mutations, per `Client.t` (now a record in every runner) and per
  `Make` instance for the functions without client. `Pacing.reserve` is
  safe between domains (Eio).
- Conditional requests: `Openapi_runner.Cache`, an in-memory LRU by
  default (`Cache.lru`), keyed by method, URL and a digest of all request
  headers; `Log.Response` has a new field `cached`.
  `Openapi_runner.poll_interval` reads `X-Poll-Interval`.
- The runners share their retry and redirect loop (`Openapi_runner.Loop`).
- `Status` errors have the error object's `code` (a string, or an integer
  in decimal), `param` and its other string members (`details`: Stripe's
  `decline_code`, `doc_url`, ...); `pp_error` prints the code and the
  parameter.
- Log events' URLs (and a redirect's location) have secrets replaced:
  the values of the query parameters of `API.log_redact` (new; by default
  `Log.default_redact`: `key`, `api_key`, `apikey`, `access_token`,
  `token`, `upload_id`, `signature`, `sig`, AWS's and Google's signed URL
  parameters, `client_secret`, `password`); `Log.redact_url`,
  `Log.redacting`.
- An upload's content type is checked as other headers (CR, LF, NUL:
  `Invalid_argument`), in every runner (`upload_content_type`).
- Headers: an API's default headers (`API.headers`) no longer replace a
  body's `Content-Type` or the `User-Agent`: `with_headers` drops a
  default `Content-Type` or `User-Agent`. Precedence documented
  (`to_http`): the operation's headers and a call's, the credentials',
  the body's `Content-Type` and the `User-Agent`, the API's defaults.
  `Openapi_runtime.add_headers`: a call's headers, replacing the
  operation's of the same names.
- `Env_api`: `NAME_BASE_URL` applies wherever the API's base URL does (it
  is `base_url`, read when the functor is applied), as `NAME_LOG` applies
  wherever no logger is given; it was honoured only by `Client.from_env`,
  which still makes it the client's base URL (overriding the operations'
  own). An explicit `~base_url` wins. Its docs: its `User-Agent`, retry
  rules and pacing are replaced by redefining them after an `include` (as
  generated `Api`s do), its parameter being unchanged.

### Runners: openapi-lwt (openapi-lwt-curl, openapi-lwt-cohttp, openapi-lwt-js), openapi-eio, openapi-async

- Functors over an API: `openapi-lwt` (a dune virtual library, with the
  `openapi-lwt-curl`, `openapi-lwt-cohttp` and `openapi-lwt-js`
  backends), `openapi-eio`, `openapi-async`. `checks/robust` checks their
  retries, timeouts and streamed bodies against a fault-injection server
  (fetch under node): same outcomes and error messages with every runner.
- Every runner has `exchange` (the whole response, whatever its status;
  only transport errors and timeouts are retried), `sleep` and `now`;
  `?follow_redirects` (`run`, `fold_pages`, `all`, `download`,
  `exchange`, and the `Client` functions).
- GitHub support in the runners:
  - Conditional requests: `Client.make ?cache` (`Openapi_runner.Cache`)
    sends `If-None-Match` or `If-Modified-Since` with a `GET` answered
    before (with an `ETag` or `Last-Modified`), and decodes the stored
    response on a `304`. Not for `download`, `exchange`, `upload`.
  - Per-call `?headers` (every runner function and `Client.*`), replacing
    the operation's of the same names.
  - Per-call `?on_response`, called with the status and headers of every
    response.
  - README: GitHub's advice on failing requests, and 404s for private
    resources.
- `Openapi_eio.S` and `Openapi_async.S` have `exception Error`, as
  `Openapi_lwt.S` (the same as `Openapi_runner.Error`).
  `Openapi_eio.make`'s error messages name `Openapi_eio`.
- libcurl backends (`openapi-lwt-curl`, `openapi-async`): one multi handle
  per program (per backend), owned by a worker thread, instead of an easy
  handle and a thread per transfer. Requests reuse connections
  (keep-alive), share HTTP/2 connections (multiplexing; requests started
  together wait for the first connection, `CURLOPT_PIPEWAIT`), and the
  DNS and TLS session caches; up to 32 idle connections are kept. No
  thread per transfer. The worker never waits for the event loop: events
  come back through `Lwt_preemptive.run_in_main_dont_wait` and Async's
  external jobs (`Async_kernel_scheduler.Private`); commands reach it
  through a pipe watched by `curl_multi_poll` (ocurl has no
  `curl_multi_wakeup`). Response bodies are paused
  (`CURL_WRITEFUNC_PAUSE`) when 16 chunks are unread, request bodies
  while the next chunk is awaited; cancelling removes the transfer at
  once. The worker is stopped at exit, and started anew in a forked
  child. When a reused connection turns out to be closed by the server
  before any byte of the response, libcurl sends the request again on
  another, unseen by the runners' retry rules: so a request they would
  not retry (not idempotent by `Retry.prepare`: its method, `?idempotent`
  or the operation's, an idempotency key, rules retrying every method)
  goes on a new connection, as does a streamed upload (`upload`: a stream
  cannot be sent again); the connection may be reused afterwards
  (`test/curl`). `Openapi_http.send` and `send_stream` (the backend
  interface of `openapi-lwt`) take `?idempotent`. TLS handshakes now run
  one at a time, in the worker.
- libcurl is limited to HTTP and HTTPS (`openapi-lwt-curl`,
  `openapi-async`), which read `file://` URLs before.
- The libcurl transfer is one source file (`curl/openapi_curl.ml`),
  copied into `openapi-lwt-curl` and `openapi-async` (no new package).
- `openapi-eio` writes and reads HTTP/1.1 without `cohttp-eio`, whose IO
  logs every line at `Logs` debug level (bearer tokens and response bodies
  included, past `Log`'s redaction): the dependency is gone.
- cohttp backends (`openapi-lwt-cohttp`, `openapi-eio`):
  - A request with a `Content-Range` header (a ranged upload) was sent
    without `Content-Length`, its body lost (the http library took the
    range for the body's length); the framing headers are now set
    explicitly.
  - A response body cut short (the connection ending in the middle of a
    chunked body, or before its `Content-Length`) is a transport error
    (retried where allowed), which they accepted as the whole body; they
    now read every response themselves (cohttp-eio's client is no longer
    used). curl, Async and fetch already failed.
  - They send the request target as built (`to_http`'s URL): `Uri`
    decoded escapes on the wire (`%41`, `%2B`, `%3A`, `%40`, `%21`...),
    naming another resource than curl and fetch did.
  - A URL without host fails (cohttp and Eio connected to localhost).
- Uploads: a failing body source, or one shorter than its `~length`,
  fails at once with cohttp and Eio (they waited for the timeout); one
  longer fails with every backend (curl sent its first `length` bytes); a
  response without body (204) frees its connection at once (cohttp); the
  watchdogs of uploads are stopped on cancellation (Lwt) and not doubled
  (Async).
- fetch: a body with a `Content-Encoding` arrives decoded while its
  `Content-Length` is the encoded size; nothing compares them
  (documented). In a browser, fetch hides redirects: they fail with a
  transport error.

### graphql-select

GraphQL has packages of its own, `graphql-select` and
`graphql-select-openapi` (it was `openapi-runtime.graphql` and
`openapi-runtime.graphql-selection`; `openapi-runtime` has nothing of
GraphQL left).

- `Graphql_select` (`graphql-select`, depending only on jsont and
  ptime): typed GraphQL selections, the runtime of code to be
  generated from GraphQL schemas, GraphQL's wire types (`Response`:
  errors with paths, replies; `Connection.jsont`), and codecs of
  scalars (`Scalar`: `Int` and `BigInt` as `int64`, read from numbers
  or decimal strings, `BigInt` written as a string; `DateTime`, with
  any UTC offset, and `Date` as Ptime values).
- Selections are an applicative (`let+`, `and+`) indexed by a phantom
  type (the GraphQL type), nested through object fields; queries and
  mutations are root selections, printed as one document (fields with
  equal arguments merged, others aliased `f_1`...`f_n`, every argument a
  typed variable, `__typename` where a type condition is used or a
  selection set would be empty) (`~compact:true`: on one line, without
  indentation) and decoded by response key, errors routed by path (an
  error-induced `null` is its error's, not `None`; responses without data
  are `` `Rejected ``).
- Nothing of it is GitHub's: an error's code (`Response.code`) is its
  `extensions.code`, or else GitHub's top-level `type` (`type_`); the
  GitHub test modules classify codes themselves.
- `Error.t` is a polymorphic variant, which transports extend. Type
  conditions (`on`, `cases` with a mandatory `other`), connections
  (`Connection.nodes`, `page_info`), IDs with a phantom type, input
  objects with explicit nulls. `test/graphql-selection`: a few of
  GitHub's types written as the generator is to emit them, documents
  and canned responses.

### graphql-select-openapi

- `Graphql_select_openapi` (`graphql-select-openapi`, depending on
  `graphql-select` and `openapi-runtime`): GraphQL requests as
  openapi-runtime operations, for every runner (`op ~query ?variables
  data`; `Query.op`, `Mutation.op` for selections: queries idempotent,
  mutations not, never merged).
- Errors without data fail the operation (`errors`; `` `Rejected `` with
  `result` and `Make (Runner).run`, which add `` `Failed `` for failed
  requests).
- Rate limits in a 200 are classified as rate limits (`classify`: an
  error whose code is in `?codes`, by default `rate_limit_codes`:
  GitHub's `RATE_LIMITED`, Linear's `RATELIMITED` and Shopify's
  `THROTTLED`; or GitHub's `x-ratelimit-remaining: 0`; in the `github`
  profile's rules).
- Connections followed (`Make (Runner).fold_connection`).
  `checks/graphql`: a fake server, with every runner.
