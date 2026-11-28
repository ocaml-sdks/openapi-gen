# The generator

How the REST API bindings are generated from Cloudflare's OpenAPI specification.


`gen-api.sh` regenerates `api/` from `spec/openapi.json` (pinned, see
`spec/VERSION`) and `overrides.json`. The output is committed, so building
the packages needs neither. CI checks that regenerating changes nothing.

- **Docs:** descriptions are Markdown, converted to odoc. All 49,865
  descriptions and summaries convert with no odoc warning (`doccheck/`).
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
  - **Untagged unions** (457) become variants with one constructor per
    alternative, plus `Other of Jsont.json`. Decoding
    (`Cloudflare_runtime.Untagged`) only tries alternatives of the value's
    kind (string, number, object, …), and an enum alternative only for one
    of its values.
    - For objects, it ranks the alternatives by member names: first those
      with all their required members and no unknown one, then those with
      their required members (most known members first), then the rest.
    - The first alternative that decodes wins.
    - `test/test_untagged.ml` covers generated and synthetic cases.
  - **Unions covering every JSON kind, and free-form objects** (330 types)
    stay `Jsont.json`.
- **Operations:** path, query and header parameters become labelled
  arguments.
  - Bodies are JSON with a codec, or raw bytes.
  - Operations that only take multipart bodies are skipped: 25.
- **Lenient decoding:** decoding follows the official Go SDK's leniency.
  A required scalar or list member decodes `null` or absence to its zero
  value, optional members accept both absent and `null`, enums have an
  `Other` case, and unknown members are ignored.
- **`overrides.json`:** corrections to the spec, found against the live
  API. Each is a JSON Merge Patch (RFC 7386) at a JSON pointer. For
  example:
  - a DNS record's `comment` is nullable;
  - deleting a missing R2 object returns `"result": null`;
  - D1 query parameters can be any JSON value, not only strings.
