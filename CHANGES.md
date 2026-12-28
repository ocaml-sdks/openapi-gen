## Unreleased

- A tagged union that has no member of its own but the tag is a plain
  variant whose cases hold the alternatives' own types, tag included:
  `Text of Text_block.t | Image of Image_block.t | Other of Jsont.json`,
  rather than a record whose field `type_` held a variant of copies of
  those types without the tag (`Text_block_2.t`), along with the members
  that all alternatives have. Matching is on the value itself, a case is
  built with its constructor, and an unknown tag's `Other` holds the
  whole object. Members that every alternative has, with the same type
  in each, get accessor functions (`Payment_source.id`). A union with
  members of its own stays a record of those, whose case modules hold
  the other members of an alternative, named after its schema with
  `_members` (`A_record_members`) when the schema's own name is its
  whole type's. The generator prefers a
  `discriminator`'s `propertyName` as the tag, and names the module of
  an inline case after the union and the case in lowercase
  (`Caller_code`, was `Caller_Code`). `Openapi_runtime.Tagged.union`
  decodes the new unions.
- A client of `openapi-lwt` or `openapi-async` can have a transport of
  its own (`Client.make ~transport`, and `from_env` and `of_config`), in
  place of the backend that the program's other clients share:
  `Openapi_lwt_navette.transport` and `Openapi_async_navette.transport`
  make one of an httpc client, with its own TLS settings, such as a CA
  certificate and a client certificate, and its own pool of
  connections. The clients made from it keep it. The transports' types
  are in the new libraries `openapi-lwt.transport` and
  `openapi-async.transport`, which the backends' types are equal to; a
  backend of one's own (`implements openapi-lwt` or `openapi-async`)
  makes its `response`, `stream_response`, `chunk` and `failure` types
  those, and its exceptions theirs.
- `Merge.specs` makes one specification of several, for an API
  published in parts: paths, components, webhooks and tags put
  together, a component defined the same way in several kept once, one
  defined differently resolved by the front end or else an error that
  names both, and each operation with its own specification's servers
  and security.
- `Openapi_runner.RUNNER`, which code written once for every runner sees,
  has the runner's clock and sleep (`now`, `sleep`), and its `with_`
  takes `on_response`, for code that paces its own requests by what the
  responses say, such as graphql-gen's client by an API's budget. A
  runner of one's own, or a fake one in tests, needs them too: a runner
  over another one takes them from it.
- `Retry.graphql_rate_limits`, which graphql-gen's
  `Graphql_select_openapi.classify` is, waits until Linear's spent budget
  is whole again: `x-ratelimit-requests-reset` or
  `x-ratelimit-complexity-reset`, in milliseconds, when its `remaining`
  is 0. Linear's SDK did it in its own rules.
- `.github/workflows/sdk-spec-update.yml`, a reusable workflow, updates
  an SDK's specification with its `gen/update-spec.sh` and opens a pull
  request with what changed, so that the SDKs need not each keep a copy.
- `Webhook_events` writes a module of the events that an API sends to
  webhooks, from OpenAPI 3.1's `webhooks`: a polymorphic variant with a
  case per type of event, and the function that decodes a webhook's
  body into it. An event's type is its schema's `type` constant, as
  OpenAI's are, or else its webhook's name, as Resend's are.
- Pacing can space every request, not only mutations
  (`Pacing.interval`), for an API that limits how many requests it takes
  each second, such as Resend and Discord: `Pacing.per_second 2.` sends
  at most two a second. A client can be given a pacing of its own,
  instead of the API's (`Client.make ~pacing`, `Client.from_env
  ~pacing`). `Pacing.reserve` takes `~mutation`.
- `Openapi_runtime.Standard_webhooks` checks the signatures of webhooks
  signed as the Standard Webhooks specification says, as Svix signs
  them, for Resend, OpenAI and others: the `webhook-*` or `svix-*`
  headers, a `whsec_` secret, a previous secret while a new one replaces
  it, and a delivery refused when it was sent too long before or after
  now. Checked against Svix's test vector, natively and in JavaScript.
- The runners' `Client.foreign` gives a client for a URL outside the
  API, such as a presigned URL where an API asks for a file to be put:
  its requests go to their operation's own URL, without the client's
  credentials, and follow no redirect, so that a redirect cannot send a
  file elsewhere.
- An operation with an `Idempotency-Key` header parameter is safe to
  retry when the caller gives the key: the runners then send it again
  after a failure, as they would a `GET`, and its documentation says so.
  A profile names such headers (`Profile.idempotency_headers`). Resend's
  emails, Cloudflare's, DigitalOcean's and OpenAI's operations that take
  a key gain it.
- A profile's credentials can be a token that goes in the
  `Authorization` header after a scheme other than `Bearer`
  (`Profile.Scheme`), as Discord's `Authorization: Bot <token>`. A value
  that already starts with the scheme is sent as it is.
- Paginated lists whose pages are bare arrays, with the next page's
  cursor in the last item, maybe nested in it, as Discord's: the next
  page of a guild's members starts after the last one's `user.id`.
  `Openapi_runtime.list_page_jsont` takes `~items:""`, and its
  `next_in` leads from the last item with `in_last_item`. A profile's
  `operation_pages` gives the shapes to try for one operation, such as
  Discord's messages, which go backward.
- An error body whose message is at the top level gives its top-level
  `code` too, a string or an integer, as Discord's `{"code": 50035,
  "message": "Invalid Form Body", "errors": {...}}`.
- In a form, a string with OpenAPI 3.1's `contentEncoding: binary` is a
  file part, as one with `format: binary` is. A list of files with
  `"x-openapi-gen-part-name": "indexed"` is sent as parts named
  `files[0]`, `files[1]` and so on, as Discord's uploads are.
- Enumerations written as JSON Schema writes them, a `oneOf` of
  constants with titles, are enums named by their titles, as Discord's
  are, instead of untyped JSON. Constructors are named after
  `x-enum-varnames` when a specification gives it, and an integer enum
  whose values have names is an enum with `to_int` and `of_int`, where
  it used to be an `int`.
- A profile can give the generated `Api`'s part of the `User-Agent`
  (`Profile.user_agent`), for an API that asks for one of its own, as
  Discord does.
- The generator reads specifications in YAML as well as in JSON, from a
  file whose name ends in `.yaml` or `.yml` (`Library.read_spec`), as
  the OpenAPI specification asks: by YAML 1.2's rules, so an unquoted
  `no` or `2024-01-01` stays a string, with anchors, aliases and the
  merge key. Overrides files may be in YAML too. openapi-gen now
  depends on the `yaml` package.
- httpc ([ocaml-sdks/navette](https://github.com/ocaml-sdks/navette)) is
  the native runners' default HTTP client: one pool of connections for
  the program, kept and reused, over HTTP/1.1 or HTTP/2, through the
  proxies of the environment, with TLS from ocaml-tls.
  - `openapi-lwt` and `openapi-async` have a default backend, httpc's,
    which a program that links no other one gets: a native program needs
    only `openapi-lwt` or `openapi-async`. The libcurl and `fetch`
    backends are still there, to link instead. `Openapi_lwt_navette`
    (library `openapi-lwt.navette`) and `Openapi_async_navette` (library
    `openapi-async.navette`) give the client to use, made by the program,
    in place of the one made at the first request with httpc's defaults.
  - `openapi-lwt-cohttp` is gone: httpc, the default, does what it did,
    and keeps connections where it opened one for each request. A
    program that linked it links nothing instead, or `openapi-lwt-curl`.
  - `openapi-eio` is openapi-navette's runner with httpc's Eio driver,
    under its own API, in place of cohttp's HTTP/1.1 codec and a
    connection per request. Its `make` takes a switch, which owns the
    connections, and an httpc configuration; `of_httpc` takes a client
    that the program made. Its requests now ask for compressed
    responses, as with the other runners. When a `download`'s body or a
    `with_stream`'s stalls or its deadline passes, the body is aborted and
    the next read raises, rather than the function being cancelled.
  - The three packages depend on httpc's, which are not on opam yet:
    pin them, as the README says.
  - A program compiled with js_of_ocaml or wasm_of_ocaml that links no
    backend of `openapi-lwt` gets httpc's, which is native only: it stops
    at startup, saying to link `openapi-lwt-js`.
  - TLS is ocaml-tls's, whose Logs source `tls.tracing` shows the
    decrypted records at debug level, credentials and bodies included,
    whatever the operations say of their secrets. httpc keeps that source
    above debug, even after `Logs.set_level (Some Debug)`, unless its
    client's config says `tls_tracing = true`.
  - httpc reads the system's CA certificates at the first https
    connection, so a program that only speaks plain http, to an emulator
    in a container without CA certificates, needs none. It also reads
    the directories of `SSL_CERT_DIR`, as OpenSSL does.
  - The httpc clients that the runners make send plain http to any host,
    as libcurl did, and leave the choice to the new `allow_http` of each
    client (below).
- A client sends plain http only to this machine and its local link
  (`localhost`, loopback and link-local addresses), unless it is made
  with `~allow_http:true` (`Client.make`, `Client.from_env`,
  `Openapi_runner.Config.make`, the new `allow_http` field). Any other
  http URL, the first or a redirect's, fails with a `Transport` error
  before it is sent, so that a base URL written `http://` by mistake does
  not send credentials unencrypted. An emulator or a fake API on another
  host needs `~allow_http:true`. The rule holds for every runner and
  backend, libcurl and `fetch` included.
- A new error, `Not_sent`, says that a request failed without leaving
  the machine, so that the server cannot have acted on it: the
  connection could not be opened, or the attempt's timeout ran out
  before it could, for example. httpc, the native runners' default,
  tells these failures apart, which were `Transport` errors, on every
  runner: openapi-lwt's and openapi-async's httpc backends time each
  attempt with httpc (`Openapi_http.send ?timeout`,
  `Transfer.start ?timeout`, and `times_attempts`, with the runner's own
  timer half a second later as a backstop), as openapi-navette does. A
  streamed upload, which the runners time while it progresses, gives
  `Not_sent` too when it cannot get a connection within the timeout
  (httpc's `start_timeout`). The libcurl and `fetch` backends
  cannot tell, and still give `Transport`. The runners retry such a request whatever its method, as
  before; a program that makes a single attempt can now send it again
  itself. Code that matches every case of `Openapi_runner.error` needs
  one for it.
- A new error, `Unsendable`, says that a request was not sent and cannot
  be, as on a closed client or with an invalid URL: sending it again
  would fail the same way. The runners give it at once, rather than
  retrying for nothing, and a program's own loops can tell it from a
  `Transport` error. httpc tells these failures apart on every runner
  (`Openapi_http.Unsendable`, `Transfer`'s `` `Unsendable ``); the
  libcurl and `fetch` backends give `Transport`. Code that matches every
  case of `Openapi_runner.error` needs one for it.
- Code written once for every runner has more of the runner:
  `Openapi_runner.IO` has `protect f ~finally`, httpc's, which runs
  `finally`, a function that does not wait, after `f`, also when it
  fails or is cancelled, and
  `Openapi_runner.RUNNER` has `with_`, which copies a client with
  another timeout, retry policy, headers, redirect setting or base URL.
  A module of either type made outside openapi-gen, such as a test's
  runner, must add them. The runners' `Client.with_` take `?base_url`
  too.
- openapi-navette, and so openapi-eio, report a redirect's response to
  `on_response` and in a `Response` event, as the other runners do.
- An operation can say that its bodies hold secrets
  (`Openapi_runtime.make ~secret:true`, the new field `secret`): the
  runners' log events then carry neither its request's body nor its
  response's. openapi-oauth2's requests are marked so, since they carry
  the client secret, refresh tokens and assertions, and their responses
  the tokens: a program debugged with a client's `trace` log level, which
  prints bodies, no longer prints its credentials. The errors of its
  `Retry` and `Failure` events keep no body of an error answer either,
  though the error that the call returns does, and an upload's events are
  filtered the same. `Log.without_bodies` does the same for a logger.
- `Openapi_runner.http_request` has a new field, `secret`, which
  `to_http` sets from the operation and redirects keep: a layer that
  sends the request through an operation of its own can mark it the same.
  Code that builds an `http_request` as a record must set it.
- `openapi-gen-guide`, installed with openapi-gen, turns an SDK's guide
  written in Markdown into an odoc page: links to the other guides
  become references to their pages, other relative links URLs of the
  repository, and the code spans it is given references. The SDKs no
  longer need a script of their own. `Markdown_odoc.page` takes the
  last two as `?url` and `?reference`.
- The generator marks an operation as holding secrets when the
  specification, or an override, gives it `"x-openapi-gen-secret": true`.
- The runners' redirect rules, their reading of `Retry-After` and of HTTP
  dates, and their reading of the `Link` header of paged lists are
  navette-kit's (ocaml-sdks/navette), which httpc's sessions follow too:
  openapi-runtime depends on navette-kit. What changes:
  - a redirect from `https` to `http` is no longer followed, but fails
    with a `Redirected` error, since the request and its response would
    go in clear; so does a redirect whose `Location` is empty, or not a
    valid URL: with control characters, spaces, userinfo, or an invalid
    port;
  - across origins, a header whose name contains the name of a credential
    is dropped too;
  - dates in RFC 9110's two obsolete forms are read, and a `rel="next"`
    in the quoted value of another parameter of a `Link` no longer counts;
  - JavaScript and WebAssembly bundles are smaller: the runtime no longer
    uses `Scanf`.
- The runtime's percent-encoding, header checks, server-sent events
  parser and multipart encoding, and the runners' query strings, form bodies and header lookups,
  are navette-kit's too. The encodings and the events are the same, but:
  - a header name must be an HTTP token, and a header value may hold no
    control character but tab: `to_http` and the credentials providers
    refused only CR, LF and NUL in values, and `:`, spaces and control
    characters in names;
  - in server-sent events, an `id` that contains NUL is ignored, and an
    empty `event` field gives an event without a type, as the WHATWG
    specification says;
  - `pct_decode` keeps a string with an invalid escape as it is, rather
    than decoding the escapes around it.
- Logs redact more of a URL: parameters named `secret`, `api-key`,
  `auth`, `jwt`, and OAuth's `code`, `refresh_token` and `id_token`,
  parameters separated by `;`, and those of the fragment, where OAuth's
  implicit flow puts its access token (navette-kit's `Url.redact`).
- A redirect to another origin of a request that has a body is no longer
  followed: it fails with a `Redirected` error. The runners used to send
  the body again to the new origin on a 301, 302, 307 or 308, dropping
  only the credential headers; a body may hold a secret, such as an OAuth
  client secret, that a wrong host name would send to a stranger.
- The runners' reading of rate-limit headers, the rules of their response
  cache, and the redaction of URLs in logs are navette-kit's too. The
  runners now also read the IETF draft's structured `RateLimit` field
  (`RateLimit: "default";r=0;t=30`), taking its most constrained policy,
  and a redacted URL keeps its fragment.
- A generated codec is built when it is first used, not when its module
  is initialised, so that in JavaScript and WebAssembly the codecs that
  a program does not use are left out. A codec is now a `Jsont.rec'`,
  which `Jsont.Object.Case.map` does not take: code that builds a union
  from a generated codec must take the object codec under it.
- The runtime's decodes and encodes, and the runners', run again when
  they meet a codec that another domain or thread is building: lazy
  codecs, such as the generated ones and `Jsont.json`, raise
  `Lazy.Undefined` then. A codec whose build needs itself still raises,
  after a second of processor time.
- The runners' `fold_pages_until` folds over pages as `fold_pages` does,
  but its function returns `` `Continue acc `` to ask for the next page
  or `` `Stop acc `` to end the fold. It is part of `PAGES`, so an SDK
  that checks its functions against `PAGES` needs one too.
- `Retry.graphql_rate_limits` waits after Shopify's `THROTTLED` as long
  as the bucket takes to hold the query's cost again, by the cost that
  the response reports, rather than by the rules' minimum delay.
- The new package openapi-navette is a runner over httpc
  (ocaml-sdks/navette), whose connections are kept, reused and shared,
  over HTTP/1.1 or HTTP/2. It is written once, over httpc's client, and
  runs with each of httpc's drivers, for Eio, Lwt or Async alike:
  `Openapi_navette.Make_driver (Httpc_lwt)` is a runner for Lwt. It
  behaves as the other runners, with the outcomes of openapi-lwt on the
  fault-injection checks, and a request that httpc did not send, or that
  the server refused, is sent again whatever its method.
- `Retry.not_sent` is the verdict on a network error that left the
  request unperformed: it is retried whatever its method. openapi-lwt's
  backends say so by raising `Openapi_http.Not_sent`.
- openapi-async is now a dune virtual library, whose transfer,
  `Transfer`, comes from the backend that the program links, as with
  openapi-lwt. libcurl's moves to the new package openapi-async-curl, so
  that openapi-async no longer depends on libcurl: a program that uses
  openapi-async must now link openapi-async-curl, or another backend.
  Libraries, such as the SDKs, need not change. A transfer may report
  that a request was not sent, which is then retried whatever its
  method, as with openapi-lwt's backends.

## 0.1.0

First release. openapi-gen generates OCaml bindings from an OpenAPI
specification, and runs them with Lwt, Eio or Async, natively or in
JavaScript. It comes from
[cloudflare-ocaml](https://github.com/ocaml-sdks/cloudflare), whose
bindings it generates.

`openapi-eio` and `openapi-async` need OCaml 5.1 or later. The other
packages work with OCaml 4.14 or later. On 4.14, the response cache,
`Openapi_runner.Cache.lru`, must be used from one thread, as the Lwt
runners do.

### The generator: openapi-gen

- OpenAPI 3.0 and 3.1. A module for each group of operations, a function
  for each operation, with labelled arguments, and a record or variant
  for each schema, with a jsont codec and the specification's
  documentation.
- Each schema is generated once, and shared by the groups that use it.
  The library's main module gives access to every group and schema, such
  as `Github_api.Issue`.
- Types: dates and times as Ptime values (a date-time also decodes from
  a Unix time, as GitHub's webhooks send some); `int64`, `uint32` and Stripe's
  Unix times, with a profile's small integers kept `int`s (GitHub's
  `per_page` and issue numbers); tagged and untagged unions; recursive types; enums, with
  the documentation and deprecation of their values.
- Groups of members of which at most one is present, marked
  `x-oneof` (protocol buffers' `oneof`), are one field of a variant type:
  `expiration : expiration option`, with `Expire_time` and `Ttl`.
- Request bodies: JSON, with its own `Content-Type` when it cannot be
  `application/json`; raw bytes, with `?content_type` when their type is
  `application/octet-stream`; forms and multipart forms, whose objects
  are sent in the `deepObject` style when the specification says so, as
  text parts `name[key]` in a multipart form (Stripe's uploads); merge patches
  (RFC 7396), with a constructor, `M.patch`, and the difference of two
  records, `M.patch_of`, which never send read-only members.
- Responses: paginated lists, server-sent events, a union by status
  when an operation answers 2xx statuses with different schemas, and a
  `bool` for a `GET` that answers 204 for yes and 404 for no. A
  profile's list may take its items from the page's one array member,
  whatever its name, and the next page's cursor from an object inside
  the page (`any_items`, `next_in`), as Hetzner's
  `{servers, meta: {pagination: {next_page}}}`.
- An enum that is the type of a parameter of several operations is
  named after the parameter (`Direction`), not after the first
  operation (`List_for_org_direction`).
- A JSON response's other media types get a function each, which asks
  for one with `Accept`: GitHub's `get_commit_diff`, `get_commit_patch`
  and `get_commit_sha`, Cloudflare's CSV and NDJSON.
- A path parameter with a default, such as Gmail's `userId`, whose
  default is `me`, is an optional argument.
- A profile can choose how path parameters are encoded
  (`Profile.path_encoder`), such as with `Openapi_runtime.path_strict`,
  which keeps only the unreserved characters and slashes, as Firestore's
  document names need.
- A profile can give headers that an operation always sends
  (`Profile.operation_headers`), before the values of a header parameter
  of the same name, such as the `anthropic-beta` features that
  Anthropic's operations require.
- `make` sets a required member that has only one possible value (a
  `const`, or an `enum` of one value), and takes a required member with
  a `default` as an optional argument, which decodes from its absence
  too. An optional member that may be `null` is given to `make` as its
  value (`?note:string`); `null` is sent through a record update,
  `{ (make ...) with note = Some None }`.
- Equal schemas defined inline in several places share a module named
  after the shortest of their places, not after the first that the
  generator met.
- A header parameter that takes a list sends one comma-separated header,
  as OpenAPI's `simple` style says, not one header per value.
- A generated `Api` module: the base URL, credentials from environment
  variables, and the client headers, retry rules, pacing and default
  timeout that the profile gives. The runners' clients take their
  timeout from it unless they set one: 60 s by default.
- **Profiles** say what a specification does not: `default` and
  `stripe`, which has Stripe's key variable (`STRIPE_API_KEY`), its v2
  lists, its retries and its timeout. **Overrides** correct a
  specification without editing it.
- The generator is also a library, `Openapi_gen`, for other front ends:
  they can generate a whole library as the command does with a profile
  of their own, with schemas that no operation uses, such as the
  payloads of webhooks, add responses of their own, use schemas defined
  elsewhere, and write the documentation of a group's module.
  `Library.generate` tells the module of each component schema it
  generates (`schema_module`), whether an operation uses it or another
  schema does.
- `openapi-gen-diff` compares two trees of generated modules: the
  modules, values and types removed or added between two versions of a
  specification.
- Generated and compiled: all 3,687 of Cloudflare's operations, all 1,288
  of GitHub's, and Stripe's and Anthropic's specifications.

### The runtime: openapi-runtime

- `Openapi_runtime` is what generated code uses: operations, codecs for
  unions, dates and integers, pages (by cursor, page number, `Link`
  header, or the URL of the next page, as Stripe's v2 lists), server-sent
  events and merge patches, and SHA-256 and HMAC-SHA256 in OCaml, which
  work the same in JavaScript and WebAssembly, for webhooks' signatures
  (`Openapi_runtime.Sha256`). Path parameters `.` and
  `..` are rejected.
- `Openapi_runner`, library `openapi-runtime.runner`, is what the runners
  share, so that they all behave the same:
  - **Errors** with the API's error code and parameter, read from the
    usual forms of error bodies, Shopify's `errors`, a string or an object
    of messages, among them.
    A rate limit is its own error, with when the limit resets and the
    request ids.
  - **Pages** are followed by `follow_page`, which the runners' loops
    share: a server that gives back a cursor it was sent, or that of an
    earlier page, is an error, `Page_cycle`, with the parameter and the
    value that repeated, rather than a loop that never ends. A loop of an
    SDK's own checks its requests with `page_sent`.
  - **Retries.** Rate limits are retried after `Retry-After` or the reset
    time, from `x-ratelimit-reset` or, as the IETF draft names it,
    `RateLimit-Reset`; GitHub's rules also recognise its 403s and
    secondary limits, `Retry.should_retry_header` lets a header decide,
    as Stripe's `Stripe-Should-Retry`, `Retry.retry_error_codes` retries
    the errors whose code says to, as Hetzner's `conflict`,
    and `Retry.graphql_rate_limits` the rate limits that GraphQL servers
    report in a 200.
    Timeouts, 5xx and transport errors are retried when the request is
    idempotent: by its method, because the call or the operation says
    so, because it has an idempotency key, or because the API retries
    every method.
  - **Redirects**, followed by every backend in the same way. Credentials
    are only sent to the same origin. A redirect that is not followed
    fails with a `Redirected` error, which gives its `Location`.
  - **Pacing**: how many requests and mutations are in flight, and the
    interval between mutations. A mutation is a request with any method
    but `GET`, `HEAD` and `OPTIONS`, unless its operation says otherwise
    (`~mutation:false`), as a GraphQL query does.
  - **Conditional requests**, with an LRU cache of responses with an
    `ETag` or `Last-Modified`.
  - **Logs**, with secrets removed from URLs. Request and response
    events carry their bodies, which only the `trace` level prints, cut
    at 4 KB: they may hold secrets, so it is for debugging only.
  - `Env_api`, an API configured by environment variables: the token,
    `NAME_BASE_URL` and `NAME_LOG`.

### The runners

- `openapi-lwt`, with three backends: `openapi-lwt-curl` and
  `openapi-lwt-cohttp`, natively, and `openapi-lwt-js`, with `fetch`, for
  js_of_ocaml and wasm_of_ocaml. `openapi-eio`, natively. `openapi-async`,
  with libcurl.
- `run`, `fold_pages`, `all`, `items`, `download`, `upload` and
  `exchange`, with streamed request and response bodies. Each takes a
  client first, then the operation, and the client holds the settings
  of the call. `items` gives the items of a paginated list
  as they are needed: an `Lwt_seq`, a `Seq` with Eio, a pipe with Async.
- A retry policy can give a call a time budget, `max_elapsed`: no retry
  starts once it has passed, and each attempt's timeout is cut to the
  time left. `poll` gives each request the time left before its
  deadline.
- `poll` waits for a job, such as a batch of messages: it sends a request
  until a function of its answer says that the job is done, with growing
  delays (`Openapi_runner.Poll`) and an optional deadline, after which it
  fails with `Poll_timeout`, as it does when a request gets no response
  once the deadline has passed. It can start from an answer in hand
  (`~first`), such as the job that the request that started it returned,
  and a request's timeout, cut to the time left, has a floor that can be
  lowered (`~min_timeout`) for requests that wait themselves. No retry
  starts once the deadline has passed. The loop is
  `Openapi_runner.Poll.Make`, for any monad, which takes a function that
  sends one request: an SDK that sends its requests itself polls with
  it, with `?no_response` to say which of its exceptions mean that no
  response came, so that they end a poll past its deadline with
  `Poll_timeout`. `poll` is part of `CALLS`.
- `stream_with` reads a response as it comes, with a decoder
  (`Openapi_runner.Stream`) that cuts the body into items, given to
  `~on_item` as they come, and builds a result from them: server-sent
  events, typed with a codec and ended by a stop marker such as OpenAI's
  `[DONE]` (`Stream.sse_json`), or JSON Lines (`Stream.json_lines`), or
  an SDK's own decoder, such as one that rebuilds a message from its
  pieces. With `~whole`, a response that is not `text/event-stream` is
  decoded at once instead. `stream_with` is part of `CALLS`.
  An event or a line longer than `~max_size` (16 MiB) fails, with the
  program's own exception if it gives `~too_long`, and when one fails,
  the items before it are given first. With `~partial:`Fail`, a body
  that ends in the middle of an event fails; `Stream.sse`'s
  `~unterminated` takes that event otherwise, such as to say that the
  body was cut.
  Retries apply until the first item: within each attempt, the body is
  read until the decoder gives one, and a failure before it, such as an
  error event, can be retried.
  Their timeout bounds each wait for the body: the time a reader takes
  between two items does not count.
- `with_stream` reads a stream's items as they are wanted, rather than
  giving them as they come: `f` gets a reader whose `next ()` gives the
  next item, and the connection is closed once `f` is done, read to the
  end or not. It is part of `CALLS`. Its
  `timeout`, as `stream_with`'s, bounds the waits for the body, not the
  time that the reader takes between two items; with
  `~count_pauses:true`, that time counts too, as in `download`.
- `Openapi_runner.Stream_reader`, a functor over `IO`, is how the
  runners read a stream: up to the first item within the attempt, then
  item by item. An SDK's own runner can use it too, with
  `Stream_reader.with_retries`, which retries until the first item, and
  `Openapi_runner.Retry_loop` retries any attempt with a `Retry.t`
  policy and a function that classifies its exceptions; with
  `~progress`, a failure that made progress, such as part of a download,
  restarts the count and the budget. `Retry.decide_within` is how the
  runners decide.
- For code that drives its own retries without a clock, such as
  Google's resumable uploads: `Retry.failure` and `Retry.decode` take
  `?now`, and without it leave out the times that need it, and
  `Retry.retryable` says whether the API's rules retry a status.
- A client's `verdict` (`Client.with_ ~verdict`) changes how its
  failures are retried: it gets the error and the API's verdict, and
  gives the verdict to apply, such as to retry a `503` of a `POST` that
  did nothing, or never to retry a timeout.
- `Openapi_runtime.with_idempotent` says whether an operation's request
  may be sent again after a failure that may have been performed, such
  as a search sent with `POST`.
- `download` and `stream_with` take a `~deadline`, a time limit for the
  whole call: its retries, the wait for the response, and the body. Once
  it passes, the connection is closed, no more items are given, and the
  call fails with a new error, `Deadline`, which tells a call that took
  too long from one whose connection broke.
- Clients, `Client.make`, hold the settings, credentials, pacing and
  response cache of their requests, and headers to send with each.
  `Client.with_auth` gives the same client other credentials, for tokens
  that expire, and `Client.with_base_url` another base URL, or none, for
  URLs that a server gives. `Client.headers` gives a client's headers.
- `Client.with_` copies a client with other settings for its calls: a
  timeout, a retry policy, headers, whether to follow redirects and send
  credentials, and functions called on each response and before each
  retry, which add to the client's own. The copy shares the client's
  pacing, cache and credentials provider:
  `run (Client.with_ ~timeout:600. client) op`.
- The signatures `CALLS` and `PAGES` state the calling convention that
  SDKs share, so that an SDK with a client of its own can check that its
  functions follow it.
- Names keep an acronym followed by a plural `s` or a version `v` in one
  word: `IPv4Range`, `externalIPs`, `TLSv1.2` and `TLSvQUIC` give
  `ipv4_range`, `external_ips`, `tlsv1_2` and `tlsv_quic`, not
  `i_pv4_range`, `external_i_ps`, `tl_sv1_2` and `tl_sv_quic`. `DDoS`
  gives `ddos`, not `d_do_s`.
- Error messages are plain text: those of failed encodings, raised as
  `Invalid_argument`, now go through `json_error`, on one line with the
  path to the value, and never carry the ANSI escapes that jsont adds in
  a terminal. `Openapi_runtime.plain` removes them from other messages.
- A client's **credentials provider**, `Client.make ~credentials`, gives
  the headers to send before each attempt, so that a retry after a long
  wait gets a valid token. After a 401, the client asks it again with the
  rejected headers, and sends the request once more, without a retry
  delay, whatever its method; a streamed upload is not sent again, and
  neither is a request whose provider gives the rejected headers back. A
  call with `~credentials:false` sends no credentials, for signed URLs.
- The libcurl backends and `fetch` ask for compressed responses when
  the runner decodes the result. With libcurl, cohttp and Eio, `download`
  and `exchange` hand over the body as the server sent it, so that its
  checksums and ranges hold.
- Every runner gives the same outcomes and error messages against a
  server that injects faults, `checks/robust`, in CI.
- The libcurl backends reuse connections, share HTTP/2 connections, and
  pause a response body that is not read. They only allow HTTP and HTTPS.
- The cohttp backends, `openapi-lwt-cohttp` and `openapi-eio`, log
  nothing through Logs, and treat a body cut short as an error.
- The `tls` library's Logs source `tls.tracing`, which logs decrypted TLS
  records, credentials included, at debug level, stays above debug with
  httpc unless a program asks for it: see [Logs](doc/runners.md#logs).

### User tokens: openapi-oauth2

- Access tokens that act for a user, with OAuth 2.0, for the clients of
  every runner: the device flow (RFC 8628), which sends the client
  secret if there is one, and polls on, at half the pace, after a
  network error or a 5xx, the web flow with PKCE
  (RFC 7636), and `Make.credentials`, a credentials provider that
  refreshes tokens that expire, one refresh at a time, and hands each
  new token to the program to save. A refresh goes on when the request
  that started it is cancelled (the lock's `protect`), so that a new
  refresh token is not lost. A server's error is `Refused`
  whether it comes with a 400 or 401, as the RFC says, with a 200, as
  GitHub's does, or as the error object of Google's IAM Credentials
  and STS. It carries the
  status and the endpoint's URL, and its text, which a redirect can
  forge, is printable ASCII, cut. A refresh is retried only with
  `~retry:true`, for servers that keep their refresh tokens, such as
  Google's, and keeps the token's scopes when the answer gives none. An
  answer may write a member as `null`, and its scopes as an array; a
  token whose `expires_in` is negative or not a number is refused, since
  it expired before it came, and another duration that is not finite,
  or negative, counts as missing. The scopes that the redirect grants are kept
  (`code_scope`). `Failed` names the endpoint too. `Make`'s result has
  a name, `S`, for the interfaces of the SDKs' runners. The client's
  secret and authorization endpoint have accessors. An endpoint in
  plain `http` must be on this machine, as a test server is, so that
  the secret and the tokens never travel in clear. The clock of the
  flows is the client's, given once (`client ?now`), not each call's. `start` refuses a
  parameter given twice and a scope that is empty or has a space.
  PKCE's SHA-256 is openapi-runtime's, in OCaml, so that the library
  needs no C and no choice of digestif's implementation, in JavaScript
  and WebAssembly as natively.
- The credentials providers keep sending a token that is still valid
  when its renewal fails, and try again after a cooldown (`?cooldown`,
  30 seconds), as they do for a new token that already expires within
  the margin, as a metadata server's may. A renewal fails too when it
  raises, or gives a token that has already expired by the client's
  clock, which never replaces a valid one. A renewal that fails with no
  token to send fails the requests that waited for it too, rather than
  each trying again. The providers are made of `Make.Cache`, a token
  cache that a program can use with its own error type and clock: its
  current token (`token`, `current`), `invalidate` for a token that the
  server refused, and a credentials provider that matches a refused
  request on the token's own headers only. Code that wants the cache
  alone makes it with `Openapi_oauth2.Cache`, from the promises and a
  lock, without a runner, and `Openapi_oauth2.time_of_seconds` converts a
  clock or an expiry in seconds since the epoch. The providers take `?error`,
  the exception of a renewal's failure. Each runner has a lock for
  `Make`: `Openapi_lwt.Lock`, whose cancelled requests return at once
  while the renewal goes on, `Openapi_eio.Lock` and
  `Openapi_async.Lock`. `Make.revoke` revokes a token (RFC 7009) at the
  client's `revocation_endpoint`. `Make` takes any runner with
  promises and `run` (`Openapi_oauth2.RUNNER`), which every
  `Openapi_runner.RUNNER` is.
- `Openapi_oauth2.Id_token` reads the claims of an ID token (who the user
  is: `sub`, `email`, ...) without checking its signature, and checks its
  issuer (one of a list: Google writes its own two ways), audience,
  authorized party (`azp`), expiry and nonce: enough for a token received from
  the token endpoint itself, as OpenID Connect allows, and its
  documentation says why nothing else.
- `Make.jwt_bearer`: a token for a JWT that the program signed with its
  own key (RFC 7523), as Google's service accounts get theirs, from a
  token endpoint: no client, since the request carries no client id nor
  secret. It is retried by default.
  `Make.jwt_credentials`, its credentials provider, gets a token when a
  request first needs one and a new one when it is due, each time with
  a new JWT that a function of the program's signs.
- `Make.client_credentials`: a token for the application itself, from
  its client ID and secret (RFC 6749, 4.4), as Shopify's apps get
  theirs; retried by default. `Make.grant_credentials` is the
  credentials provider of any grant that gives a new token rather than
  a refresh token: it asks for one when a request first needs it, again
  before it expires or once it is rejected. The providers take
  `?headers`, the headers that carry a token, for APIs that want
  another than `Authorization: Bearer`, such as Shopify's
  `X-Shopify-Access-Token`.
- `Jwt` writes JWTs signed by any function (a key service, or
  `openapi-jwt`), and reads a JWT's claims or expiry without checking its
  signature. In JavaScript and WebAssembly too. `Jwt.input` and
  `Jwt.signed` write one in two steps, around a signer that must be
  waited for.
- `openapi-jwt`, a package of its own so that `openapi-oauth2` needs no
  C, signs with RS256: RSA keys in PEM (PKCS#8 or PKCS#1) of 2048 bits
  at least, as RFC 7518 requires, and the RSA
  computation masked with the system's entropy, without setting up
  mirage-crypto's default generator. Its signatures match OpenSSL's.
- `openapi-jwt-webcrypto` does the same for js_of_ocaml and
  wasm_of_ocaml (6.5.0 or later), with WebCrypto, as Lwt promises: the
  same keys, refusals and signatures. A PKCS#1 key, as GitHub gives an
  App's, is wrapped in PKCS#8 for WebCrypto, which reads only that.
- `openapi-oauth2-loopback`, a package of its own so that
  `openapi-oauth2` needs no C, receives the web flow's redirect on
  `127.0.0.1`, opens the browser, at the allowed URLs only if asked,
  and saves tokens to files that only their owner can read. It ignores
  requests without the authorization's `state`, so that a web page
  cannot end the sign-in, and a fixed port can be listened on again as
  soon as a sign-in ends. A browser that goes away while it answers
  does not kill the program with `SIGPIPE`, on macOS too, which raises
  it for the whole process. It is adapted from gcloud's consent
  listener.
- [User tokens with OAuth](doc/oauth2.md) shows each flow.
