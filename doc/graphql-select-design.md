# GitHub GraphQL SDK for OCaml: design

Dec 2, 2026 · @Jérôme

## Summary

The SDK exposes GitHub's GraphQL API through combinators generated from its schema, with no PPX in the first version. A query is an ordinary OCaml value: a syntax tree and a decoder. So the SDK can merge independent queries into one request, as [Haxl](https://github.com/facebook/Haxl), Facebook's Haskell library, batches data fetches.

The design has four layers:

1. **Selections**: an applicative over the fields of one GraphQL type, generated from the schema, with no side effects.
2. **Queries**: complete operations, also applicative, so `and+` at the root is guaranteed to be a single request.
3. **Executor**: runs queries in rounds, batching independent fetches, lookups by ID and the requests for further pages. An effect handler lets users write direct-style code, over any of the runners: Lwt, Eio, Async or fetch.
4. **Optional front-end**: literal `.graphql` files compiled to layer 1 by a dune rule. Deferred until there is demand.

Layers 1 and 2 depend neither on effects nor on any I/O library, so the SDK stays usable from Eio, Lwt and js\_of\_ocaml. Their code is the `graphql-select` package, module `Graphql_select`, which depends only on jsont and ptime. Requests go through the `graphql-select-openapi` package, module `Graphql_select_openapi`, on openapi-gen's runtime, which the REST bindings use too. So authentication, retries, rate limits, pacing, logging and the runners are shared, not rewritten.

## Goals and non-goals

Goals:

- **Type safety by construction.** A query that type-checks is a valid GraphQL document for the schema it was generated from.
- **Composability.** Reusable pieces of selection are ordinary OCaml values, with no separate fragment mechanism.
- **One request when one is possible.** Independent queries merge automatically; dependent ones cost one request per round, never N+1.
- **Good tooling.** Merlin completion, type errors and deprecation warnings apply to query code.
- **I/O independence.** The core does not depend on a concurrency library.

Non-goals:

- **Static query text.** Persisted queries and allowlisting are not supported, and GitHub does not need them.
- **Subscriptions, `@defer` and `@stream`.** GitHub does not offer them. Adding them would not change the selection types.
- **A normalised client cache**, as Apollo's, which stores each object once by its ID. The executor only removes duplicate fetches within a run.
- **The REST API.** It is covered by the OpenAPI-generated bindings and shares only the HTTP and authentication layer.

## Architecture

The runtime core has no side effects and no I/O dependency. Each layer depends only on the ones beneath it. Beneath them all is the transport: `Graphql_select_openapi.op` turns a document, its variables and a decoder for `data` into an ordinary `Openapi_runtime` operation, which any runner sends. The transport already decodes `data` together with `errors`, with their paths and locations. `Graphql_select_openapi.classify` recognises the rate limits that GitHub reports in a 200: an error of type `RATE_LIMITED`, or `x-ratelimit-remaining: 0`. `fold_connection` follows a connection's pages by cursor.

```
 Executor (effects handler)     Generated GitHub modules     .graphql front-end
            │                             │                    (optional)
            ▼                             ▼                         │
   Queries (Query.t, Mutation.t) ──▶ Selections (Selection.t) ◀─────┘
            │                       graphql-select: printer, decoder, scalars
            ▼
   Transport: graphql-select-openapi ──▶ openapi-runtime runners (Lwt, Eio, Async, fetch)
```

Arrows run from a layer to the one it depends on. The optional `.graphql` front-end would sit beside the generated combinators and target the same `Selection.t`.

## Selection DSL

A selection describes which fields to fetch from one GraphQL type and how to decode them. It is an applicative, indexed by a phantom type naming the GraphQL type it applies to.

```ocaml
type ('a, 'k) Selection.t
(* fetches and decodes an ['a] from an object of GraphQL type ['k] *)

val pure : 'a -> ('a, 'k) t
val map  : ('a -> 'b) -> ('a, 'k) t -> ('b, 'k) t
val both : ('a, 'k) t -> ('b, 'k) t -> ('a * 'b, 'k) t
val ( let+ ) : ('a, 'k) t -> ('a -> 'b) -> ('b, 'k) t
val ( and+ ) : ('a, 'k) t -> ('b, 'k) t -> ('a * 'b, 'k) t
```

### Generated combinators

The generator emits one module per GraphQL type and one value per field. Scalar fields are selections. Object fields take a child selection. Required arguments are labelled and optional ones are optional.

```ocaml
module Repository : sig
  val name : (string, repository) Selection.t
  val stargazer_count : (int64, repository) Selection.t
  val issues :
    ?first:int -> ?after:string -> ?states:issue_state list ->
    ('a, issue_connection) Selection.t -> ('a, repository) Selection.t
end
```

### Nesting

Nesting is composition of selections, not bind. The child selection is the same for every element and is known before any data arrives, so a nested query is one request.

```ocaml
let issue_info =
  let+ number = Issue.number
  and+ title  = Issue.title
  and+ labels = Issue.labels ~first:10 (Connection.nodes Label.name) in
  { number; title; labels }

let q =
  Query.repository ~owner:"ocaml" ~name:"dune"
    (Repository.issues ~first:50 ~states:[`OPEN] (Connection.nodes issue_info))
(* : issue_info list option Query.t *)
```

Because selections are OCaml values, a selection that recurses to a computed depth (a Git tree three levels deep, say) is an ordinary recursive function.

### Interfaces and unions

- **Interface fields** are duplicated into each implementing type's module, so `Issue.id` and `Repository.id` both exist.
- **Type conditions** are `on_<type>` combinators returning an option: `Node.on_issue : ('a, issue) t -> ('a option, node) t`.
- **Exhaustive matching** on a union uses a generated `cases` combinator with one labelled argument per member and a mandatory `~other` branch, because the server can add members.
- **`__typename`** is selected implicitly wherever a type condition is used.

### Nullability

Nullable fields decode to `option`, and most GitHub fields are nullable. `Selection.required : ('a option, 'k) t -> ('a, 'k) t` turns a null into a decoding error carrying the field's path.

### Arguments and inputs

- **Enums** are polymorphic variants with an `` `Unknown of string `` case in both directions. On output it absorbs values added server-side. On input it lets callers pass a value GitHub added before the SDK was regenerated.
- **Integers.** GraphQL's `Int` is 32 bits, more than `int` holds under wasm\_of\_ocaml (31 bits), and GitHub's identifiers outgrew it (`databaseId` has a `fullDatabaseId : BigInt` successor). As in the REST bindings' `github` profile, `Int` and `BigInt` decode to `int64` (`BigInt` comes as a string). Arguments that are small by nature (`first`, `last`) stay `int`.
- **Dates.** `DateTime` is `Ptime.t` and `Date` is `Ptime.date`, as in the REST bindings. `Graphql_select.Scalar` has the codecs.
- **Other custom scalars**, such as `URI`, `GitObjectID` and `HTML`, are abstract types with string conversions.
- **`@oneOf` input objects** (standard GraphQL, used by Shopify) are a variant (`` [ `A of ... | `B of ... ] ``), not a `make` with optional fields where passing two fails at runtime.
- **Input objects** are built by generated `make` functions with plain optional arguments (`?field:'a`), where omitting an argument means the field is absent.
- **Explicit null.** Each nullable field of an input object also gets a `clear_<field> : t -> t` function that sets it to null, for mutations that use null to erase a value: `Update_issue_input.(make ~id ~title () |> clear_milestone_id)`. Per-field functions complete well under Merlin and can carry `[@@ocaml.deprecated]` individually. The generator needs no heuristic about which inputs are updates.
- **Null on field arguments is not supported.** GraphQL lets a nullable argument with a non-null default distinguish omission (use the default) from explicit null. GitHub's schema rarely if ever relies on this, so explicit null is limited to input objects.
- **IDs** carry a phantom type on output (`issue Id.t`). Inputs accept any `_ Id.t`, since GitHub's schema types them all as `ID`. Schemas with typed ID scalars (GitLab's `IssueID`, `ProjectID`) need no special case: custom scalars are abstract types, which gives stronger input safety still.

## Query runtime

A selection is a pair of a syntax tree of fields and a decoder. The runtime prints the tree as a GraphQL document, and passes each part of the response to its decoder. This layer is not specific to GitHub.

```ocaml
type 'a Query.t    = ('a, Types.query) Selection.t
type 'a Mutation.t = ('a, Types.mutation) Selection.t

val Query.request : 'a Query.t -> Request.t   (* document text and variables *)
val Query.decode  : 'a Query.t -> Response.t -> ('a, Error.t) result
```

Both roots are plain selections, so one `let+`/`and+` syntax serves nested selections and root composition. The phantom type keeps a mutation from being passed to a query runner. Combining two queries with `and+` gives one query, and so one request.

### Printing

- **Ordered fields.** A selection set is an ordered list of fields. The printer merges fields; the data structure does not.
- **Field merging.** Inside a query, two occurrences of the same field with equal arguments are merged, and their child selections are merged recursively. Merging is disabled at the mutation root.
- **Same response shape.** GraphQL also requires fields sharing a response key to have the same type, even in fragments on different types (the spec's *FieldsInSetCanMerge*, *SameResponseShape*): `... on Issue { state }` next to `... on PullRequest { state }` is invalid, since `IssueState` and `PullRequestState` differ, and so is `String` next to `String!`. Fields under one response key whose types differ get distinct aliases, whatever their arguments. An object field under different type conditions also gets one alias per condition, even with the same type: under a shared key each fragment would fetch the others' sub-selections. Identical scalar fields may still share a key.
- **Auto-aliasing.** Occurrences that cannot merge (other arguments, or another type) get sequential aliases (`issues_1`, `issues_2`), scoped to their selection set and assigned in order of appearance. Aliases do not depend on argument values, except through merging: two occurrences merge when their arguments are equal, so the document depends on which arguments are equal, not on the values themselves.
- **Variable hoisting.** Every argument value becomes a variable, typed from the schema. Users never write variables, nothing needs escaping, and the document text depends only on the shape of the query.
- **Empty selections.** `pure x` on an object would print `{ }`, which is invalid. The printer inserts `__typename`.
- **No named fragments** in the first version. Repeated sub-selections are printed inline.
- **Compact printing.** An option prints the document without indentation or line breaks. GitLab caps query text at 10,000 characters, so heavy batching there needs it. Moving repeated selections into named fragments may follow.

### Decoding and errors

- **Partial failure.** A GraphQL response can carry both `data` and `errors`, and each error has a path.
- **Error-induced nulls.** When a non-null field fails, GraphQL nulls the nearest nullable ancestor but reports the error at the failing leaf. A decoder that reads null at a path therefore looks for any error whose path extends that path, and reports that error, not `None`.
- **Error ownership.** Each error goes to the sub-selection that its full path names, not only to the root response key. Paths name response keys, aliases included, so each decoder knows the response key the printer gave its field, not only the field's name.
- **Request-level errors.** Some errors fail the whole document rather than a path: a parse or validation error, `MAX_NODE_LIMIT_EXCEEDED`, a timeout (502 or 504 after 10 seconds). See Batching rules for how the executor keeps them from failing unrelated fetches.
- **Coupling inside a query.** A single `Query.t` has one result, so an error under a merged field fails that query as a whole. Independent fetches are isolated by the executor (see Batching rules).
- **Error kinds.** Servers put machine-readable codes in different places: GitHub in a non-standard top-level `type` (`NOT_FOUND`, `RATE_LIMITED`), Linear, Shopify and most Apollo-compliant servers in `extensions.code`, as the GraphQL specification suggests. The core keeps errors generic (message, path, locations, the raw `extensions`) with a `code` accessor reading `extensions.code`, then `type`. Turning codes into a variant (`` `Not_found ``, `` `Rate_limited ``…, with `` `Unknown ``) is the generated SDK's, not the core's. `Error.t` is a polymorphic variant (`` `Rejected ``, `` `Field ``, `` `Null ``, `` `Decode ``) that transports extend (`` `Failed `` in `Graphql_select_openapi.failure`).

## Executor

The executor sends queries in rounds: everything that is independent goes out as one request, and a fetch that depends on earlier results waits for the next round, as in Haxl.

### What effects can and cannot do

Effects let fetches that depend on each other be written in direct style, as a monad would. They cannot tell which fetches are independent, so the code must say so.

- **Inside a query**, effects do not help. A handler cannot inspect a continuation to learn which fields it will ask for. Selections stay an applicative without effects.
- **Sequential fetches do not batch.** `let a = fetch q1 in let b = fetch q2 in ...` is two rounds. OCaml has no equivalent of Haskell's `ApplicativeDo`.
- **Fibres do batch.** Fetches performed by sibling fibres in the same round are merged.

### API

The handler is a functor over a runner, an `Openapi_runner.RUNNER`. Between rounds, it only sends a batch and waits for the replies, which any runner can do, so it returns the runner's `'a io`. With Eio that is `'a` itself. With Lwt it is `'a Lwt.t`, and the fibres still run in direct style inside the handler.

```ocaml
val Github.run : Client.t -> (unit -> 'a) -> 'a io

val fetch      : 'a Query.t -> 'a                           (* performs an effect *)
val fetch_node : 'k Id.t -> ('a, 'k) Selection.t -> 'a
val pair       : (unit -> 'a) -> (unit -> 'b) -> 'a * 'b
val map_p      : ('a -> 'b) -> 'a list -> 'b list
```

The round logic is a state machine without side effects: it collects the pending requests, merges and splits them into documents, then hands each response back to its owner. `Github.run` is a thin effects handler over that machine with its own small scheduler. It runs fibres until none is runnable, steps the machine, sends the requests, then resumes each fibre with its result or error.

Batching happens only inside `Github.run`, through `pair` and `map_p`. There is no yield or debounce heuristic, so batching is deterministic in tests and a single query sees no added latency.

```ocaml
Github.run client @@ fun () ->
let issues = fetch q in                       (* round 1 *)
let bugs = List.filter is_bug issues in
map_p (fun i -> fetch_node i.id comments) bugs   (* round 2: one request *)
```

### Batching rules

- **Fault isolation.** Fetches from different fibres share one document but are never field-merged: each fetch's root fields get their own aliases. Otherwise a failing non-null field in one fibre's selection could null a shared ancestor and poison another fibre's valid result. The cost is a slightly larger document.
- **Lookups by ID.** `fetch_node` calls are grouped by the syntax tree of their selection, which is plain data and can be hashed. Decoders are not compared. Each group becomes one aliased `nodes(ids:)` field, and all groups travel in the same request.
- **Deduplication within a group only.** Duplicate IDs are removed inside a group. The same ID looked up with two different selections appears once in each group, which keeps the two callers isolated.
- **No cross-selection merging.** Groups are not folded into a single `nodes` field with type-conditioned fragments. Nodes of the same type would then receive every group's fields, which over-fetches and reintroduces fault coupling.
- **Splitting.** Three ceilings apply: GitHub's node limit, estimated from the `first` and `last` arguments; a configurable chunk size for `nodes(ids:)`; and a configurable complexity ceiling well below the node limit, because large queries can time out with a 502 long before reaching it. The resulting requests are sent one after another, since GitHub's secondary rate limits discourage concurrency.
- **Request-level failures.** When a batched request fails as a whole (a validation error, the node limit, a timeout), the executor splits it and sends the parts again, down to single fetches, before reporting an error to any fibre: one fetch's oversized or invalid query must not fail the others. A request-level error on a single fetch is that fetch's error.
- **Cost.** `rateLimit(dryRun: true)` returns a query's cost without running it. Milestone 4 checks the splitter's estimates against it.
- **Rate limits.** The executor configuration accepts an extra root selection to add to every request. The GitHub client uses it to select `rateLimit` and track the remaining budget. The generic runtime adds nothing, so other schemas are unaffected.

### Pagination

A connection selected through a paging combinator decodes to a page that carries the query for its successor:

```ocaml
type 'a Page.t = { items : 'a list; next : 'a Page.t Query.t option }

val Page.drain : 'a Page.t -> 'a list   (* fetches the remaining pages *)
```

For a top-level connection, `next` repeats the query with a new cursor. For a nested connection, the follow-up is a `node(id: parent)` query that selects only that connection. This has three consequences:

- **Paging lives on the parent field.** A connection's own selection cannot see its parent's ID. The generator therefore emits a paged variant of each connection field, such as `Repository.issues_paged`, which implicitly selects the parent's `id`.
- **Node guard.** The paged variant is generated only when the parent type implements `Node`. Other parents keep the plain connection field with manual cursors.
- **Vanishing parents.** If the parent no longer exists when a follow-up runs, `node` returns null. `drain` reports this as an error and does not silently truncate the list.

Draining many parents under `map_p` costs one request per page depth, not one per parent.

### Mutations

GraphQL runs mutation root fields serially, in document order. `Mutation.t` preserves that order, because root fields are kept as an ordered list. The printer never merges fields at the mutation root: the same mutation called twice with identical arguments prints as two aliased fields. The executor sends a mutation on its own and never combines it with other fetches, deduplicates it or retries it.

### Retries

Retries are the runtime's, not the executor's: the REST bindings' rules for GitHub (`Retry.github_rules`, with `Graphql_select_openapi.classify` for rate limits reported in a 200). Queries are marked idempotent, so they are retried with capped exponential backoff and jitter on transient network errors, on HTTP 502, 503 and 504, and on rate-limit responses, where the wait honours `Retry-After`, `x-ratelimit-reset` or GitHub's one-minute minimum for secondary limits. Mutations are not idempotent: they are retried only when the server says it did not run them (a rate limit), never after a timeout or a lost connection. Pacing (at most one mutation per second, a cap on concurrent requests) is the runtime's too.

### Without the handler

`Client.run : Client.t -> 'a Query.t -> ('a, Error.t) result io` sends a single query and needs no handler: it is `Graphql_select_openapi.Query.op` sent by the runner. It still gets root merging through `and+`.

js\_of\_ocaml and wasm\_of\_ocaml both support effects, and the handler works over Lwt, so Lwt and fetch users get `map_p` and `Page.drain` through the handler. A monadic `Batch.t` over the same state machine is only needed for OCaml 4, if it is to be supported.

## Code generation

The generator reads the GraphQL schema that GitHub publishes and emits plain OCaml modules. Nothing in it is specific to GitHub, so it also works for GitHub Enterprise Server schemas and for other GraphQL APIs.

### Module layout

- **`Types`**: type definitions only. It holds the phantom types for every object, interface and union, the enum variant types, the scalar types and the abstract input-object types, with no runtime values. Field combinators mention other types only as phantom parameters, so this one module removes the need for recursive modules without adding anything to link.
- **One module per type**: `Repository`, `Issue`, `Pull_request` and so on, each a separate compilation unit. Input objects and enums get their own units too, holding the `make` functions and conversions, so unused builders are not linked.
- **`Query` and `Mutation`**: the root types.

### Size

GitHub's schema is large, and the generated library will be too. With one compilation unit per type, a program links only the modules it references, so the cost falls on installation, not on each user build. Milestone 2 measures build time and binary size, natively and with js\_of\_ocaml and wasm\_of\_ocaml: Stripe's REST bindings showed that the cost of a large generated library is mostly compile time. The fallback is a generator mode that emits only a requested subset of types.

### Where it lives

The selection runtime is the `graphql-select` package. It is in the openapi-gen repository but independent of OpenAPI; its transport is the `graphql-select-openapi` package. The generator will be a second generator there, sharing with openapi-gen the conversion of descriptions to odoc, `Markdown_odoc`, the naming rules and jsont. The generated GitHub bindings will live in their own repository, as the Cloudflare bindings do.

### Conventions

- **Names**: `camelCase` becomes `snake_case`, with OCaml keywords escaped by a trailing underscore.
- **Documentation**: schema descriptions become odoc comments.
- **Deprecations**: deprecated fields carry `[@@ocaml.deprecated]` with the schema's reason.
- **Connections**: the generator recognises the Relay connection pattern and emits the `Connection.nodes` and paging combinators for it.

### Schema evolution

- **Additions**, such as enum values, union members and interface implementors, must not break compiled programs. The `` `Unknown `` cases and `~other` branches are for them.
- **Removals** surface as compile errors when the SDK is upgraded, which is the desired behaviour.
- **Versioning**: each SDK release records the date of the schema it was generated from.

## Beyond GitHub

Layers 1 and 2, with the selections, the printer, the decoder and the generator, carry over to other GraphQL APIs. What is GitHub's sits in the executor and in two rules of the generator. Some APIs compare as follows:

| API | Relay connections | `node`/`nodes(ids:)` | Rate-limit signal | Per-request ceiling |
| --- | --- | --- | --- | --- |
| GitHub | yes | yes | a `rateLimit` field in the query; `type: RATE_LIMITED` | 500,000 estimated nodes |
| Shopify | yes | yes (`gid://`) | `extensions.cost.throttleStatus` in every response | 1,000 cost points; token bucket |
| Linear | yes (default page 50) | no: `issue(id:)`, `user(id:)` | HTTP headers (`X-RateLimit-*`, `X-Complexity`); `extensions.code: RATELIMITED` | 10,000 complexity points |
| GitLab | yes (default page 100) | no: `fullPath`, `iid`, typed `gid://` | optional `queryComplexity` field, HTTP limits | complexity 250 (200 unauthenticated), 10,000 characters of query text |
| Cloudflare Analytics | no (filters and limits) | no | HTTP limits | 10 zones or 1 account per query; per-dataset caps |
| Hasura, Contentful, PostGraphile | PostGraphile only | Relay-mode schemas only | per deployment | per deployment |

What this asks of the design:

- **`Node` is a capability of the schema.** The generator emits `fetch_node`, lookup batching and nested `Page.drain` only when the schema has the `Node` interface and the root fields `node` and `nodes`, as GitHub's and Shopify's do. Top-level pagination and root merging work everywhere.
- **The executor takes a provider policy**, a record of three hooks, instead of GitHub's rules:
  - *query decoration* (optional): GitHub adds `rateLimit`; others add nothing;
  - *cost estimation and splitting*: GitHub's node count, Shopify's 1,000 points, Linear's complexity (with its implicit page of 50 when `first` is omitted), GitLab's complexity and query length, Cloudflare's scope limits;
  - *budget reading*: from decoded data (GitHub), `extensions` (Shopify's `throttleStatus`) or HTTP headers (Linear, Cloudflare), feeding pacing and backoff.
- **Error codes are read the same way for every API**, from `extensions.code`, then `type`, and each SDK classifies them: see Decoding and errors. Rate limits reported in a 200 are recognised by their code, `RATE_LIMITED`, `RATELIMITED` or `THROTTLED`, or by the policy's budget reader, not by GitHub's fields alone. The `userErrors` of Shopify's and GitLab's mutations are ordinary typed fields.
- **Out of scope**, as in the non-goals, are schemas that only accept persisted queries, known by their hashes, and subscriptions.

## Alternatives considered

| Approach | What it offers | Why not the core |
| --- | --- | --- |
| PPX with embedded GraphQL | Queries pasted from the GitHub Explorer; types inferred per query; code only for what is used | Emits static text and per-query types, so queries cannot be merged at runtime. The schema becomes a build-time input. No Merlin support inside the string. Adds a PPX dependency for every user. |
| Dune rule over `.graphql` files | Same literal syntax, no PPX; output is ordinary modules | Sound, and compatible with this design if it targets `Selection.t`. Deferred, not rejected: it is layer 4. |
| Haxl-style monad | Batching without effects; works on OCaml 4 | Bind silently ends a batch, and monadic style is heavier than direct style. The applicative `Query.t` already covers the single-request case. |
| Free-form query strings with hand-written decoders | No generated code | No type safety and no composition. |

### What the DSL gives up

- **Copy and paste from the Explorer.** The `.graphql` front-end would restore it.
- **Inferred result records.** Users write their own record or tuple in the `let+` body. In exchange, two queries that fetch the same thing share one domain type.

## Open questions

- **Effects baseline.** The proposal is OCaml 5 for the executor, on every runner, js\_of\_ocaml and wasm\_of\_ocaml included. `Client.run` would serve OCaml 4, and a monadic `Batch.t` would be added only on demand. To be confirmed.
- **Splitter defaults.** GitHub documents no limit on the number of IDs in `nodes(ids:)`; chunking at 50 to 100 is client folklore for avoiding 502 timeouts. The default chunk size and the default complexity ceiling are to be measured against the live API in milestone 4.
- **Package names.** The opam name `github` is taken. The runtime and the generator join openapi-gen's packages; the generated bindings need a name.

## Milestones

1. **Runtime core.** `Selection`, the printer with its merging, aliases and variables, decoding and the attribution of errors, with hand-written modules for a few types, sent through `Graphql_select_openapi` and tested against the live API from the start.
2. **Generator.** The full schema, with measurements of build time and binary size.
3. **Clients.** Mostly there: `Graphql_select_openapi` already runs over every runner with the REST bindings' authentication, retries and pacing. What remains is `Client.run` as a thin layer over it.
4. **Executor.** A state machine with an effect handler over any runner, batched lookups by ID, `Page.drain`, splitting and rate-limit tracking.
5. **`.graphql` front-end.** Only if users ask for it.
