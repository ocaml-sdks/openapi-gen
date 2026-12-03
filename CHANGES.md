## 0.1.0

First release, extracted from
[cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare), whose bindings
it generates. Ten packages:

- the generator, `openapi-gen`;
- the runtime of generated code, `openapi-runtime`;
- the runners: `openapi-lwt` with its backends `openapi-lwt-curl`,
  `openapi-lwt-cohttp` and `openapi-lwt-js`, `openapi-eio` and
  `openapi-async`;
- typed GraphQL: `graphql-select` and `graphql-select-openapi`.

`openapi-eio` and `openapi-async` need OCaml 5.1 or later. The other
packages work with OCaml 4.14 or later.

The notes below also say what changed for users of the development
versions pinned from git: "was ...", "now ...", "no longer ...".

### openapi-gen

- Bindings for OpenAPI specifications, 3.0 and 3.1, with a module for
  each group of operations. Profiles, `default`, `anthropic`, `github`
  and `stripe`, say what a specification does not, and overrides correct
  it. The generator is also a library, for other front ends. Tried on
  Cloudflare's, Anthropic's and GitHub's specifications.
- Generated libraries have an `Api` module for the runners, as in
  `Openapi_lwt.Make (Github_api.Api)`. It has the base URL of the
  specification's first server, reads credentials from environment
  variables named after the security schemes or the profile, and sends
  the profile's client headers, such as `anthropic-version`.
- Library mode: each schema the groups use is generated once, not in
  each group. Schemas are grouped into units of about 100 by the groups
  that use them; `--chunk` sets the size. Each group keeps an alias for
  every schema it uses, and the library's main module gives access to the
  groups, `Api` and every schema, such as `Github_api.Issue`.
  `Profile.external_schema` names component schemas defined in another
  module. Stripe's bindings now have 640,000 lines instead of 4.2
  million, and build in 3 minutes of CPU instead of 46.
- The layout of the units of shared schemas is a library function,
  `Shared.plan`, with `Shared.emit_units`, for other front ends.
  `openapi-gen` uses it; its output is unchanged.
- Merge patches, RFC 7396: an operation whose JSON body is a merge patch
  takes `M.patch` instead of the record `M.t`, in the module `M` of each
  record its body reaches. `M.patch` takes an optional argument per
  member: `None` sends `null`, maps set or remove entries one by one, and
  nested records take their own patch. `M.patch_of ~before after`
  computes the patch between two records. Neither ever sends a read-only
  member, nested ones included: `M.patch_read_only` lists them. `Profile.merge_patch` selects
  the operations: by default, those whose body can be
  `application/merge-patch+json`. `openapi-gen --merge-patch` adds every
  `PATCH`. `Openapi_runtime.Patch` does the work. This comes from
  gcloud's patch constructors, which edited generated code to add them,
  and gives the same JSON bodies.
- A JSON request body that cannot be `application/json` is now sent with
  its own `Content-Type`, as an operation header; it was sent as
  `application/json`. This concerns bodies that list only
  `application/merge-patch+json` or another `+json` type, such as
  Cloudflare's SCIM operations, `application/scim+json`. Of several JSON
  types, `application/json` is preferred, then
  `application/merge-patch+json`.
- Dates and times: `date-time` is `Ptime.t` and `date` is `Ptime.date`,
  through `Profile.formats` and `Profile.date_formats`, with the codecs
  and text forms of `openapi-runtime`. Their fields are options even when
  required, except in form bodies.
- Integers that an OCaml `int` does not hold on every target, 31 bits
  with wasm_of_ocaml: `int64`, `uint32` as `Openapi_runtime.Uint32.t`,
  and Stripe's `unix-time` as `Ptime.t`, with the runtime's codecs, through
  `Profile.integer_formats` and `Profile.standard_formats`.
- Integers whose format does not say otherwise, `int32` included, are
  what `Profile.integer` says: `int` by default, `int64` in GitHub's
  profile, whose ids are beyond 2^30. `openapi-gen --int64` makes them
  `int64`s whatever the profile, for js_of_ocaml and wasm_of_ocaml.
- `Profile.param_formats`: scalars for the formats of parameters, tried
  before `formats`. gcloud's `uint32` parameters are `int`s, while its
  fields are `Uint32.t`s. None by default.
- A union of lists of objects is a list of a union, as GitHub's
  stargazers. An optional request body without a schema is left out. So
  all 1,288 of GitHub's operations are generated.
- Operations may carry their own base URL: `Profile.base_url` in
  generated code, `op.base_url` in the runtime.
- Path parameters with `allowReserved` may keep their slashes, with
  `Profile.reserved_paths` and `Openapi_runtime.path_reserved`, as
  Google's Go client sends its resource names. This is not RFC 6570's
  `{+name}`, which also keeps `?`, `#`, `[`, `]` and `%XX`. Off in the
  profiles here.
- Enum values may have documentation and be deprecated, from
  `x-enum-descriptions` and `x-enum-deprecated`. `Normalise.Enum` holds
  `enum_value` records instead of pairs.
- `Normalise.Custom_response`: a response whose type and `make`
  arguments a front end writes, as gcloud does for its pages and
  long-running operations.
- Members whose absence stands for their zero value, marked
  `x-zero-default`, in `Normalise.field.absent`: plain fields, where
  absence or `null` decodes to the zero value, or to an enum's first
  value. The zero is not sent, and `make` defaults to it.
- `Emit.generate ?header`: a front end's documentation for a group's
  module.
- `Profile.libraries` lists other libraries that generated code uses.
  `Profile.date_formats_in ~runtime`, `integer_formats_in` and
  `standard_formats_in` name the codecs in another runtime module.
- Retry rules in the profiles: `github` waits 60 s after any rate limit
  that gives no delay, and its `libraries` is `graphql-select-openapi`;
  `stripe` sends an `Idempotency-Key`; `anthropic` retries 409 and every
  method. A profile's `retry_rules` are the generated `Api`'s. The
  `github` profile also paces requests: 4 at once, and mutations one at
  a time, a second apart.
- GitHub:
  - The `github` profile sends `Accept: application/vnd.github+json` and
    `X-GitHub-Api-Version: 2022-11-28`.
  - An operation that answers other 2xx statuses with other schemas
    returns a union by status, with the constructors `Success`,
    `Created`, `Accepted` and so on. GitHub's statistics, which answer
    202 while they are being computed, and 8 more operations do.
- Fixed after a review of the generator:
  - The fields with any names of a form, `additionalProperties`, made an
    `.mli` that did not parse when their documentation could not be put
    in a comment.
  - An `x-zero-default` member that may be `null`, in a type sent in
    requests, was documented as an `option option`.
  - `--chunk 0` made empty units. `--chunk` must now be at least 1, and
    `Shared.plan` raises `Invalid_argument`.
  - `$ref`s are percent-decoded and unescaped as RFC 6901 says. A
    `description` next to a `$ref` now documents a union alternative too.
    A `nullable` one, which OpenAPI 3.1's `anyOf` with `null` gives,
    makes a JSON response an option, as for Anthropic's
    `GET /v1/environments/{id}/work/poll`.
  - `Emit` has no global state. An `Emit.env` is passed along instead:
    the runtime module, the `@canonical` paths, and the codec of `x-bytes`
    arrays, which was Cloudflare's. `Emit.rt` and `Emit.canonical` are
    gone.
  - A group's documentation escapes the specification's names and the
    reasons why operations were not generated, and has no "Operations:"
    line without operations. Unit digests sort the groups' names.
  - CI builds the documentation, with no odoc warning.
- Names and types in Stripe's bindings:
  - The enum value `""`, Stripe's "unset", is the constructor `Empty`,
    after the names of the other values, or `Empty_2` if a value is
    `"empty"`. It was `M`.
  - With `openapi-gen`'s profiles, component names keep their first
    word: `deleted_customer` was `Customer_2`, `bank_account`
    `Account_4`, Anthropic's `BashTool_20250124` `M20250124`, and GitHub's
    `get_all_budgets` `All_budgets`. The prefix that Cloudflare's names
    start with, their area, is not one of theirs. `Normalise.run`,
    `Normalise.make_state`, `Normalise.schemas` and `Shared.plan` take
    `?strip_area`, `true` by default as before.
  - A union of one type, an `anyOf` or `oneOf` with one alternative, is
    that type, not a variant of one constructor and `Other`: 342 of
    Stripe's types, 2 of GitHub's and 14 of Cloudflare's. Its description
    and `nullable` describe the use, as for an `allOf` of one branch. A
    union whose alternative has a tag, a member with one value, stays a
    tagged union of one case when it is declared as one: a component, an
    inline alternative or a `discriminator`, as Cloudflare's 15 were. A
    union of one `$ref` where it is used is that type even then, as
    Stripe's unions of objects with an `object` member: `discount :
    Discount.t option`. `Normalise.ref_name` is `schema_ref_name` through
    unions of one type. A component that is an untagged union of one
    `$ref` is another name for that type, `module X = Y`, not a second
    identical record, as Cloudflare's
    `cc_ApplicationDurableObjectsConfiguration` and 3 more were.
  - An alternative of an untagged union that is a single string is a
    constant constructor named after it. Stripe's `anyOf: [{...}, {enum:
    [""]}]`, "set to "" to unset", is `Empty`, in 330 places; it was
    `String of string`, which took any string. Its `trial_end` takes
    `Now`. Cloudflare's `"off"`, `"true"` and `"false"` are `Off`, `True`
    and `False`. Another string decodes to `Other`.
  - Documentation whose string literals are well formed, with balanced
    quotes as in `"male" or "female"`, is a doc comment, not an
    `[@ocaml.doc]` attribute, as `Markdown_odoc.comment_safe` decides.
    Attributes went from 172 to 6 in Stripe's bindings, 723 to 4 in
    GitHub's and 2,415 to 12 in Cloudflare's. Those left have an odd
    quote.

### openapi-runtime

- `Openapi_runtime` is what generated code refers to: operations, codecs
  for tagged and untagged unions, lenient decoding and `null` in
  requests, pages by cursor, page number, backward paging and `Link`
  header, and server-sent events. `Openapi_runner`, in
  `openapi-runtime.runner`, is what the runners share: errors,
  credentials, requests, retries, logs, settings, and `API`, with
  `Env_api` for an API configured by environment variables. The two have
  nothing in common, so that an SDK's runtime can include the first and
  define its own errors without shadowing any, or include both. odoc
  3.2.1 kept both `Error` exceptions, which made references to the SDK's
  own ambiguous; `test/doc` checks this.
- On OCaml 4.14, the runtime's per-domain values, its random state and
  tag stack, are global, and its response cache, `Cache.lru`, has no
  lock: use it from one thread, as the Lwt runners do.
  `Openapi_runtime.rng` is `unit -> Random.State.t`; it was a
  `Domain.DLS.key`.
- Dates and times: codecs and text forms, `Openapi_runtime.date_time`,
  `date`, `optional` and others, with a new dependency on ptime. They read
  RFC 3339 with any offset, or none, read as UTC, and write UTC with `Z`.
- Integers: `int64` is read leniently by `Openapi_runtime.int64`, from a
  JSON number or a decimal string. `uint32` is `Openapi_runtime.Uint32.t`,
  a private `int64`, built by `Uint32.of_int_exn`. Stripe's `unix-time`
  is a `Ptime.t`, through `Openapi_runtime.unix_time`.
- Codecs for scalars carried as strings, for profiles' `formats`, such as
  Google's 64-bit integers and bytes: `Openapi_runtime.int64_string`,
  `uint64_string` with `uint64_to_string`, and `base64` with
  `base64_encode`, which reads both the standard and the URL-safe
  alphabet.
- `int64`, `int64_string`, `uint64_string` and `Uint32.jsont` reject a
  number with a fraction; `1.5` was read as `1`. `unix_time` keeps
  fractions.
- `Openapi_runtime.Patch`: merge patches, RFC 7396, for the generator's
  patch constructors.
- Paths: `path_segment` and `path_reserved` raise `Invalid_argument` on a
  segment `.` or `..`. libcurl and fetch resolve such segments, encoded as
  `%2E%2E` or not, so a parameter would name another resource:
  `DELETE /b/my-bucket/o/..` was sent as `DELETE /b/my-bucket/`.
  `path_reserved` keeps `/` and RFC 3986's pchar, that is
  `!$&'()*+,;=:@` and the unreserved characters, and encodes everything
  else, `%` included, as Google's Go client does: Pub/Sub takes `%2B`
  literally.
- Operations may carry their own base URL, `op.base_url`, set by `make
  ?base_url`. The runners use it unless the client has one:
  `Openapi_runtime.request_base_url` picks the client's, then the
  operation's, then the API's. `Config.base_url` is now only the
  client's: `Env_api.config_from_env` no longer copies the API's into it.
  Code that builds `op` records literally needs the new field.
- Pages: `list_page_jsont ~in_last_item:true`, for Stripe's lists, read
  `has_more` in the last item instead of the page, so every page seemed
  to have a next one. `Link_page`: several `Link` headers are one list,
  `rel` is matched in any case, and a fragment is dropped from the next
  page's query.
- Server-sent events: a byte order mark that arrives byte by byte is
  skipped. The first event was lost.
- Multipart boundaries start with `ocaml-openapi-`, not
  `ocaml-cloudflare-`.
- Rate limits and retries, in `Openapi_runner.Retry`, follow GitHub's
  guidance. The runtime makes the decisions, so every runner function,
  `run`, `download` and the others, behaves the same:
  - The API's rules, `Retry.rules`, in a new `API.retry_rules`, classify
    a failed response from its status, headers and body: `classify`
    gives a `Retry.verdict`. `Env_api` gives `Retry.default_rules`. This
    replaces `Retry.t.retryable` and `Retry.retryable_status`.
  - Rate limits are recognised: a 429, and with GitHub's rules,
    `Retry.github_rules`, GitHub's 403 with `x-ratelimit-remaining: 0`, a
    `Retry-After` or a message about a secondary limit. They are retried
    whatever the method: after `Retry-After`, or a second after
    `x-ratelimit-reset` when the remaining count is 0, or else after a
    minimum delay that doubles each time, or with backoff. That minimum is
    60 s after GitHub's message about a secondary limit, else the API's
    `rate_limit_delay`; `Retry.t.rate_limit_delay` overrides both. A wait
    longer than `max_retry_after` fails at once.
  - A 403 is a rate limit only with GitHub's rules.
    `Retry.forbidden_rate_limits` wraps a classification to do that, and
    `Retry.github_rules` wraps the default one. `Retry.classify`, the
    default, no longer takes a 403 for a rate limit.
  - A message about a secondary rate limit without `Retry-After`,
    GitHub's "secondary rate limit" or the older "abuse detection", means
    waiting at least 60 s, then twice as long, whatever the API's
    `rate_limit_delay`. This is the verdict's new `minimum`. With the
    default rules this applies to a 429 only, as a 403 is a rate limit
    with GitHub's rules only. `Retry.t.rate_limit_delay` still overrides
    it.
  - A new error, `Rate_limited { error; retry_after; reset; headers }`,
    wraps the response's error, with when the limit resets, the rate-limit
    headers and the request ids, from `rate_limit_headers`. A 429 that was
    an `Api` or `Status { status = 429 }` error is now inside it.
  - Requests that are not idempotent, `POST` and `PATCH`, are no longer
    retried after a 408, a 5xx or a transport error, since they may have
    been performed. They are when the call says they are idempotent, with
    `run ~idempotent` and likewise `Client.run`, `fold_pages`, `all` and
    `download`; or when the operation says so, with `make ~idempotent`
    and a new `op.idempotent`; or when the API retries every method,
    `retry_all_methods`, as Cloudflare's and Anthropic's do; or when the
    API takes an idempotency key, `idempotency_key`. Stripe's
    `Idempotency-Key` is one per request, the same at each attempt, and an
    operation's own key is kept.
  - 409 is retried only by APIs that say so, with `Retry.classify
    ~conflict:true`: Cloudflare's and Anthropic's.
  - `Retry.decode` returns the verdict with the error, and takes `~now`
    and `?rules`; so does `Retry.failure`. New: `Retry.prepare`,
    `Retry.decide` and `Retry.transport`.
  - `Log.Response` has the response's rate-limit headers and request ids,
    `headers`, for instance to pace requests on `x-ratelimit-remaining`.
- Redirects, in `Openapi_runner.Redirect`, are followed the same way with
  every backend. 301, 302, 307 and 308 keep the method and body, and 303
  becomes a `GET`. At most 5 are followed, and only to `http` and `https`
  URLs: a `Location` to `file:`, `ftp:` and others is the answer.
  Credentials, `Authorization`, `Cookie` and the headers of `Headers`
  credentials, are only sent on the same origin. Each redirect is logged,
  as a new `Log.Redirect` event. Operations whose response is `Raw`
  return the redirect, and `exchange` and `upload` do not follow it.
- Pacing, per API, in `API.pacing` and `Openapi_runner.Pacing`, none by
  default: at most so many requests and mutations in flight, and an
  interval between mutations. Each `Client.t`, now a record in every
  runner, has its own, and the functions without client share one per
  `Make` instance. `Pacing.reserve` is safe between domains, for Eio.
- Conditional requests: `Openapi_runner.Cache`, by default an in-memory
  LRU cache, `Cache.lru`, keyed by method, URL and a digest of all request
  headers. `Log.Response` has a new field `cached`.
  `Openapi_runner.poll_interval` reads `X-Poll-Interval`.
- The runners share their retry and redirect loop, `Openapi_runner.Loop`.
- `Status` errors have the error object's `code`, a string or an integer
  in decimal, its `param`, and its other string members in `details`,
  such as Stripe's `decline_code` and `doc_url`. `pp_error` prints the
  code and the parameter.
- In log events, URLs and a redirect's location have their secrets
  replaced: the values of the query parameters listed in the new
  `API.log_redact`, by default `Log.default_redact`, which lists `key`,
  `api_key`, `apikey`, `access_token`, `token`, `upload_id`, `signature`,
  `sig`, the parameters of AWS's and Google's signed URLs,
  `client_secret` and `password`. New: `Log.redact_url` and
  `Log.redacting`.
- An upload's content type is checked as other headers are, in every
  runner, with `upload_content_type`: CR, LF or NUL raise
  `Invalid_argument`.
- Headers: an API's default headers, `API.headers`, no longer replace a
  body's `Content-Type` or the `User-Agent`: `with_headers` drops a
  default `Content-Type` or `User-Agent`. `to_http` documents which
  headers win: the operation's and a call's, then the credentials', then
  the body's `Content-Type` and the `User-Agent`, then the API's defaults.
  `Openapi_runtime.add_headers` adds a call's headers, which replace the
  operation's of the same names.
- `Env_api`: `NAME_BASE_URL` now applies wherever the API's base URL
  does, as it is `base_url`, read when the functor is applied, and as
  `NAME_LOG` applies wherever no logger is given. Only `Client.from_env`
  honoured it, and it still makes it the client's base URL, which
  overrides the operations' own. An explicit `~base_url` wins. Its
  documentation says how to replace its `User-Agent`, retry rules and
  pacing: redefine them after an `include`, as generated `Api`s do; its
  parameter is unchanged.

### Runners: openapi-lwt, with openapi-lwt-curl, openapi-lwt-cohttp and openapi-lwt-js; openapi-eio; openapi-async

- The runners are functors over an API: `openapi-lwt`, a dune virtual
  library with the backends `openapi-lwt-curl`, `openapi-lwt-cohttp` and
  `openapi-lwt-js`, `openapi-eio` and `openapi-async`. `checks/robust`
  checks their retries, timeouts and streamed bodies against a server
  that injects faults, with fetch under node: every runner gives the same
  outcomes and error messages.
- Every runner has `exchange`, which returns the whole response whatever
  its status and only retries transport errors and timeouts, and `sleep`
  and `now`. `run`, `fold_pages`, `all`, `download`, `exchange` and the
  `Client` functions take `?follow_redirects`.
- For GitHub:
  - Conditional requests: a client made with `Client.make ?cache`, with
    an `Openapi_runner.Cache`, sends `If-None-Match` or
    `If-Modified-Since` with a `GET` that was answered before with an
    `ETag` or `Last-Modified`, and decodes the stored response on a 304.
    Not for `download`, `exchange` and `upload`.
  - `?headers` on every runner function and `Client` function, which
    replace the operation's headers of the same names.
  - `?on_response` on every call, called with the status and headers of
    every response.
  - The guide to running operations, `doc/runners.md`, gives GitHub's
    advice on failing requests, and explains the 404s of private
    resources.
- `Openapi_eio.S` and `Openapi_async.S` have `exception Error`, as
  `Openapi_lwt.S` does, the same as `Openapi_runner.Error`. The error
  messages of `Openapi_eio.make` name `Openapi_eio`.
- The libcurl backends, `openapi-lwt-curl` and `openapi-async`, have one
  multi handle per program and backend, owned by a worker thread, instead
  of an easy handle and a thread per transfer:
  - Requests reuse connections, share HTTP/2 connections, and share the
    DNS and TLS session caches. Requests started together wait for the
    first connection, with `CURLOPT_PIPEWAIT`. Up to 32 idle connections
    are kept.
  - The worker never waits for the event loop. Events come back through
    `Lwt_preemptive.run_in_main_dont_wait` and Async's external jobs,
    `Async_kernel_scheduler.Private`. Commands reach the worker through a
    pipe watched by `curl_multi_poll`, as ocurl has no
    `curl_multi_wakeup`.
  - A response body is paused, with `CURL_WRITEFUNC_PAUSE`, when 16
    chunks are unread, and a request body while its next chunk is
    awaited. Cancelling removes the transfer at once.
  - The worker is stopped at exit, and started anew in a forked child.
  - When a reused connection turns out to have been closed by the server
    before any byte of the response, libcurl sends the request again on
    another, without the runners' retry rules seeing it. So a request
    that they would not retry goes on a new connection, as `Retry.prepare`
    decides from its method, `?idempotent`, the operation, an idempotency
    key and rules that retry every method. So does a streamed upload, as
    a stream cannot be sent again. The connection may be reused
    afterwards; `test/curl` checks this. `Openapi_http.send` and
    `send_stream`, the backend interface of `openapi-lwt`, take
    `?idempotent`.
  - TLS handshakes now run one at a time, in the worker.
- libcurl is limited to HTTP and HTTPS in `openapi-lwt-curl` and
  `openapi-async`, which read `file://` URLs before.
- The libcurl transfer is one source file, `curl/openapi_curl.ml`, copied
  into `openapi-lwt-curl` and `openapi-async`, with no new package.
- `openapi-eio` writes and reads HTTP/1.1 itself, with cohttp's codec,
  and no longer depends on `cohttp-eio`. Its IO logged every line at
  `Logs` debug level, bearer tokens and response bodies included, past
  the redaction of `Log`.
- `openapi-lwt-cohttp` writes and reads HTTP/1.1 through an IO of its own
  that logs nothing. cohttp-lwt-unix's IO logged every line at `Logs`
  debug level, as cohttp-eio's did. `checks/robust` fails if a log
  message carries the token or a response body.
- The cohttp backends, `openapi-lwt-cohttp` and `openapi-eio`:
  - A request with a `Content-Range` header, a ranged upload, was sent
    without `Content-Length`, and its body was lost: the http library
    took the range for the body's length. The framing headers are now set
    explicitly.
  - A response body cut short, by the connection ending in the middle of
    a chunked body or before its `Content-Length`, is a transport error,
    retried where allowed. They accepted it as the whole body. They now
    read every response themselves, and cohttp-eio's client is no longer
    used. curl, Async and fetch already failed.
  - They send the request target as `to_http` built it. `Uri` decoded
    escapes on the wire, such as `%41`, `%2B`, `%3A`, `%40` and `%21`,
    which named another resource than curl and fetch did.
  - A URL without a host fails. cohttp and Eio connected to localhost.
- Uploads: a body source that fails, or that is shorter than its
  `~length`, fails at once with cohttp and Eio, which waited for the
  timeout. One that is longer fails with every backend; curl sent its
  first `length` bytes. A response without a body, such as a 204, frees
  its connection at once with cohttp. The watchdogs of uploads are
  stopped on cancellation with Lwt, and no longer doubled with Async.
- fetch: a body with a `Content-Encoding` arrives decoded, while its
  `Content-Length` is the encoded size, and nothing compares them; this
  is now documented. In a browser, fetch hides redirects, which fail with
  a transport error.

### graphql-select

GraphQL has packages of its own, `graphql-select` and
`graphql-select-openapi`. They were `openapi-runtime.graphql` and
`openapi-runtime.graphql-selection`, and `openapi-runtime` has nothing of
GraphQL left.

- `Graphql_select`, in `graphql-select`, depends only on jsont and
  ptime. It has typed GraphQL selections, the runtime of code to be
  generated from GraphQL schemas, GraphQL's wire types, and codecs of
  scalars:
  - `Response`: errors with their paths, and replies;
    `Connection.jsont`.
  - `Scalar`: `Int` and `BigInt` as `int64`, read from numbers or decimal
    strings, with `BigInt` written as a string; `DateTime`, with any UTC
    offset, and `Date` as Ptime values.
- Selections are an applicative, with `let+` and `and+`, indexed by a
  phantom type, the GraphQL type, and nested through object fields.
  Queries and mutations are root selections:
  - printed as one document, with fields of equal arguments merged and
    others aliased `f_1` to `f_n`, every argument a typed variable, and
    `__typename` where a type condition is used or a selection set would
    be empty; `~compact:true` prints it on one line, without indentation;
  - decoded by response key, with errors routed by path. A `null` caused
    by an error is that error, not `None`, and a response without data is
    `` `Rejected ``.
- Nothing of it is GitHub's. An error's code, `Response.code`, is its
  `extensions.code`, or else GitHub's top-level `type`, `type_`. The
  GitHub test modules classify codes themselves.
- `Error.t` is a polymorphic variant, which transports extend. Type
  conditions, with `on` and `cases`, whose `other` is mandatory;
  connections, with `Connection.nodes` and `page_info`; IDs with a
  phantom type; input objects with explicit nulls.
  `test/graphql-selection` has a few of GitHub's types, written as the
  generator is to emit them, with documents and canned responses.

### graphql-select-openapi

- `Graphql_select_openapi`, in `graphql-select-openapi`, depends on
  `graphql-select` and `openapi-runtime`. It makes GraphQL requests
  openapi-runtime operations, for every runner: `op ~query ?variables
  data`, and `Query.op` and `Mutation.op` for selections. Queries are
  idempotent and mutations are not; mutations are never merged.
- Errors without data fail the operation, with `errors` to read them.
  `result` and `Make (Runner).run` turn them into `` `Rejected ``, and add
  `` `Failed `` for failed requests.
- Rate limits in a 200 are classified as rate limits by `classify`, which
  the `github` profile's rules use: an error whose code is in `?codes`,
  by default `rate_limit_codes`, which are GitHub's `RATE_LIMITED`,
  Linear's `RATELIMITED` and Shopify's `THROTTLED`; or GitHub's
  `x-ratelimit-remaining: 0`.
- Connections are followed by `Make (Runner).fold_connection`.
  `checks/graphql` checks it against a fake server, with every runner.
