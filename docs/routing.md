# Typed route groups

Use `Framework_http.Http.Route_group` to create a validated static path prefix
and dotted name prefix. Nested groups are relative to their parent. A child
at `/` uses the effective group prefix itself. Names are at most 64 bytes and
static paths are at most 256 bytes after composition. A root-only group prefix,
trailing slashes, empty segments, encoded paths and dot segments are refused.

```ocaml
module H = Framework_http.Http
module Group = H.Route_group
module Url = Framework_core.Safe_url

let routes () =
  let ( let* ) = Result.bind in
  let local path = Result.map_error (fun _ -> H.Invalid_declaration) (Url.of_string path) in
  let* base = local "/work" in
  let* reports = local "/reports" in
  let* root = local "/" in
  let* workspace = Group.make ~name:"workspace" ~prefix:base () in
  let* reports = Group.make ~parent:workspace ~name:"reports" ~prefix:reports () in
  let* endpoint = Group.public_get reports ~name:"index" ~path:root ~reason:"Public report index" in
  H.create [H.route endpoint (fun () () -> H.text "reports")]
```

The effective name is `workspace.reports.index` and its URL is
`/work/reports`. Pass the effective name to the corresponding registry link
function (`Http.url_for_get`, `Http.url_for_numeric_get` or
`Http.url_for_slug_get`). Pass the grouped endpoint to the corresponding
numeric, slug, numbered-page or cursor link constructor. Typed query admission
and public access reason checks retain their ordinary rules.

Reviewed browser composition calls `Group.target` before declaring a
protected route and uses that same name and path for the linked browser
destination. This keeps the authorization policy, Origin admission and the
route's existing CSRF verification in the protected binding. The demo inbox
uses this pattern for its authenticated GET and POST routes.

The registry checks the completed, grouped paths and names for duplicate names,
duplicate method/path entries, and overlapping terminal route matches. Discovery shows
the effective entries through the existing `routes --json` and
`inspect --json` contracts. Group membership adds no separate manifest fields.

## Named pagination links

Ordinary code with a compiled registry can generate a query link using the
effective route name, including its group prefix.

```ocaml
let page registry =
  Http.url_for_paged_get registry ~name:"workspace.reports.page" ~page:2 ~per_page:25

let next registry token =
  Http.url_for_cursor_get registry ~name:"workspace.reports.next" token
```

Both return a root-relative `Safe_url.t option` suitable for a view link.
The numbered route renders `?page=2&per_page=25` after checking the registered
bounds. The cursor route accepts a validated `Framework_core.Cursor_token.t`
and renders its canonical spelling. Lookup returns `None` for a missing name,
a different query contract, a signed route or an out-of-range page request.
For a paged JSON:API GET, use `Http.url_for_paged_json_api_get registry ~name ~page ~per_page`.
The URL uses `page%5Bnumber%5D` and `page%5Bsize%5D` and enforces the size limit
on that specific route. This initial link uses the resource’s default selection.
Inside a handler, `Framework_core.Json_api.Paged.link request ~page` also preserves
the admitted fields, includes and page size. A protected resource authenticates
each request to the generated URL.
These names resolve against the supplied registry, so replacing a route with a
different shape invalidates its old query lookup. A bare `Http.url_for_get`
continues to produce the path for a registered exact unsigned GET. The local
redirect API accepts canonical paths and rejects query-bearing links.
[Public HTTP API](../lib/http/http.mli) · [Installed loopback fixture](../test/public_test_clients/test_clients.ml)

## Terminal path parameters

Declare a numeric GET with `Http.public_numeric_get` or a slug GET with
`Http.public_slug_get`. Both bind a single terminal segment under a canonical
static prefix. The prefix must leave space within the 256-byte path limit
for the maximum parameter. Both work with `Http.Route_group`, including
nested groups. Reviewed bootstrap can bind protected declarations to a browser
guard. It checks the guard before invoking the authorized handler.

A slug is 1 to 64 bytes of lowercase ASCII letters or digits in runs separated
by single hyphens. `Http.Slug.of_string` validates without changing the spelling.
For example, `first-story` and `42` are valid and `First`, `-first` and
`first--story` fail. Use `Http.slug_link endpoint slug` or
`Http.url_for_slug_get registry ~name slug` to construct a root-relative link.

The registry refuses numeric and slug routes on the same prefix because
both can match a decimal segment. A terminal declaration also conflicts with
any static route whose path it can match, across methods and registration
orders. Static paths outside the parameter grammar and deeper descendants
can coexist. A recognized terminal path with an unsupported method returns
405 with `Allow: GET`. Noncanonical unmatched segments return 404.
Percent-encoded paths and queries on matched terminal GETs return 400.

## Expiring signed links

The optional `framework-signed-url` package declares signed GET routes with
`Framework_signed_url.get`, `numeric_get` and `slug_get`. Each declaration
has an effective route name and a typed input. Use `route` to register its
handler and `issue` to generate a local link with an expiry between one and
900 seconds. Generic unsigned reverse lookups do not generate URLs for these
routes. Offline discovery publishes the ordinary protected route shape
with the policy `signed_url`.

Reviewed composition owns a crypto runtime, a purpose, a deployment audience,
a configured loopback origin, a trusted epoch-seconds clock, and the key
handles. Issuers use a purpose-branded ML-DSA-65 private key. Verifiers receive
up to eight distinct approved public keys, and select only the signed key ID.
Remove a retired key from the verifier's configured set to refuse it. Do not
reuse key IDs for a different key. Key storage, rotation deployment, scope
distribution and clock synchronization belong to the composition root.
The fixture uses provisioned in-memory handles. The reviewed crypto bootstrap
can also import an approved signing seed through its provisioning interface.

The versioned signature binds the audience, configured origin, GET method,
registered name, canonical path including its typed value, key ID, issue
time and exclusive expiry. The native signature also binds its textual purpose. Two purpose declarations
with the same name share a verification domain despite their distinct OCaml
types. Assign distinct reviewed purpose names to distinct business uses.
Verification compares against the listener's actual bound numeric loopback
origin and the listener independently checks the Host header. It rejects
future and expired links and backward clocks during the verifier lifetime.
The closed query format has no general application query fields. Keep the
listener's header budget at least large enough for the encoded signature
(4,412 bytes) plus the request line, path, metadata and headers. The existing
16 KiB default accommodates this format.

Treat each complete link as a bearer capability. The listener emits
redacted denials and uses `no-store` and `no-referrer` for signed responses.
Signed handlers can render text, JSON:API or script-free HTML. Keep these
URLs out of access logs, diagnostics and analytics. Valid links are reusable
until expiry. For links that admit at most one request, see
[single-use signed links](#single-use-signed-links). Qualification is
limited to the current development/test loopback listener. Production origin
configuration and network deployment remain open.

## Single-use signed links

The optional `framework-signed-url-once` package serves single-use links for
GET routes declared with `Framework_signed_url.once_get`, `once_numeric_get`
or `once_slug_get`. Offline discovery publishes these routes with the policy
`signed_url_once`. `issue_once` issues a `v=2` link:

```
<path>?v=2&kid=<key id>&jti=<43 base64url chars>&iat=<epoch s>&exp=<epoch s>&sig=<ML-DSA-65 signature>
```

The `jti` is a fresh 256-bit random identifier inside the signed payload.
The payload also binds the marker `once` and all `v=1` fields. The expiry
is exclusive, and the lifetime is 1 to 900 seconds, as for `v=1`. Each
endpoint accepts exactly one version: reusable routes refuse `v=2`, and
single-use routes refuse `v=1`. Reusable `v=1` links are unchanged.

### Composition

`Framework_signed_url_once` is restricted for ordinary application code, like
`Framework_db`. The compiler policy rejects ordinary modules that name it
(`restricted-module`). Compose single-use routes in a reviewed composition
root, which owns the runtime pool:

```ocaml
let store = Framework_signed_url_once.store pool ~slots:["app.invite", 1L]
let route = Framework_signed_url_once.route_once verifier store invite_endpoint handler
```

`store` takes a list of reviewed purpose names, each mapped to a gate slot.
It fails closed on an empty list, more than 64 entries, duplicate names or
slots, and any slot without a valid seeded row. `route_once` returns
`Error Unregistered_purpose` when the verifier's purpose has no slot in the
store. There is no single-use route without a store.

Map each purpose to one slot per database. Capacity and the monotone
database-time floor are kept per slot. If two stores, for example two
applications sharing a database, map the same purpose to different slots,
that purpose gets two independent capacities and two floors. Replay
detection still holds, because digests are unique across the table. But a
database clock that moved backwards past one slot's floor can still be
accepted through the other slot. The framework does not detect this
configuration across stores.

The restricted internal library `framework-signed-url.internal` also
installs a test-only `Testing` module. It exposes the exact `v=1` payload,
the `jti` canonicality check and issuance of `v=2` links with a chosen
`jti`, so tests can prove that screening refuses non-canonical identifiers.
The compiler policy restricts it like the rest of the internal library, and
issuing a link with it requires the issuer's private key.

The framework migration `create_signed_url_consumption`
(`database/migrations/m20261206010000_create_signed_url_consumption.ml`)
only creates the gate and consumption tables. Register it explicitly in the
application's manifest. Seed each slot in the application's own reviewed
migration with `Framework_signed_url_once.Migration.seed_slot ~slot
~capacity`. The capacity must be 1 to 65,536. Give the seed migration no
`down`: slots and capacities are immutable migration history. To add a
purpose or change a capacity, write a new migration. After an irreversible
seed migration depends on the framework migration, the migrator refuses to
roll back past the seed (`Irreversible`). The framework migration therefore
cannot be rolled back through the migrator in that application. This is the
migrator's general behaviour, covered by its own tests
(`test/test_migrations.ml`). The single-use tests do not exercise it.

The runtime role receives
[`config/postgresql/signed-url-once-grants.sql`](../config/postgresql/signed-url-once-grants.sql),
which the package also installs under its `share` directory. The file
grants the role `framework_signed_url` `USAGE` on schema `public`, `SELECT`
and `UPDATE (occupied, floor_ms)` on `fw_signed_url_gate`, and `SELECT`,
`INSERT` and `DELETE` on `fw_signed_url_consumed`. The role cannot change capacities, seed slots or
run DDL. A DBA or the owned test fixture applies the grants, never the
migration DSL. Dropping and recreating the tables, for example with a
migration `down` and `up` before any seed depends on them, drops these
grants. Reapply the grants file afterwards. While the tables are absent,
`store` construction fails closed and single-use routes are not served.

### Request flow

`route_once` admits a request at most once, before its handler runs:

1. The router refuses methods other than GET. HEAD returns 405 with
   `Allow: GET` before preparation.
2. Stateless screening checks the actual bound origin, exact path, closed
   `v=2` format, application-clock window, key ID and ML-DSA-65 signature.
   It then derives the purpose-bound digest of the `jti`. `route_once`
   performs this crypto work before it calls the store, so a refused link
   never checks out a database connection.
3. One PostgreSQL transaction locks the purpose's gate slot and samples
   database time. Database time is authoritative for expiry: a link with
   `exp` at or before database time is refused even when the application
   clock accepted it. Each slot keeps a monotone floor of database time.
   A database clock below the floor fails the request. Admitted, replayed
   and full outcomes advance the floor.
4. The transaction deletes at most eight expired rows of that slot. If the
   digest is already stored, the link is a replay. Otherwise, a full slot
   refuses the link, and a free slot stores the digest.
5. Only a confirmed commit of the stored digest invokes the handler. A
   handler failure, writer failure or client disconnect after that commit
   leaves the link consumed.

The store keeps only the digest, its slot and its expiry. It never stores
the raw `jti`. Responses keep `Cache-Control: no-store` and
`Referrer-Policy: no-referrer`.

| Condition | Status | Database effect |
|---|---|---|
| Malformed, forged, wrong origin, path or version, unknown key, outside the application-clock window | 403 | No SQL statement |
| Already consumed (replay) | 403, same body as a forgery | Bounded sweep and floor advance commit; no consumption row |
| Expired by database time | 403 | Nothing written |
| HEAD | 405, `Allow: GET` | No SQL statement |
| Slot full after the bounded sweep | 503 | Bounded sweep and floor advance commit; no consumption row |
| Database clock below the floor, database error, pool or connection failure | 503 | Rolled back or never started |
| Commit outcome unknown | 503 | Consumed or not; never retried |

No retry, refund or re-admission exists. After a 503, including a lost
commit acknowledgement, the user needs a fresh link from the application.
Recovery is limited to current-state inspection: an authorized operator
can compare a slot's `occupied` count with its retained rows.

Expired rows leave a slot only through the bounded sweep, at most eight per
consumption attempt on that slot. A slot's capacity bounds its retained rows,
and expired rows count until they are swept. Each row becomes sweepable at
most 900 seconds after its link was issued. Separate
slots for separate purposes keep one exhausted purpose from refusing the
others. Consumptions on one slot serialize on its gate row.

### Limitations

- **Prefetch.** Mail security scanners, chat link previews and browser
  prefetch send GET requests. They can consume a link before the user opens
  it, and the user then receives 403. Do not deliver single-use links through
  prefetching channels. Keep lifetimes short and expect "already used"
  support cases. A prefetch-safe confirmation variant (GET to confirm, then
  POST to consume) is not implemented.
- **Issuance admission.** A slot's capacity bounds the damage of a flood of
  issued links, but it does not prevent the flood. Applications that issue
  links on demand to unauthenticated callers must rate-limit issuance, for
  example with [`framework-rate-limit`](rate-limit.md).
- **Scope.** Handlers stay read-only. No business write joins the
  consumption transaction. Qualification covers the development/test
  loopback listener with a private Unix-socket PostgreSQL connection.
  Production origins and network deployment remain open.
- **Timing.** Replays and forgeries return the same body, but a replay
  includes a database round trip, which a client can time.

The wire tests count SQL statements independently through the owned
cluster's server log. Zero statements for forged and HEAD requests show
that no SQL ran. The absence of a connection checkout follows from the
order of operations in `route_once`, not from the statement count. The
[verification record](verification/signed-url-single-use-2026-12-06.md)
lists the commands and measured results.

## Local redirects

Use `Http.Redirect.to_local` with a canonical local path or a reverse link
from a static, numeric, or slug GET route. The default status is 302.
Use `See_other` (303) when a client should follow a POST with a GET. The
other supported statuses are 301, 307, and 308. In particular, 307 and 308
preserve the request method.

```ocaml
let show_note notes_endpoint note_id =
  match Http.Redirect.to_local ~status:See_other (Http.numeric_link notes_endpoint note_id) with
  | Some response -> response
  | None -> Http.text ~status:500 "Invalid redirect configuration"
```

The response contains one relative Location and an empty body. It uses
`no-store` and `no-referrer`. The client must satisfy the destination route’s
access policy on its next request. Targets with queries, fragments, or
noncanonical path segments return `None`. Signed bearer handlers keep their
existing response restrictions. Account flows that issue or clear cookies
continue to use their session-bound browser response.
