# Structured JSON request validation

`Framework_core.Structured_json` decodes one complete UTF-8 JSON value into an application type. Use `Validation` for existing flat form inputs. Supply pure mapping and refinement functions. These callbacks can run before account authorization. A handler performs database writes or other effects after both successful validation and authorization.

```ocaml
module J = Framework_core.Structured_json

type audience = Everyone | Members of int64 list

let audience =
  let member_id = J.int64 ~min:1L ~max:Int64.max_int in
  J.tagged ~tag:"kind" [
    "everyone", J.pure Everyone;
    "members", J.map (fun ids -> Members ids)
      (J.required "ids" (J.distinct_list ~min_items:1 ~max_items:20
        ~key:Fun.id ~compare:Int64.compare member_id))
  ]

let input =
  J.object_ (J.map2 (fun audience title -> audience, title)
    (J.required "audience" audience)
    (J.optional "title" (J.nullable (J.string ~max_bytes:80 ()))))

let decoded = J.decode input {|{"audience":{"kind":"members","ids":[1,2]},"title":null}|}
```

Member IDs must be distinct. A repeated ID reports `Invalid_value` at its second occurrence, such as `[Field "audience"; Field "ids"; Index 1]`. For arrays of records, project the relevant typed field with `~key`. All elements decode before comparison, and accepted records keep their input order.

A missing optional title produces `None`. A present null produces `Some None`. An empty string produces `Some (Some "")`. Required fields reject absence. Scalar decoders accept their declared JSON type. Integer decoding requires an integer spelling and the declared signed 64-bit range. `number_lexeme` preserves every digit, exponent and sign for downstream decimal handling. String length limits use decoded UTF-8 bytes. For a Unicode scalar count as well, both the JSON and form packages provide `utf8_string ~min_scalars ~max_scalars ~max_bytes ()`. For example, `"λ😀"` has two scalar values and six UTF-8 bytes. Decomposed accents count as separate scalars. The decoder preserves the original decoded text and rejects malformed UTF-8.

Every object rejects duplicate decoded names, including escaped spellings of the same name. Records reject unknown fields and tagged unions accept only the selected branch's fields. The tag may appear at any position. A failure carries a closed reason and a root-to-leaf list of typed `Field` and `Index` segments. For example, a string in the second member ID position produces `Wrong_type` at `[Field "audience"; Field "ids"; Index 1]`. Path segments can contain input-supplied names.

`limits` supplies independent admission bounds. Defaults allow 65,536 source bytes, 16 container levels, 1,024 JSON values, 64 entries per object or array, and 4,096 decoded UTF-8 bytes per name or string. Maximum configurable values are 65,536, 32, 4,096, 256 and 65,536 respectively. Each array, object and scalar counts as one value. A scalar root has depth zero. The byte check happens before tokenization. The streaming tokenizer can allocate one bounded scalar token before the decoder applies its decoded string limit. The decoder checks the global width and nesting limits before retaining the next child or descending into its container. Per-schema list and string rules apply to the admitted tree.

## Public diagnostics

Call `J.decode_detailed` when an application can publish a validation
diagnostic. It applies the same schema and bounds as `J.decode` and exposes
an opaque diagnostic with a closed reason and a schema-derived path.
`J.Diagnostic.pointer` encodes field names and zero-based indexes as a JSON
Pointer. For example, the second entry's count is `/items/1/count`. The empty
pointer identifies the root. Use server-owned schemas and encode the pointer
as a JSON string when including it in a response.
[JSON Pointer syntax](https://www.rfc-editor.org/rfc/rfc6901.html#section-3)

An undeclared or dictionary key resolves to its enclosing location. A complete
document with a valid tag uses the selected branch for its diagnostic. When
framing, duplicate keys or structural limits prevent that selection, an issue
inside a tagged object can resolve to the enclosing object. The diagnostic
contains no submitted values or arbitrary submitted keys. `J.decode` still
provides raw paths for callers that need to inspect the input privately.

## Shared form and JSON choices

Define a closed vocabulary once when declaring the application. Both decoders below return the same OCaml variant. An unknown label produces a field error. The JSON decoder also reports the field path and distinguishes a non-string value from an unknown label.

```ocaml
open Framework_core

type state = Draft | Published
let states = Validation.choices ["draft", Draft; "published", Published]
let form_state = Validation.required "state" (Validation.choice states)
let json_state = Structured_json.object_
    (Structured_json.required "state" (Structured_json.choice states))
```

Declarations accept up to 256 distinct nonempty UTF-8 labels, each up to 256 bytes. Matching preserves case and Unicode spelling. Invalid declarations fail at construction. The notification inbox uses one declaration for its form and JSON page filters.

## Cross-field rules

Use `refine_field` on the decoded fields of an object to check a relationship between values. This example accepts an ordered pair of endpoints and assigns an inverted interval to the `last` field.

```ocaml
let interval =
  let endpoint = J.int64 ~min:0L ~max:Int64.max_int in
  let fields = J.map2 (fun first last -> first, last)
      (J.required "first" endpoint) (J.required "last" endpoint) in
  J.object_ (J.refine_field ~field:"last"
    (fun (first, last) -> if first <= last then Some (first, last) else None) fields)
```

Inside an array, a rejected second interval yields `Invalid_value` at `[Index 1; Field "last"]`. A missing endpoint retains its own `Missing` error. The flat form equivalent, `Validation.refine_field`, accepts a fixed application-provided message. Both declarations check the target field name when the schema is built.

## Protected inbox consumer

The existing form page submits to `POST /account/inbox/page`. The same read-only operation accepts a single `application/json` content type, optionally with `charset=utf-8`, on the owned account listener when the inbox service is enabled. The JSON envelope contains the existing submitted CSRF token and `input` object. For example, the page criteria for unread items at the beginning are `{"filter":"unread","cursor":{"kind":"start"}}`. A continuation uses `{"kind":"before","id":"…"}` with a valid opaque inbox item ID.

The transport consumes one body in its live preparation scope. Form and JSON decoding share that consumption flag. The inbox binding requires a same-origin POST, an authenticated cookie pair and a matching submitted CSRF token. The application receives a read-only grant for the current account. Page-specific bounds allow 4,096 source bytes, eight levels, 64 values, 12 entries per container and 256 decoded bytes per string or name. The ordinary listener also enforces its body cap during network reads. Client-facing errors use the existing fixed denial responses. The public types and combinators are documented in [structured_json.mli](../lib/core/structured_json.mli).
