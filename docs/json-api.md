# Typed JSON:API resources

Declare the public projections for a record with `Framework_core.Json_api` and return the resulting document with `Framework_http.Http.json_api`. A resource's type, identifier and named projections are application-owned. The encoder never walks an OCaml record or looks up a database field by name.

```ocaml
module J = Framework_core.Json_api

type article = { id : string; title : string; internal_note : string }

let article =
  Result.get_ok (J.resource ~type_:"articles" ~id:(fun row -> row.id) [
    J.attribute "title" (fun row -> J.String row.title)
  ])

let one row = J.one article row
```

Use `J.collection` for a page, including an empty page. Pass `J.links` with validated local pagination URLs. Resource and relationship links use `Framework_core.Safe_url`. Both `J.relationship` and `J.include_to_one` accept optional `~self` and `~related` callbacks. The self URL identifies the relationship for the current primary record. The related URL identifies its target resource. A loaded, empty to-one relationship may still expose its self URL with `data: null`. Project relationships from data already loaded under the caller's authorization. Linkage uses `Unrequested` to omit the relationship entirely, `Absent` for `data: null`, and `Present id` for a resource identifier.

To-many relationships use `J.relationship_to_many` for identifiers or
`J.include_to_many` for already loaded typed records. `Many_unrequested`
omits the relationship and skips its link callbacks. `Many []` emits
`"data":[]`. Loaded arrays preserve their supplied order and reject duplicate
identifiers or more than 100 entries. Both constructors accept optional local
`self` and `related` relationship links.

`J.fieldset resource names` accepts only distinct declared names. It permits an empty selection and leaves resource identity intact. An encoder skips callbacks for excluded attributes and relationships, including their link callbacks. Fieldsets belong to the resource instance that validated them.

The opaque document renderer accepts at most 32 members per declaration and 100 distinct identifiers per collection. It checks UTF-8, bounds projected strings and links, and stops at the configured output byte limit. `Http.json_api` supplies the fixed `application/vnd.api+json` media type and uses the existing HTTP security headers and complete-response limit. Render failures are typed and the caller selects a fixed application response.

`J.include_to_one` and `J.include_to_many` declare relationships whose targets use their own typed public resource projections. `J.includes` selects declared relationship paths for a document. The renderer derives linkage and included identity from the same target record, emits each target type and ID once, and permits up to 100 included records. Each included type has one declaration per primary resource. Declare dotted paths with `J.resource ~nested_includes`, for example `~nested_includes:["comments.author"; "comments.author.team"]`. Each segment must be a typed include relationship. A resource supports up to 32 direct and dotted paths combined, with at most three relationships per path and no repeated type along a path. A dotted request includes its intermediate resources. The renderer follows only the requested paths through values already admitted under the caller’s authorization. Every affected fieldset must retain its requested linkage.

Prepare a consistent public projection for identical target IDs across the page. The first record encountered for an identity supplies its rendered fields and linkage. Requests that reach it through multiple paths combine their requested descendants using that same projection. Nested rendering also bounds expansion work to 4,096 target visits.

Declare a public query route with `Http.public_json_api_get ~resource`. Pass the admitted query to `J.query_one` or `J.query_collection` to apply the exact declared resource and selection. `J.query_include_names` lets the handler plan authorized loads. The route accepts `fields[TYPE]` for the primary or a declared included type, and `include` for declared relationship paths. Names may be percent-encoded. It rejects malformed, unknown, duplicate or oversized queries before invoking the handler. The fixed HTTP 400 JSON:API response contains no submitted parameter values. Each fieldset involved in an include must retain the relationship used at that step.

This API covers JSON:API response representation, sparse selection, local links, conditional to-one and to-many linkage and bounded nested compound inclusion. Mutation semantics remain open. [JSON:API 1.1](https://jsonapi.org/format/#fetching-includes) · [Resource interface](../lib/core/json_api.mli) · [Real wire test](../test/test_json_api_wire.py)

## Default encoder

`J.one`, `J.collection` and their query variants use the framework's own bounded encoder by default. Applications keep the same typed declarations and need no configuration change. Resource declarations prepare reusable field fragments; each render owns its output buffer and preserves UTF-8 validation, exact integer values, output limits and callback/error order.

On AArch64 builds with NEON compiler support, a private native helper scans string runs of at least 16 bytes for JSON escape characters. Shorter runs stay in OCaml; other compiler targets use the scalar fallback. The helper reads only within the string's logical length. Request decoding through `Structured_json` retains its existing implementation.

Local ARM64 measurements show 45.7% less CPU for long-string documents and 14.6% less for the Unicode fixture compared with the optimized scalar encoder. These gains depend on the workload; short strings do not use SIMD. Native/bytecode, installed-package, policy, guard-page, sanitizer and full integration checks passed on the recorded host. See the [benchmark and qualification report](verification/benchmark-json-neon-2026-12-05.md) for raw results, portability limits and reproduction steps.

## Numbered collection routes

Use `Http.public_paged_json_api_get` for a public collection. The corresponding
route-group constructor accepts the same typed resource and size bounds. A
linked protected route can opt in through `Framework_http_internal.Declaration.protected_paged_json_api_get`
inside the reviewed authorization adapter.

The route accepts `page[number]` from 1 to 10,000 and defaults to page 1.
`page[size]` uses the route's configured default and maximum, up to 100 records.
Both values use unsigned decimal digits without leading zeroes. Omitting a
parameter applies its default. Duplicate parameters and bare `page` or
`per_page` receive the fixed JSON:API 400. The existing HTML paging routes
continue to use their own parameters.

In the handler, use `J.Paged.page` and `J.Paged.per_page` with a typed scoped
query. Pass the resulting page to `Pagination_links.simple_json_api` or
`Pagination_links.counted_json_api`, then render via `J.query_collection` using
`J.Paged.selection`. The simple form can link to the first, previous and next
pages when available. The counted form can also link to the last page. The
helpers confirm that the returned page matches the admitted page number and
size. An admitted page beyond the result set returns a successful empty
collection. Navigation stops at the route's page bound. Each page uses a fresh
query, so concurrent writes can shift what appears on later numbered pages.

Generated links use the declared local route path, percent-encode the brackets
in both page parameter names, and retain sparse fieldsets and the include
selection. A query must fit the 4,096-byte admission bound and keep even its
longest generated page URL within the 2,048-byte JSON:API link bound. Discovery
publishes the parameter names, bounds and selection vocabulary together.
[JSON:API 1.1 pagination](https://jsonapi.org/format/1.1/#fetching-pagination) ·
[Discovery schemas](discovery.md) · [PostgreSQL wire tests](../test/pagination_links/test_wire.py)

The notification browser fixture opts in to
`GET /account/inbox/resources/pages`. It verifies the current account before
media negotiation and query admission. Successful responses and their generated
links use that account's owner-scoped delivered rows. The adapter issues one
inbox page SELECT. It then checks the event occurrence, delivery and receipt
for each returned notice with up to three additional SELECTs per notice.
The fixture follows a link under two accounts to verify each can see only
its own rows. Refused media preferences and invalid selections skip the inbox
SELECT. The default demo continues to expose the established unpaged inbox
endpoint.
[Protected browser tests](../test/notifications/test_browser.py)

## Content negotiation

Declared JSON:API GET routes send the base `application/vnd.api+json` media type. They accept requests with no `Accept` header and requests that allow the base type through an exact offer, `application/*` or `*/*`. Media type names are case-insensitive. The most specific supported offer controls the quality, including zero. Among supported offers of equal specificity, the highest quality wins. Repeated fields form one list. Parsing accepts up to 4,096 bytes across the combined fields, 32 list members and eight parameter slots per member. The listener’s HTTP framing limits still apply before routing. [HTTP Semantics, Accept](https://www.rfc-editor.org/rfc/rfc9110.html#section-12.5.1)

The server ignores unknown JSON:API profiles. It applies no extensions or profiles, so a request that requires an extension needs a separate supported offer. It ignores explicit JSON:API offers with unsupported media parameters and returns `406 Not Acceptable` if every explicit JSON:API offer is unusable. An otherwise unacceptable, malformed or over-budget preference also receives the same fixed plain-text 406. The response repeats no request values. Negotiated successes, query errors and 406 responses include `Vary: Accept` and keep the normal no-store policy. A generic GET that happens to render `Http.json_api` retains its original behavior. [JSON:API 1.1, Content Negotiation](https://jsonapi.org/format/#content-negotiation)

The demo also exposes a protected collection at `GET /account/inbox/resources`. It verifies the current cookie pair and account before negotiation or query admission and applies the accepted fieldset to the account's delivered inbox rows. The optional `delivery` relationship is projected from the same verified owner-scoped row and uses that row's public identifier. The opt-in `delivery.template` path includes the notice’s existing public template code from that same row, using the same inbox query. The endpoint returns up to twelve notices. Rejected, revoked or absent sessions receive the usual 403 without an Accept-dependent response. Authenticated reads use the same no-store policy as the HTML inbox. [Notification runbook](notifications.md)

For known larger responses, [optional size hints](json-size-hints.md) can reduce buffer growth while preserving the default rendering APIs.
