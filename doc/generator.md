# The generator

`openapi-gen` reads the OpenAPI specification of an HTTP API and writes
OCaml bindings for it: a dune library with a function for each operation
of the API and a type for each schema. This guide shows what it writes and
how to adjust the result. [Running operations](runners.md) shows how to
call the generated functions.

The specification is a file in OpenAPI 3.0 or 3.1, in JSON, or in YAML
if its name ends in `.yaml` or `.yml`. YAML is read as the OpenAPI
specification asks, with YAML 1.2's rules: an unquoted `no`, `on` or
`2024-01-01` is a string, as in JSON, and not a boolean or a date as
YAML 1.1 made them. A specification split into several files must be
bundled into one first; many APIs publish theirs that way.

## Generating a library

[`notes.json`](notes.json) describes a small API with five operations on
notes. In a dune project, this command generates its bindings, as
library `notes_api` in directory `notes`:

```sh
$ openapi-gen default notes.json notes notes_api
1 groups, 5 operations (0 skipped), 5 schemas in 1 units
```

The four arguments are the profile, the specification, the output
directory and the library's name. A **profile** tells the generator what
the specification does not say, such as how the API groups its
operations. `default` is for any specification; [Profiles](#profiles)
describes the others.

The output directory is a complete dune library:

- `notes.ml` has the operations of the group `notes`. A **group** is a set
  of operations that share a module. With the default profile, an
  operation's group is its first tag, and every operation of this
  specification has the tag `notes`.
- `schemas_notes.ml` has a module for each schema the operations use. Such
  files are **units**: several groups can share them.
- `api.ml` is the **`Api` module**: the API's base URL, and the
  environment variables that hold credentials.
- `notes_api.ml` is the library's main module. It gives access to the
  groups, to `Api` and to every schema.
- `dune` declares the library:

<!-- $MDX file=notes_api.dune -->
```
(library
 (name notes_api)
 (modules notes_api api notes schemas_notes)
 (libraries openapi-runtime openapi-runtime.runner jsont ptime)
 (flags (:standard -w -a)))
```

As the generator writes this `dune` file itself, the simplest workflow is
to run it by hand and commit the directory. It overwrites the files it
writes and deletes none, so remove the directory before generating it
again from a specification that lost groups.

Without arguments, `openapi-gen` prints its usage:

```sh
$ openapi-gen
usage: openapi-gen [OPTIONS] [--chunk N] PROFILE SPEC OUTDIR LIBRARY
       openapi-gen [OPTIONS] --group PROFILE SPEC GROUP MODULE OUTDIR
       openapi-gen [OPTIONS] --api PROFILE SPEC LIBRARY OUTDIR
       OPTIONS: [--overrides FILE] [--int64] [--merge-patch]
[2]
```

- `--overrides FILE` corrects the specification before generating (see
  [Correcting a specification](#correcting-a-specification)).
- `--int64` makes integers without a format `int64`s (see
  [Integers](#integers)).
- `--merge-patch` sends the body of every `PATCH` as a merge patch (see
  [Merge patches](#merge-patches)).
- `--chunk N` puts at most `N` schemas in each unit, 100 by default (see
  [Shared schemas](#shared-schemas)).
- `--group` writes the module of one group, `MODULE.ml` and `MODULE.mli`,
  with its own copy of the schemas it uses, and no `dune` file.
- `--api` writes the `Api` module of library `LIBRARY` alone.

## A first call

The group's module has a function for each operation:

<!-- $MDX file=notes_ops.txt -->
```ocaml
(** List notes.

{b Request:} [GET /v1/notes] *)
val list :
  ?limit:int ->
  ?after_id:string ->
  ?before_id:string ->
  unit ->
  (Note.t Openapi_runtime.page) Openapi_runtime.op

(** Create a note.

{b Request:} [POST /v1/notes] *)
val create :
  body:Note.t ->
  unit ->
  Note.t Openapi_runtime.op

(** Get a note.

{b Request:} [GET /v1/notes/{note_id}] *)
val get :
  note_id:string ->
  unit ->
  Note.t Openapi_runtime.op

(** Update a note.

{b Request:} [PATCH /v1/notes/{note_id}] *)
val update :
  note_id:string ->
  body:Note.t ->
  unit ->
  Note.t Openapi_runtime.op

(** Delete a note.

{b Request:} [DELETE /v1/notes/{note_id}] *)
val delete :
  note_id:string ->
  unit ->
  unit Openapi_runtime.op
```

Calling such a function sends nothing. It returns an **operation**, a
value of type `'a Openapi_runtime.op` that describes the request and how
to decode the response into an `'a`. A **runner** sends operations.
`Openapi_lwt.Make` makes one for the API, with Lwt:

```ocaml
module Notes_lwt = Openapi_lwt.Make (Notes_api.Api)

let print_titles () =
  let open Lwt.Syntax in
  let client = Notes_lwt.Client.from_env () in
  let* notes = Notes_lwt.all client (Notes_api.Notes.list ~limit:50 ()) in
  List.iter (fun (n : Notes_api.Note.t) -> print_endline n.title) notes;
  Lwt.return ()
```

`Client.from_env` reads a token from `NOTES_TOKEN`, a name that `Api`
takes from the library's name. `all` requests page after page
until it has the whole list. The program must also link a backend of
`openapi-lwt`, such as `openapi-lwt-curl`. [Running
operations](runners.md) covers runners, errors and retries.

## Schemas become modules

Each schema becomes a **schema module**, with its type `t`, its JSON
codec `jsont` and, for objects, a function `make`. This is the module of the schema
`Note`:

<!-- $MDX file=note.txt -->
```ocaml
module Note : sig
  type t = {
    id : string;
    title : string; (** Its title.

Example: [Shopping]. *)
    body : string option option; (** [Some None] is [null] (e.g. to clear it), [None] leaves it out. [make] takes the value itself; to send [null], update the record: [{ (make ...) with body = Some None }]. *)
    tags : (string list) option;
    colour : Note_colour.t option;
    created_at : Ptime.t option;
    attachments : (Attachment.t list) option;
  }
  val jsont : t Jsont.t
  (** JSON codec. *)

  val make :
    ?id:string ->
    title:string ->
    ?body:string ->
    ?tags:string list ->
    ?colour:Note_colour.t ->
    ?created_at:Ptime.t ->
    ?attachments:Attachment.t list ->
    unit ->
    t
  (** A {!type-t}, from its fields. *)
end
```

Each property is a field, documented with its description and example.
The specification says more about each property, and the field types
reflect it:

- `title` is required, so it is a `string` and a labelled argument of
  `make`. Optional properties, such as `tags`, are options, and optional
  arguments of `make`.
- `id` is required but read-only: the server sets it. The field is a
  `string`, but `make` lets you leave it out, and the JSON leaves it out
  while it is empty.
- `created_at` is a `date-time`, so it is a `Ptime.t`. Dates have no
  zero value, so their fields are options even when they are required.
- `body` may be `null`, and `Note` is sent in requests. In such a type,
  an optional field that may be `null` is an `option option`, so that a
  request can send `null` to clear the value. `make` takes the value
  itself, `?body:string`, since a new value is what most requests send.
- `colour` is an enum. Its module, `Note_colour`, has a constructor for
  each value, and `Other of string` for values added to the API after
  the bindings were generated.
- `attachments` is a list of a union, described below.

`make` builds a `Note.t`, and `jsont` encodes it:

<!-- $MDX file=json_examples.ml,part=note -->
```ocaml
let note =
  {
    (Notes_api.Note.make ~title:"Shopping" ~colour:Yellow ()) with
    body = Some None;
  }

let note_json = Jsont_bytesrw.encode_string Notes_api.Note.jsont note
```

<!-- $MDX file=note.json.txt -->
```json
{"title":"Shopping","body":null,"colour":"yellow"}
```

The empty `id` is left out. To send `null`, the example sets
`body = Some None` in the record that `make` returns. Without that, the
member would be left out.

Two kinds of required members need no argument:

- `make` sets a member that can take only one value, such as
  Anthropic's `"type": "text"`. The specification declares it as a
  `const` or as an `enum` of one value.
- A member with a `default`, such as a usage counter that defaults to
  `0`, is an optional argument of `make` with that default, and decodes
  to it when absent. It is always sent.

**Decoding is lenient**, as in Cloudflare's official Go SDK, so that a
response that strays from the specification still decodes:

- A required string, number, boolean or list that is absent or `null`
  decodes to its zero value: `""`, `0`, `false` or `[]`.
- An optional member may be absent or `null`.
- An enum value the bindings do not know decodes to `Other`.
- Unknown members are ignored.

### Unions

`Attachment` is a `oneOf` of two objects, `Link` and `Image`. Each has a
member `type` that takes a single value, `"link"` or `"image"`. Such a
member is a **tag**, and a union whose alternatives all have one becomes
a tagged union:

<!-- $MDX file=attachment.txt -->
```ocaml
module Attachment : sig
  type t =
    | Link of Link.t  (** [type = "link"] *)
    | Image of Image.t  (** [type = "image"] *)
    | Other of Jsont.json
        (** An object whose [type] was not known when these bindings were
            generated, whole. *)

  val jsont : t Jsont.t
  (** JSON codec. *)
end
```

Each case holds the alternative's own type, `Link.t` or `Image.t`, tag
included, as the rest of the bindings use it: `Attachment.Link l` is an
attachment, and `l` a link. An alternative defined inline gets a module
of its own, named after the union and the case, such as `Caller_code`,
and an alternative with no member but the tag is a constant
constructor. A `discriminator` is not needed: the generator finds the
tag itself, preferring the discriminator's `propertyName` when there is
one. An unknown tag decodes to `Other`, which keeps the whole object and
encodes back to it.

Members that every alternative has, with the same type in each, get
accessor functions: if links and images both had a `title`, then
`Attachment.title : t -> string option` would read it whatever the case,
decoding it from the object for `Other`.

A union that has members of its own, besides its alternatives', such as
Cloudflare's DNS records, which all have a `name`, an `id` and a `ttl`,
is a record of those members instead, whose field named after the tag
holds the case: `type t = { id : string; name : string; ...; type_ :
case }`, where `case` is `A of A_record_members.t | Cname of
Cname_record_members.t | ...`, each case module holding the members of
its own. Its name is the alternative's, `A_record`, unless the bindings
use the alternative's whole type too, as Cloudflare's request bodies
do.

Other unions become:

- **An untagged union** when the alternatives have no tag: a variant
  with a constructor for each alternative, and `Other of Jsont.json`.
  Decoding only tries the alternatives of the value's kind: string,
  number, object and so on. Among objects, it tries first those whose
  required members are all present and that have no unknown member, then
  those with all their required members, then the rest. The first
  alternative that decodes wins. An alternative that is a single string,
  such as Stripe's `""` to unset a value, is a constant constructor
  named after it: `Empty`.
- **The scalar** for a union of scalars.
- **The alternative's type** for a union of one alternative, unless the
  specification declares it as a tagged union.
- **`Jsont.json`** for a union that accepts any JSON value, and for an
  object without properties.
- **A list of a union** for a union of lists of objects, so that each
  item is decoded on its own. For example, GitHub's stargazers are
  either users or users with a date.

### Other schemas

- `allOf` merges its branches into one object.
- An object whose `additionalProperties` gives the type of its values is
  an `Openapi_runtime.String_map.t`.
- Recursive schemas, and mutually recursive ones, become recursive
  modules.
- A schema defined inline, such as an object in a property, gets a
  module named after where it appears, such as `Note_colour`. Equal
  schemas defined inline in one group share a module. It takes the
  shortest of the names their places would give it, whatever the order
  of the specification. Anthropic's message tools, defined in both
  `CreateMessageParams` and `CountMessageTokensParams`, are
  `Create_message_params_tools_item`.
- An enum used as the type of a parameter in several operations is
  named after the parameter, such as `Direction`. When the group has
  other enums for parameters of that name, the enum is named after the
  words that the operations' names start with instead. For example,
  `List_alerts_sort` serves `list_alerts_for_org` and
  `list_alerts_for_repo`. Adding an operation that uses such an enum can
  therefore rename it.
- A `$ref` is a JSON pointer, so a schema named `Owner/record` is
  `#/components/schemas/Owner~1record`.
- Keywords next to a `$ref` apply to the member that refers to the
  schema, and leave the schema itself unchanged. `description` documents
  the member, and `nullable: true` makes it an option.
- A property marked `"x-zero-default": true` is absent when it holds its
  zero value, such as `""`, `0`, `false`, `[]` or an enum's first value.
  Its field is not an option. Absence and `null` decode to the zero
  value, the JSON leaves the member out while the field holds that value,
  and `make` defaults to it. Types without a zero value, such as objects
  and dates, ignore the mark. Google's **front end**, its own program
  around this generator (see [Writing a profile](#writing-a-profile)),
  sets the mark on the fields of protocol buffers that have no presence.

### Groups of members

Some objects have members of which at most one is present. A secret
expires at a time or after a duration: it has `expireTime` or `ttl`,
never both. Protocol buffers call this a `oneof`. OpenAPI cannot say it,
so the generator reads an extension: each member of the group is marked
`"x-oneof"`, with the group's name.

```json
"expireTime": { "type": "string", "format": "date-time", "x-oneof": "expiration" },
"ttl": { "type": "string", "x-oneof": "expiration" }
```

The group becomes one field, named after it, whose type is a variant
with a constructor for each member:

<!-- $MDX file=secret.txt -->
```ocaml
module Secret : sig
  type t = {
    name : string option; (** Its name. *)
    expiration : expiration option; (** At most one of [expireTime], [ttl] (group [expiration]): see {!type-expiration}. *)
  }

  and expiration =
    | Expire_time of Ptime.t (** [expireTime]: When it expires. *)
    | Ttl of string (** [ttl]: How long it lives, such as "3600s". *)

  val jsont : t Jsont.t
  (** JSON codec. *)

  val make :
    ?name:string ->
    ?expiration:expiration ->
    unit ->
    t
  (** A {!type-t}, from its fields. *)
end
```

The JSON does not change: `Ttl "3600s"` is sent as `{"ttl":"3600s"}`.
The type says that a secret cannot have both:

```ocaml
let secret = Secrets.Secret.make ~name:"db" ~expiration:(Ttl "3600s") ()

let expires (s : Secrets.Secret.t) =
  match s.expiration with Some (Expire_time t) -> Some t | Some (Ttl _) | None -> None
```

- Decoding never fails because of a group. No member gives `None`, and
  a member set to `null` counts as absent. If the server sends several,
  the first in the specification's order is kept, and the others are
  dropped.
- A member also marked `"x-oneof-null": true` holds `null`, as
  `NullValue` does in protocol buffers. Its constructor takes no
  argument, and is sent as `null`.
- A group needs two members or more, none of them required or marked
  `x-zero-default`. Otherwise its members stay fields of their own.
- In a merge patch, `patch ~expiration:(Some (Ttl "60s"))` sets `ttl`
  and removes the other members of the group, and `~expiration:None`
  removes them all.

Google's front end sets these marks from the protocol buffers'
definitions.

### Dates and times

A `date-time` string is a `Ptime.t`, and a `date` string a `Ptime.date`.

- Decoding takes RFC 3339 with any UTC offset, and any number of
  fractional digits, kept to the picosecond. It also accepts a lowercase
  `t` or `z`, a space instead of `T`, and no offset at all, read as UTC.
- Encoding writes UTC, with `Z` and only the fractional digits needed:
  `2026-12-02T09:15:40.5Z`.
- `null`, absence and `""` decode to `None`. A malformed date fails
  decoding, with a message that names it.
- Date fields are options, even required ones. The exception is a
  required field of a form body: a form body is never decoded, so such
  a field is a plain `Ptime.t`.

### Integers

An OCaml `int` has 63 bits natively, but 32 with js_of_ocaml and 31 with
wasm_of_ocaml. A larger value fails to decode there, and the whole
response with it. So integers become:

- An `int` when their format does not say otherwise, `int32` included.
  A profile can make them `int64`s, as GitHub's SDK does, because
  GitHub's ids are already beyond 2<sup>30</sup>. `--int64` does the
  same with any profile, for programs compiled to JavaScript or
  WebAssembly. A profile's `small_integer` names the parameters and
  members that stay `int`s even then. GitHub's SDK keeps `int64`s for
  ids and Unix times only, so that you can write `~per_page:100` and
  `~issue_number:issue.number` without conversions.
- An `int64` for the formats `int64` and `uint64`, and when the
  `maximum` is beyond 2<sup>30</sup>. Decoding accepts a JSON number or a
  decimal string. Beyond 2<sup>53</sup>, a JSON number decodes to the
  nearest float's value, because jsont reads numbers as floats.
- An `Openapi_runtime.Uint32.t` for `uint32`. It is a private `int64`
  between 0 and 2<sup>32</sup>-1, which you convert with `(x :> int64)`.
- A `Ptime.t` for Stripe's `unix-time`, seconds since the epoch. Like
  dates, such fields are options.

### Floating-point numbers

A `number` is a `float`. JSON has no way to write NaN or an infinity, so
encoding writes them as `null`, as jsont's `Jsont.number` does, and
decoding reads `null` as NaN, so an infinity comes back as NaN. An API that
spells them another way, as Google's JSON does with the strings `"NaN"`,
`"Infinity"` and `"-Infinity"`, needs its own codec. A profile's
`formats` can give one for the formats the API uses, such as `double`
(see [What a profile says](#what-a-profile-says)).

### Documentation

Descriptions are Markdown, converted to odoc, so the bindings' API
documentation shows them. A field's documentation includes its example.
An operation's documentation has its summary, its description, its
request line and its parameters. An enum's values are documented when
the specification gives `x-enum-descriptions`, an array as long as the
enum, and marked deprecated with `x-enum-deprecated`.

An enum's constructors are named after its values, or after the names
in `x-enum-varnames` when the specification gives them. A name in
capitals, such as `GUILD_TEXT`, becomes `Guild_text`. An integer `enum`
is an `int`, unless its values have names: it is then an enum whose
module has `to_int` and `of_int`, and `Other of int` for unknown values.
Discord's channel types are one:

<!-- $MDX skip -->
```ocaml
type t = Guild_text | Dm | Guild_voice | ... | Other of int
```

## Operations become functions

### Names

An operation's function is named after its `operationId`, within its
group:

- The words of the group's name are dropped: in group `notes`,
  `notes_list` gives `list`.
- A final `post` gives `create` when the path also has a list
  operation, and otherwise the name of the action. `notes_post` gives
  `create`.
- An `operationId` made of the method and the path, such as Stripe's
  `GetCustomersCustomerBalanceTransactions`, gives a name from the shape
  of the path: `list_balance_transactions`.
- An `operationId` in FastAPI's form, `FUNCTION_v1_PATH_METHOD`, gives the
  function's name.
- Words are split at `_`, `-`, `/`, `.`, spaces and case changes, so
  GitHub's `repos/list-for-org` gives `list_for_org`. An acronym is one
  word, and so is an acronym followed by a plural `s` or by a version
  `v`: `HTTPServer`, `KVId`, `IPv4Range`, `externalIPs` and `TLSv1.2`
  give `http_server`, `kv_id`, `ipv4_range`, `external_ips` and
  `tlsv1_2`. `DDoS` gives `ddos`. Members and schemas are named by the
  same rules.

Two operations that would get the same name are told apart by the
segments of their paths. An OCaml keyword gets a trailing `_`.

Without an `operationId`, the function is named `op`. Without tags, an
operation's group is the first segment of its path after the version:
`/v1/messages` gives `messages`. A path with a query, such as Anthropic's
`/v1/messages?beta=true`, gives a group of its own, `beta_messages`.

### Parameters

Path, query and header parameters become labelled arguments: required
ones are labelled, others optional. A query or header parameter whose
name another parameter already has gets the suffix `_query` or
`_header`. The final `unit` argument lets you leave out every optional
argument.

A path parameter is always required, unless its schema has a string or
integer `default`. Gmail's `userId`, for example, defaults to `me`. Such
a parameter becomes an optional argument, here `?user_id:string`, and
the path takes the default when you leave the argument out.

### Request bodies

The body is the argument `~body`. Its type depends on the media type:

- **JSON**, `application/json` or any `+json` type, takes the schema's
  type. Of several JSON types, the schema of `application/json` wins. A
  body whose types do not include `application/json` is sent with its own
  `Content-Type`, since Cloudflare's SCIM operations need
  `application/scim+json`. An optional JSON body without a schema is left
  out, and a required one is a `Jsont.json`.
- **A form**, `multipart/form-data` or
  `application/x-www-form-urlencoded`, takes a record with a field for
  each form field, and a `make` function.
- **Anything else** is raw bytes: a `string`. A body of the generic
  type `application/octet-stream` also takes the actual media type as
  `?content_type`, such as `application/zip` for a GitHub release
  asset.

In a form, a scalar is a text part. A string with `format: binary`, or
OpenAPI 3.1's `contentEncoding: binary`, is a file part, an `Openapi_runtime.Multipart.file`: bytes, with an optional
filename and content type. So is a string that the specification shows
uploaded with curl's `@file` syntax, in an example such as
`"@document.pdf"` or in its description. An array of binary strings is a
list of files, sent as parts with the same name. With
`"x-openapi-gen-part-name": "filename"`, each part is named after its
file instead, and with `"x-openapi-gen-part-name": "indexed"`, after the
field and the file's index, as `files[0]`, `files[1]` and so on, which
is what Discord expects. Objects
and arrays are JSON parts. `additionalProperties` gives a list of parts
whose names you choose.

An operation whose body can be a form or JSON keeps the JSON body, and
gets a second function for the form, suffixed `_multipart`.

### Responses

The function's result is the type of the 2xx response:

- A JSON response gives its schema's type, or `Jsont.json` without a
  schema.
- Any other content gives a `string`.
- A response without content gives `unit`, like `delete` above.
- A `GET` that answers 204 without content for yes and 404 for no, as
  GitHub's checks do, gives a `bool`: `true` for the 204 and `false`
  for the 404.
- An operation that only answers with a redirect gives the raw response,
  an `Openapi_runtime.raw`, so that you can read its `Location`.
- When other 2xx statuses come with other schemas, the result is a union
  by status, with the constructors `Success` for 200, `Created`,
  `Accepted`, `Multi_status` and `Status_NNN`. GitHub's statistics
  answer 200 with the data, or 202 while they are being computed.

A JSON response may also come in other media types, which the client
chooses with the `Accept` header. Each gets a function of its own,
named after the media type, which sends that `Accept`: GitHub's
`Repos.get_commit` gives the commit's data, and `get_commit_diff`,
`get_commit_patch` and `get_commit_sha` ask for
`application/vnd.github.diff`, `.patch` and `.sha`. Their result is a
`string`, or the type of their schema when that is not a string. For
example, the items of `list_repos_starred_by_authenticated_user_star`
have the date each repository was starred. `text/plain` gives the suffix
`_text`, and `application/octet-stream` gives `_bytes`. Server-sent
events and multipart responses get no function of their own.

A **paginated list** returns an `'a Openapi_runtime.page`: a page of
items, with what is needed to request the next one. The runners' `all`
and `fold_pages` follow the pages. In the example, `GET /v1/notes`
returns a `NoteList`, which has the shape `{data, has_more, first_id,
last_id}`, and the operation takes `after_id`. So `list` returns a
`Note.t page`, and `NoteList` gets no module of its own. The default profile knows three
shapes:

- `{data, next_page}`, with the parameter `page`;
- `{data, has_more, first_id, last_id}`, with `after_id`, and `before_id`
  to go backwards, like Anthropic's API;
- `{data, has_more}`, with `starting_after` taking the last item's `id`,
  like Stripe's.

A list paginated by the `Link` response header, such as GitHub's, is a page
too, when the operation declares that header. Its body is the list, or
an object whose one array member is the list, such as GitHub's
`{total_count, workflow_runs}`.

Other shapes take a profile of their own (see [Profiles](#profiles)).
Hetzner's pages are `{servers, meta}`, whose items are the one array
member, whatever its name, and whose next page number is in
`meta.pagination.next_page`. Discord's pages are bare arrays: the next
one starts after the last item's `id`, or its `user.id` for a guild's
members, and the list ends with an empty page. The page is then
`items = ""`, with `in_last_item`, and `next_in = ["user"]` for the
members.

An operation whose `servers` give a URL of its own, without
variables, is sent there rather than to the API's base URL: GitHub's
release assets go to `https://uploads.github.com`. A client with a base
URL of its own, such as one from `GITHUB_BASE_URL`, still sends such an
operation to its own base URL.

When the generator cannot handle an operation, it leaves it out. It
prints the operation and the reason, and lists them in the group's
documentation under "Not generated".

### Secrets

At the `trace` level, a client's log prints the bodies of requests and
responses. Some bodies hold secrets: a token endpoint's answer, or the
value of a secret that an API stores. An operation marked with
`"x-openapi-gen-secret": true` keeps them out of the log: the runners
leave its bodies out of every log event, whatever the logger. The
function's documentation says so.

Specifications rarely say which operations these are. An override can
mark one without editing the specification:

```json
{
  "/paths/~1secrets~1{name}:access/get": { "x-openapi-gen-secret": true }
}
```

## Merge patches

A **merge patch** is a JSON object that lists only the members to change:
a member left out is unchanged, and a member set to `null` is removed.
[RFC 7396](https://www.rfc-editor.org/rfc/rfc7396) defines it. An
operation whose body is a merge patch takes a patch of its schema instead
of a record. By default, these are the operations whose body can be
`application/merge-patch+json`. With `--merge-patch`, every `PATCH` is
one too:

```shell
openapi-gen --merge-patch --group default notes.json notes notes_patch .
```

`update` then takes a `Note.patch`:

<!-- $MDX file=update_patch.txt -->
```ocaml
val update :
  note_id:string ->
  body:Note.patch ->
  unit ->
  Note.t Openapi_runtime.op
```

Then `Note` has four more items:

<!-- $MDX file=note_patch.txt -->
```ocaml
  type patch = private Jsont.json
  (** A JSON merge patch (RFC 7396) of a {!type-t}. *)

  val patch_jsont : patch Jsont.t
  (** JSON codec of patches. *)

  val patch :
    ?title:string option ->
    ?body:string option ->
    ?tags:(string list) option ->
    ?colour:Note_colour.t option ->
    ?attachments:(Attachment.t list) option ->
    unit ->
    patch
  (** [Some v] sets a member, [None] removes it (sent as [null]; a request, which some servers ignore, or honour only for a zero value), one left out is unchanged; a nested object takes its own patch, a map has its entries set ([Some v]) or removed ([None]) one by one, an array is replaced whole. Read-only members are left out. A nested patch is sent even when empty: [{}] creates the member if it is absent. [patch_of] on the outer record leaves out the nested records that have not changed. *)

  val patch_of : ?before:t -> t -> patch
```

`patch` takes an argument for each member that is not read-only. This
patch renames a note and removes its body:

<!-- $MDX file=json_examples.ml,part=patch -->
```ocaml
let edit = Notes_patch.Note.patch ~title:(Some "Groceries") ~body:None ()
let edit_json = Jsont_bytesrw.encode_string Jsont.json (edit :> Jsont.json)
```

<!-- $MDX file=patch.json.txt -->
```json
{"title":"Groceries","body":null}
```

- A member left out is unchanged, `None` removes it and `Some v` sets it.
  `None` is a request, which some servers ignore for some members, or
  honour only for a zero value such as `false` or `""`.
- A nested record takes its own patch: every record that the body
  reaches through its members gets these items. A list is replaced
  whole.
- A map takes a map of options: `Some (Some v)` sets an entry, `Some
  None` removes it, and entries not named are unchanged.
- `patch_of ~before after` computes the patch that turns `before` into
  `after`. `after` should be a changed copy of `before`: a member
  `after` lacks is removed. Without `before`, the patch sets the members
  `after` has.
- Read-only members are never sent, by `patch` or by `patch_of`,
  including those of nested records. Records that contain themselves,
  directly or through other records, are the exception: `patch_of`
  leaves out their read-only members down to the first repeat, and
  sends those deeper down.

Bodies that are not records, such as a map or a union, keep their type.

## Correcting a specification

Specifications have errors: a missing enum value, a member marked
required that the API leaves out, a wrong type. An **override** corrects
the specification before generating, without editing it. An overrides
file is a JSON object (or a YAML mapping, in a `.yaml` file). Each key is a JSON pointer into the specification,
and its value is a merge patch, applied to the object found there. Keys
that start with `_` are comments.

`notes.json` lists two colours, and the API also accepts green notes.
This file adds the missing value:

<!-- $MDX file=overrides.json -->
```json
{
  "_": "The API also accepts green notes, which the specification does not list.",
  "/components/schemas/Note/properties/colour": { "enum": [ "yellow", "blue", "green" ] }
}
```

```shell
openapi-gen --overrides overrides.json --group default notes.json notes notes_fixed .
```

The enum then has the new constructor:

<!-- $MDX file=note_colour_fixed.txt -->
```ocaml
module Note_colour : sig
  type t =
    | Yellow
    | Blue
    | Green
    | Other of string
        (** A value that was not known when these bindings were generated. *)

  val to_string : t -> string
  (** The JSON (and query string) representation. *)

  val of_string : string -> t

  val jsont : t Jsont.t
  (** JSON codec. *)
end
```

As in any merge patch, an array replaces the old one whole, and `null`
removes a member: `{"required": null}` makes every property of an object
optional. In a pointer, `~1` stands for `/` and `~0` for `~`, so the
path `/v1/notes` is `/paths/~1v1~1notes`. The object the pointer names
must exist, or the generator fails.

## A new version of a specification

When an API publishes a new version of its specification, the bindings
generated from it change, and the change can break programs that use
them. `openapi-gen-diff`, installed with openapi-gen, says how. It
compares two directories of generated modules, such as the bindings
before and after, and lists the modules removed or added, and for each
module the values and the types removed or added. This command compares
GitHub's GraphQL bindings before and after graphql-gen gave connections
their `_paged` variants. The output below is shortened:

```shell
openapi-gen-diff -name GraphQL old/graphql graphql
```

<!-- $MDX skip -->
```
modules added: 1
app.ml: +val 1
...
issue.ml: +val 20
...
GraphQL: modules: 0 removed, 1 added, 60 with values or types changed, 0 with fields or documentation changed (of 1866); values: 0 removed, 266 added; types: 0 removed, 0 added
```

A value removed breaks the programs that use it. A type removed and
another added in the same module is usually a schema renamed. Changes
inside a type, such as a new field of a record, are only counted on the
last line. With `-v`, the tool also lists the modules where they occur,
and the names of the values and types. Directories are read with their subdirectories. A
module is an `.mli` file, or an `.ml` file without one, as graphql-gen
writes them, so the tool works for GraphQL bindings too.

The Cloudflare and GitHub SDKs run it in `gen/update-spec.sh`, which
fetches the latest specification, regenerates the bindings, and prints
what changed, for a pull request.

## Guides as odoc pages

An SDK's guides are best written in Markdown, which GitHub shows, but
its documentation on ocaml.org is made of odoc pages. `openapi-gen-guide`,
installed with openapi-gen, turns a guide into such a page, so that each
guide has one source. Headings become sections, tables tables, and OCaml
code blocks highlighted code. Three kinds of things need to be told:

- `--guide NAME` says that `NAME.md` is a guide, with a page of its own,
  named as the file but with underscores for dashes (`--guide NAME=PAGE`
  names it otherwise). Links to it become references to that page. All
  the pages must be in one package, since dune's doc builds do not
  resolve references across packages.
- `--repository URL` sends the other relative links, such as one to an
  example or to the README, to the repository, since they would lead
  nowhere from ocaml.org. `--dir` says where the guide is in the
  repository, for the links to start from.
- `--reference NAME` turns a code span that is exactly `NAME`, such as
  `` `Openapi_runner.Error` ``, into a reference to what it names.

This rule makes the page of `doc/storage.md`:

<!-- $MDX skip -->
```
(rule
 (target storage.mld)
 (deps ../storage.md)
 (mode promote)
 (enabled_if (= %{profile} dev))
 (action
  (with-stdout-to %{target}
   (run openapi-gen-guide --guide storage --guide services
    --repository https://github.com/ORG/SDK/blob/main --dir doc
    --reference Openapi_runner.Error ../storage.md))))
```

The page is promoted, which commits it, so that a release build needs
neither openapi-gen nor the rule.

## Profiles

A profile is what the generator knows about an API beyond its
specification. `openapi-gen` has two:

| Profile | For |
|---|---|
| `default` | Any specification |
| `stripe` | Stripe's API: sends an `Idempotency-Key` with each `POST` and `PATCH`, so that they can be retried |

At run time, a profile affects retries and pacing through the generated
`Api` module, described in [Running operations](runners.md).

### Writing a profile

A profile is an OCaml value of type `Profile.t`. To use a profile of
your own, you write a front end, a small program that uses the generator
as a library, `openapi-gen`. This profile describes an API that takes its
key in a header and wants a version header on every request. The API's
SDKs retry every request, so the profile does too:

<!-- $MDX file=notes_gen.ml,part=profile -->
```ocaml
open Openapi_gen

let profile =
  {
    Profile.default with
    api = "the Notes API";
    (* Every request carries the API version. *)
    client_headers = [ ("notes-version", "2026-01-01") ];
    (* NOTES_API_KEY, sent in the X-API-Key header. *)
    env = Some "NOTES";
    credentials = Some [ ("NOTES_API_KEY", Header "x-api-key") ];
    (* The API's SDKs retry every request, POST included. *)
    retry_rules = Some "{ Retry.default_rules with retry_all_methods = true }";
  }
```

The profile starts from `Profile.default` and sets only what differs.
Start yours from it too, or from another profile, rather than listing
every field. New versions of the generator add fields to `Profile.t`,
with defaults that keep the generated code unchanged. A profile that
lists every field stops compiling when one is added.

The front end then generates a group and the `Api` module as
`openapi-gen --group` and `--api` do. It reads the specification as
`openapi-gen` does: `Library.read_spec` reads JSON or YAML,
`Openapi31.apply` turns OpenAPI 3.1 into the 3.0
forms that the generator reads, and `Alternatives.lists` handles unions
of lists of objects.

<!-- $MDX file=notes_gen.ml,part=generate -->
```ocaml
let write file s = Out_channel.with_open_bin file (fun oc -> output_string oc s)

let load file =
  Alternatives.lists (Openapi31.apply (Library.read_spec file))

let generate_group ~spec ~group ~module_name =
  let ir =
    Normalise.run ~strip_area:false ~profile ~spec ~group ~prefix:"" ()
  in
  let mli, ml = Emit.generate ~profile ~title:group ~group ir in
  write (module_name ^ ".mli") mli;
  write (module_name ^ ".ml") ml

let generate_api ~spec ~library ~module_name =
  let mli, ml = Api_emit.generate ~profile ~spec ~library in
  write (module_name ^ ".mli") mli;
  write (module_name ^ ".ml") ml
```

The `Api` module it writes reads the key, sends the header and retries
every method:

<!-- $MDX file=custom_api.ml -->
```ocaml
(* Generated by openapi-gen; do not edit. *)

include Openapi_runner.Env_api (struct
  let name = "NOTES"
  let base_url = Some "https://api.example.com"
  let credentials = [ ("NOTES_API_KEY", fun v -> Openapi_runner.Headers [ ("x-api-key", v) ]) ]
  let headers = [ ("notes-version", "2026-01-01") ]
end)

let retry_rules = Openapi_runner.({ Retry.default_rules with retry_all_methods = true })
```

Without `--group` or `--api`, `openapi-gen` runs in **library mode**: it
writes a whole library, with shared units, the groups' aliases and the
main module. A front end gets the same library from `Library.generate`
(see [The generator as a library](#the-generator-as-a-library)). One
that lays out its library itself, as Google's does, places the
shared units with `Shared.plan` and `Shared.emit_units`, and writes its
own main module.

Cloudflare's component names start with an **area**, the part of the API
they belong to, as in `dns-records_dns-record-post`. `Normalise.run`
drops it by default, up to the first `_`, so that this schema becomes
`Dns_record_post`. `~strip_area:false` keeps names whole, as
`openapi-gen` does.

### What a profile says

These are the fields of `Profile.t`. `Profile.default` gives each a value
that suits a plain specification.

**Grouping and naming**

- `group`: an operation's group, from its path and operation object.
  The default is the first tag, else the first segment of the path. A
  profile that ignores tags would use `fun ~path _ -> Some
  (Profile.path_group path)`.
- `method_name`: an operation's function name, from its group, path and
  operation object. The default is described in [Names](#names).
- `scope`: a suffix that tells apart operations of a group with the same
  name. The default takes the path's segments.
- `docs`: paragraphs added to an operation's documentation. Cloudflare's
  front end lists the token permissions an operation needs.

**Responses**

- `envelope`: a wrapper around every response, from which operations
  return one member. Cloudflare's API wraps results in `{success, errors,
  messages, result, result_info}`. None by default.
- `pages`: the shapes of paginated lists, described in
  [Responses](#responses).
- `operation_pages`: the shapes to try for one operation instead of
  `pages`, from its operation object. Discord's messages come newest
  first, so their next page starts `before` the last one, while its
  other lists go on `after` it. None by default.
- `link_pages`: the query parameters that can take the cursor of a `Link`
  header: `after`, `page` and `cursor` by default.
- `extra_schemas`: schemas that no operation refers to, to generate in a
  group anyway. Anthropic's profile adds the events of streamed messages,
  which `Openapi_runtime.Sse` decodes.

**Types**

- `formats`: the OCaml type of a schema with a given type and format, as a
  `Profile.scalar`: the type, its codec, its text form for parameters,
  and its zero value. `Profile.standard_formats`, the default, maps dates
  and times, `uint32` and `unix-time`.
- `param_formats`: the same for parameters only, tried before `formats`.
  Google's front end makes `uint32` parameters `int`s, checked when the
  request is built, while fields stay `Uint32.t`s.
- `integer`: `` `Int `` or `` `Int64 ``, for integers whose format does not
  say otherwise.
- `small_integer`: the parameters and members, by name, that stay `int`s
  whatever `integer` says, such as page sizes (see
  [Integers](#integers)).
- `merge_patch`: which operations take a merge patch, from a
  `Profile.operation`: its method, path, parameters, media types and
  body's members.

**The `Api` module**

- `env`: the prefix of its environment variables, `NAME` below. The
  default is the library's name without `_api`, in capitals.
- `credentials`: the environment variables that hold credentials, in
  order of preference, each a bearer token (`Bearer`), a header's value
  (`Header "x-api-key"`), or a token that goes in the `Authorization`
  header after a scheme other than `Bearer` (`Scheme "Bot"`, for
  Discord's `Authorization: Bot <token>`).
- `client_headers`: headers sent with every request, such as an API
  version. Operations leave out header parameters of the same names.
- `retry_rules` and `pacing`: OCaml expressions, in the scope of
  `Openapi_runner`, for how requests are retried and paced. By default,
  `Retry.default_rules` and `Pacing.none`.
- `user_agent`: an OCaml expression, in the scope of `Openapi_runner`,
  for the library's part of the `User-Agent`, for an API that asks for
  one of its own, such as Discord's `DiscordBot (url, version)`. By
  default, `default_user_agent`.
- `timeout`: the default timeout of each attempt, in seconds, for the
  clients that do not set one. By default, 60.

**Requests**

- `base_url`: an operation's own base URL, for APIs whose operations
  are not all on one host. Google's APIs have one per API, and one front
  end covers many. By default, the URL of the operation's `servers`, if
  it has no variables.
- `reserved_paths`: whether a path parameter with `allowReserved` keeps
  its slashes, as Google's resource names do, such as
  `projects/p/topics/t`. Other characters are encoded as Google's Go
  client does. It is off by default, because Cloudflare's R2 object keys
  declare `allowReserved` and their encoding would change. A path
  parameter marked `x-multi-segment`, as GitHub marks Git refs and file
  paths, keeps its slashes whatever the profile.
- `path_encoder`: the function that encodes a path parameter, for an API
  that reads some characters of a path its own way. Firestore takes a `+`
  for a space, and a `:` before the end of a document's name for the
  start of a method, as in `:commit`. Its profile can return
  `Some "path_strict"` for the document names, so that only letters,
  digits, `-._~` and slashes are kept, and `a+b:c` is sent as
  `a%2Bb%3Ac`. The function is looked up in the `runtime` module, so a
  runtime can also have one of its own. It receives the operation, as a
  `Profile.operation`, the parameter's name, and whether the parameter
  keeps its slashes. By default, it returns `None`, and the parameter is
  encoded as one segment, or as `reserved_paths` says.
- `operation_headers`: headers that an operation always sends. Many of
  Anthropic's operations work only with a beta feature named in the
  `anthropic-beta` header, which the specification gives as
  `x-anthropic-beta-required`. Its profile reads that extension and
  returns `[ ("anthropic-beta", "managed-agents-2026-04-01") ]`. When the
  operation has a header parameter of the same name, the values given to
  it come after, comma-separated, so a caller can still add features. By
  default, there are none.

**The generated code**

- `runtime` and `runtime_library`: the module that generated code calls,
  `Openapi_runtime` by default, and its library. An SDK can have its own
  runtime that includes `Openapi_runtime`, as Cloudflare's
  `Cloudflare_runtime` does.
- `libraries`: other libraries the generated code uses, added to the
  `dune` file.
- `generator`, `api` and `spec`: names used in the generated
  documentation.
- `external_schema`: the module that defines a component schema, when
  another one does. `openapi-gen`'s library mode uses it for the shared
  units.

## The Api module

Every generated library has an `Api` module, which the runners need:

<!-- $MDX file=api.mli -->
```ocaml
(* Generated by openapi-gen; do not edit. *)

(** The API, for the runners: e.g. [Openapi_lwt.Make (Notes_api.Api)].

    Its base URL: [https://api.example.com]. From the environment: its credentials ([NOTES_TOKEN], a bearer token), base
    URL ([NOTES_BASE_URL]) and logs ([NOTES_LOG]). *)

include Openapi_runner.API
```

- Its base URL is the first server's, with variables replaced by their
  default values.
- Its credentials come from environment variables: the profile's, else
  those that the specification's security schemes suggest, else
  `NAME_TOKEN`. A bearer token, OAuth2 or OpenID Connect gives
  `NAME_TOKEN`, and an API key in a header `NAME_API_KEY`.
- `NAME_BASE_URL` changes the base URL, and `NAME_LOG` turns on logs.
- It sends the profile's client headers, unless the credentials or the
  operation set them, and uses the profile's retry rules, pacing and
  timeout.

## Shared schemas

In library mode, the default, each schema that the operations use is
generated once, in a unit, and the groups refer to it. Each group keeps
an alias for every schema it uses, so `Notes_api.Notes.Note` and
`Notes_api.Note` are the same module. Inline types, such as bodies and
responses defined in place, stay in their group.

- A unit holds at most 100 schemas, or the number `--chunk` gives.
- Schemas are grouped by the set of groups that use them, so that a
  program links only the schemas of the groups it uses. A unit used by
  one group is named after it, as `Schemas_notes`. Other units are named
  after a digest of the groups' names, such as `Schemas_2aaa9c09`, so
  adding a group only renames the units of the schemas it uses.
- Mutually recursive schemas stay in one unit, whatever its size.
- The units are hidden from the documentation: odoc documents each schema
  where the main module gives access to it, as `Notes_api.Note`. A
  schema named like a group or a unit gets the suffix `_schema` there.

Sharing makes large APIs practical. Stripe's bindings, with a copy of
each schema in each group, had millions of lines and took most of an
hour of CPU to build. Shared, they are several times smaller and build
in a few minutes.

`--group` mode gives the group its own copy of every schema it uses, as
the merge patch and override examples above do.

## OpenAPI 3.1

The generator reads OpenAPI 3.0, and rewrites the 3.1 forms it meets
into 3.0 ones:

- `anyOf` or `oneOf` with `{"type": "null"}` becomes `nullable`, and so
  does `type: [t, "null"]`;
- `const` becomes an enum of one value;
- `oneOf` or `anyOf` whose alternatives are all constants with a title,
  the way JSON Schema names an enum's values (`{"title": "DM", "const":
  1}`), becomes an `enum`, with the titles in `x-enum-varnames` and the
  descriptions in `x-enum-descriptions`;
- `examples` becomes `example`.

Data, such as defaults, examples, enums and discriminator mappings, is
not rewritten. List items and map values that may be `null` are options.

## The generator as a library

The library `openapi-gen`, module `Openapi_gen`, is what `openapi-gen`
and other front ends, such as Cloudflare's and Google's, are built on:

- `Library.generate` writes a whole library, as the command does,
  with the profile it is given. `Library.prepare` reads a
  specification as the command does: overrides applied, OpenAPI 3.1
  forms rewritten. `~extra` adds schemas that no operation uses, such
  as the payloads of the `webhooks` of an OpenAPI 3.1 description.
  GitHub's SDK passes its webhooks' payloads this way, and its own code
  tells their events apart.
- `Merge.specs` makes one specification of several, for an API
  published in parts, as Kubernetes's, one file per group of
  operations, or Hetzner's, one per host. Paths, components, webhooks
  and tags are put together; a component defined the same way in
  several is kept once, and one defined differently fails, unless the
  front end's `~resolve` says what to keep. Each operation keeps its
  own specification's servers and security.
- `Webhook_events` writes a variant of the events of a specification's
  `webhooks`, with the function that decodes a webhook's body into it,
  as Resend's SDK does.
- `Normalise.run` turns a group of operations into the generator's
  intermediate form: type definitions, operations, and the operations
  left out with the reason.
- `Emit.generate` writes a group's `.mli` and `.ml` from it.
  `Emit.emit_entries` and `Emit.emit_op` write pieces, for a front end
  that lays out its modules itself. `~header` replaces the module's
  documentation.
- `Api_emit.generate` writes the `Api` module.
- `Shared.plan` and `Shared.emit_units` lay out and write the units of
  shared schemas.
- `Overrides.apply` applies an overrides file, and `Openapi31.apply` and
  `Alternatives.lists` prepare a specification, as shown above.
- `Markdown_odoc` converts Markdown to odoc: `convert` a description,
  `page` a whole guide, as `openapi-gen-guide` does.

A front end may also replace an operation's response after
`Normalise.run` with a `Normalise.Custom_response`, whose OCaml type and
decoding it writes as code. Google's front end does that for its pages
and long-running operations.

The library keeps no global state: runs can be nested or run in
parallel, and an exception leaves nothing behind.
