# Contextual request validation

Use `Framework_core.Domain_validation` to bind checks to an existing flat form schema or a JSON object schema. Each rule declares a field and a stable public code. Registration rejects a rule whose field is absent from the schema. Form and JSON decoding apply their existing structure, Unicode, duplicate-key, byte and cross-field rules first. Only accepted input reaches the domain checks.

```ocaml
module D = Framework_core.Domain_validation
module V = Framework_core.Validation

type request = { topic : string; quantity : int }
type context = { available : string -> (int option, [ `Unavailable ]) result }

let fields =
  V.map2 (fun topic quantity -> { topic; quantity })
    (V.required "topic" (V.utf8_string ~min_scalars:1 ~max_scalars:48 ~max_bytes:192 ()))
    (V.required "quantity" (V.integer ~min:1 ~max:9))

let lookup =
  D.on_field ~field:"topic" ~code:D.Ineligible (fun ~context request ->
    Result.map (Option.map (fun units -> request, units)) (context.available request.topic))

let capacity =
  D.on_field ~field:"quantity" ~code:D.Conflict (fun ~context:_ (request, units) ->
    Ok (if request.quantity <= units then Some request else None))

let validate = D.for_form fields (D.then_ lookup capacity)
```

`D.for_json` accepts the existing `Structured_json.fields` declaration for a root object and an optional structural limit. Use `D.on_json_path ~path:["request"; "quantity"]` for a declared nested object field. Paths allow up to 16 fields and follow object declarations through optional fields, nullable values and pure refinements. A rule can target an array, tagged variant or dictionary field itself. Traversal ends at such a field. A callback decides how its rule applies when a declared optional value is missing or null. Checks run in order and receive the typed value returned by the previous check. A check can use the caller's authorized context, perform a bounded lookup, and suspend on the calling Eio fiber. Each chain can contain up to 256 checks. Reusing a subchain counts each occurrence toward the limit. Returned infrastructure failures remain typed and separate from rejected fields. The validation layer propagates exceptions and cancellation. A handler can call its operation after `Ok validated`. Use a constraint or a same-transaction check where a mutable invariant must hold through the write.

Use `D.for_json_array ~min_items:1 ~max_items:32 fields checks` for a root array of request objects. It decodes every item before the first domain lookup. An optional `~distinct` comparator can reject repeated application keys during this phase. Domain checks then run in order and stop on the first refusal or infrastructure failure. A field refusal on the second record carries the JSON Pointer `/1/quantity` and uses the item's authored `quantity` message. Choose an item bound that keeps the total possible domain checks at or below 256. Database writes belong after successful validation and authorization.

A PostgreSQL fixture grants the runtime role access to a view of available options. Its statement log confirms that a malformed final item or duplicate key causes zero option lookups. A hidden or missing option at index one stops after the second query, and revoking the view grant returns a typed lookup failure. [PostgreSQL batch fixture](../test/structured_json/test_batch_lookup.py)

For `Invalid_domain`, use `Validation_messages.of_domain` to select the authored message for the declared path and code. Pass it to the field error on a typed form control, or project it to a bounded JSON:API error document. Give `Check_failed` a fixed operational response and keep its typed cause within the trusted handler. Structural failures retain the existing parser's error type so each caller can apply its existing admission response.

Form rules target declared top-level fields. The tests drive a real Eio suspension and cancellation, verify that a failed check skips later checks and the handler, and exercise localized form rendering and the JSON path and code projection. [API](../lib/core/domain_validation.mli) · [Domain tests](../test/test_domain_validation.ml) · [Browser renderer tests](../test/test_browser_output.ml)

## Typed input before a protected change

A reviewed browser adapter can declare the input schema once and pass it to
`Account_service.Input.recipient_json_change`. Send the same envelope as the
protected JSON read endpoint, with a submitted `_token` and the structured
`input`. The adapter uses the existing 4,096-byte, eight-level admission
budget and consumes one bound body. Keep schema mapping and refinement
callbacks pure because decoding can run before session authorization.

The adapter returns typed input and a separate prepared change. Pass the
prepared change through `Account_service.Recipient.with_change` to verify the
current account and session-bound CSRF. Perform the authorized write only
inside that grant. Protected shape errors use the fixed 422 `Invalid input`
reply. Origin, session and CSRF refusals use the fixed 403 reply, and the
body-size limit uses 413. Use the existing typed form and multipart input
adapters for browser uploads and urlencoded submissions.
[Structured diagnostic API](structured-json.md#public-diagnostics) ·
[Multipart contract](local-storage.md#bounded-multipart-uploads)

The protected wire fixture exercises both JSON and form inputs through an
ordinary linked listener. It checks the 4,096-byte boundary, nested lists and
tagged values, malformed and duplicate names, and revoked or mismatched
credentials. Discarded requests leave both owner rows intact and issue zero
business updates. The two valid requests each change their authorized row.
[PostgreSQL wire fixture](../test/structured_json/test_validation_wire.py)

## Schema-bound protected form preview

Bind one typed `Framework_core.Validation` declaration with
`Account_service.Input.protected_form`. The declaration can contain up to
three application fields with lowercase ASCII names and underscores, each up
to 32 bytes. The adapter supplies the reserved `_token` field. The
URL-encoded body is limited to 4,096 bytes and each decoded application
value to 64 bytes. Unknown or repeated fields fail admission. The schema
decides which fields may be absent.

Use `Account_service.Recipient.with_form_reader ~form` for preview and
`with_form_change ~form` for submission. Both apply origin and bounded
form admission, then verify the current session and submitted CSRF before
decoding the typed input or invoking the callback. Keep schema decoders pure.
The preview callback receives a scoped read grant. The change callback
receives a scoped change grant. Invalid forms use the fixed 422 reply,
authorization refusals use 403, and an oversized body uses 413.

## Larger protected forms

Declare the maximum decoded byte length for every field. Bind the limits to
the validation schema once at route construction. The names must agree,
including optional fields. A declaration error must stop route construction.

```ocaml
module V = Framework_core.Validation
module E = Framework_core.Recipient_form.Extended

let text n = V.utf8_string ~min_scalars:1 ~max_scalars:n ~max_bytes:n ()
let schema = V.map2 (fun subject detail -> subject,detail)
  (V.required "subject" (text 80)) (V.optional "detail" (text 256))

let form =
  match E.declare ["subject",80; "detail",256] with
  | Error _ -> None
  | Ok limits -> Account_service.Input.declared_form limits schema
```

Use the resulting protected form with `with_form_reader`, `with_form_change`,
or the authenticated starter’s `Account_page.form_post`. The handler gets the
decoded pair after authorization. Keep authorization and revision checks in
the repository. A compact form still rejects a fourth field or a 65-byte value.

An extended form permits eight distinct application names with the same
grammar. Each value must be valid UTF-8 and fit its own declared cap before
trimming. The ceilings are 256 bytes per value, 2048 decoded value bytes
in total and 8192 bytes on the wire including names, escaping and CSRF.
The [wire fixture](../test/structured_json/test_validation_wire.py) renders
eight fields, checks invalid submissions against the database log and submits
all eight multibyte values at their byte limits.

Use `with_form_feedback` when the preview should identify fields needing
correction. The callback receives only the declared field names on a schema
rejection. Choose authored messages for those names. The adapter keeps
unknown, duplicate, malformed and oversized input on the fixed transport
error paths. The notification inbox renders the authored feedback as a
private 422 page with a link to start again from the inbox. The page has no
submitted values, request keys or session tokens.

The notification routes use the same declaration and owner-scoped conflict
check. Preview reads request metadata and leaves notification, event and
queue state unchanged. Normal authentication can update session bookkeeping.
Submission rechecks request consistency and capacity in the publishing
transaction. A successful preview does not reserve capacity or guarantee
that a subsequent submission will succeed.
[Account service API](../lib/auth/service/account_service.mli) ·
[Notification flow](notifications.md)

## Localized validation messages

Use `Framework_core.Validation_messages` to declare a catalog keyed by a typed
code and declared field path. Each supported locale provides one authored
message for every key. Convert a contextual issue with `of_domain`, or declare
a key for an expected choice failure. Messages are single-line UTF-8 text with
the same byte limit as a typed form error.

The selector negotiates among authored languages using the bounded request
`Accept-Language` field. It honors quality order, preserves header order for
ties, and tries a tag's parent when the regional variant is unavailable.
Missing, unsupported or unusable preferences select the declared fallback.
The locale selection belongs to one request.

The protected inbox filter uses the same English and French messages for its
HTML correction form and its `application/vnd.api+json` 422 response. The form
renderer escapes the authored message. JSON contains the stable code, authored
detail and JSON Pointer, with a validated `Content-Language` response header.
Only a successfully authenticated and CSRF-checked request receives the
localized field error. Structural failures retain their fixed admission
responses. [Catalog interface](../lib/core/validation_messages.mli) ·
[Native inbox fixture](../test/notifications/test_browser.py)

## Form booleans and acknowledgments

Use `Validation.required "enabled" Validation.boolean` for a form field
whose values are `1` and `0`. For optional input,
`Validation.optional "enabled" Validation.boolean` distinguishes a missing
field from an explicit false value. JSON schemas use `Structured_json.boolean`
for native JSON booleans.

Use `Validation.accepted "terms"` for a required affirmative checkbox. It
accepts the exact form values `on`, `yes`, `true`, and `1`.
`Validation.declined "opt_out"` requires an explicit `off`, `no`, `false`, or
`0`. Both return `unit` on success. An unchecked HTML checkbox is usually
absent from the submitted form and fails either required rule. To record an
explicit negative choice, submit a radio or select value. [Laravel validation rules](https://github.com/laravel/framework/blob/13.x/src/Illuminate/Validation/Concerns/ValidatesAttributes.php)


## Confirmation fields

`Validation.confirmed "email" email_decoder` declares both `email` and
`email_confirmation`. For a different confirmation name, supply
`~confirmation:"repeat_email"`. Both fields are required. A mismatch returns
a fixed error on the confirmation field. A match runs the decoder once and
returns the primary value. Exact comparison happens after form URL decoding and before application
normalization, so the schema can also confirm values that a decoder would
otherwise trim, fold to lowercase or parse as the same number.
