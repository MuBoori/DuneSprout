# Single-use signed links design

**Status:** Approved design, 2026-12-06. Plan: single-use signed links (historical material omitted). Amended by the plan: gate keyed by int64 slot with purpose-name mapping enforced by the store; refused consumptions commit only sweep/floor; raw consumption in a restricted internal sublibrary.
**Acceptance target:** `routing-03` replay limits for single-use flows. Production origins stay open (blocked by `crypto-04`/`postgres-04`), so `routing-03` moves from `planned` to `partial`, not `complete`.
**Builds on:** [routing signed links](../../routing.md#expiring-signed-links), `lib/signed_url/framework_signed_url.{ml,mli}` (commit `0e64e1e`), the [PQ security amendment](2026-12-03-post-quantum-security.md) and the account commit-ambiguity qualification pattern.

## Decisions

1. **At-most-once admission.** A link is consumed by a confirmed PostgreSQL commit *before* its handler runs. Handler failure, writer failure or client disconnect after that commit leave the link consumed. No business write joins the consumption transaction; signed routes remain read-only GETs. A transactional "consume with handler writes" variant is out of scope.
2. **Signed random identity.** Single-use endpoints use a new `v=2` link format carrying a 256-bit random `jti` inside the signed payload. Replay safety therefore depends on a signed nonce plus a database uniqueness constraint, not on ML-DSA signature non-malleability.
3. **Database clock authority.** The final expiry decision for a single-use link is made against PostgreSQL time inside the consumption transaction, so replicas with skewed application clocks cannot reopen a replay window after a sweep.

## Link format

Reusable (`v=1`) links, payloads, endpoints and behaviour are unchanged byte for byte.

Single-use links:

```
<path>?v=2&kid=<key id>&jti=<43 base64url chars>&iat=<epoch s>&exp=<epoch s>&sig=<4412 base64url chars>
```

Signed payload (newline-joined):

```
framework.signed_url.v2
<audience>
<configured origin>
GET
<registered name>
<canonical path>
once
<key id>
<jti>
<iat>
<exp>
```

- `jti` is a 256-bit token created by the provider's existing `Framework_crypto.Token.create` under the endpoint's purpose and exported in its canonical unpadded base64url wire form (43 characters). Verification imports it with `Token.parse`, which refuses non-canonical encodings.
- The decoder keeps the closed field order; any extra, missing, reordered or non-canonical field is refused. The total query bound is raised only by the `jti` field length.
- Each endpoint accepts exactly one version: reusable endpoints refuse `v=2`, single-use endpoints refuse `v=1`.
- Lifetime is 1..900 seconds, as for v1.

## Components

### `framework-signed-url` (no database dependency)

- New single-use endpoint declarations: `once_get`, `once_numeric_get`, `once_slug_get`, each producing an abstract `('p,'i) once_endpoint` with the same name/path/policy validation as the reusable declarations. Discovery publishes them as protected routes with policy `signed_url_once`.
- `issue_once : 'p issuer -> ('p,'i) once_endpoint -> expires_in:int -> 'i -> (Safe_url.t, error) result` generates the `jti` and issues a `v=2` link.
- The existing reusable `route` accepts only reusable endpoints (type-level: `once_endpoint` is a distinct type).
- The v2 codec and the shared stateless verification (method, actual bound origin, exact path, decode, application-clock window, key selection, signature) live in a restricted, installed sublibrary `framework-signed-url.internal`, following the `framework-http.internal` precedent. It returns an abstract *verified single-use claim* (purpose, key id, `jti`, `exp`, endpoint input) with no public constructor. Ordinary application code that imports it is rejected by the compiler policy; the library is listed in `config/trusted-modules.md` and covered by negative compilation. Only `framework-signed-url-once` composes a claim with consumption.
- Token export: `issue_once` needs the `jti` wire form, available only through the privileged `Framework_crypto_bootstrap.token_to_wire`. Only `framework-signed-url.internal` imports it, once per issuance; the string goes only into the signed payload and URL and never reaches a public type. `issue_once` still returns only `Safe_url.t`. Inventoried with this justification and negative-compilation checked.

### `framework-signed-url-once` (new optional package)

Depends on `framework-signed-url`, `framework-db`, `framework-migrate`, `framework-crypto`, `framework-http`.

```ocaml
type store
val store : Framework_db.Postgres.pool -> slots:(string * int64) list -> (store, Framework_db.Error.t) result
(* read-only probe: every listed slot has a seeded gate row with a valid capacity *)

val route_once : 'p Framework_signed_url.verifier -> store ->
  ('p,'i) Framework_signed_url.once_endpoint ->
  ('i -> Framework_http.Http.response) -> (Framework_http.Http.route, error) result
```

*Implementation amendment:* the store maps reviewed purpose names to int64 gate slots, and `route_once` returns `Error Unregistered_purpose` when the verifier's purpose has no slot. The raw `consume` lives in the restricted `framework-signed-url-once.internal` library. The implemented interface is [`framework_signed_url_once.mli`](../../../lib/signed_url_once/framework_signed_url_once.mli); operator documentation is in [routing](../../routing.md#single-use-signed-links).

- There is no single-use route without a store, and no public constructor for a consumption receipt.
- The store package alone imports the persistence codec for its tables.

### Migration `create_signed_url_consumption`

Generated with `make:migration`, placed in `database/migrations/`, registered in the package's own test fixture and example (following the recovery and session-flash precedent), **not** in the demo manifest.

- `fw_signed_url_gate`: one row **per purpose**; `purpose` (key, the crypto purpose name, bounded text), `occupied` (count), `capacity` (check 1..65,536), `floor_ms` (database clock floor, epoch initial). *Amended:* the key is an int64 `slot`; `store` maps each purpose name to its slot, and `fw_signed_url_consumed` references `slot` instead of `purpose`. Per-purpose partitioning contains the blast radius of an abused issuance path: one purpose reaching capacity cannot starve the others.
- `fw_signed_url_consumed`: `purpose` (foreign key to the gate, RESTRICT), `digest` (unique, fixed 43-char base64url text), `expires_ms` (indexed with `purpose`).
- The framework migration creates the tables only. The application seeds one gate row per single-use purpose (recommended capacity 4,096) in its **own** reviewed migration through a typed helper exported by the package, so purposes and capacities are immutable migration history. `store` construction takes the list of purposes the composition will use and refuses (fails closed) any purpose without a seeded row.
- Digest: the provider's purpose-bound `Token.digest` of the imported `jti` (32 bytes, stored via `Token.digest_to_string`). No ad-hoc hash construction is added. The raw `jti` is never stored. Audience and key id are already bound by the signature; cross-audience collision would require equal 256-bit random values.
- Runtime role privileges: `SELECT, INSERT, DELETE` on `fw_signed_url_consumed`; `SELECT, UPDATE(occupied, floor_ms)` on the gate; no DDL, no other tables. Granted by the DBA/fixture, never by the migration DSL. Capacity changes and new purposes require a new application migration.

## Request flow (`route_once`)

1. **Stateless screening**, no database access: method, actual bound origin, exact path prefix, closed `v=2` decode, application-clock window (`iat <= now < exp`, `exp - iat <= 900`), key id in the verifier set, ML-DSA verify. All crypto runs outside any database checkout.
2. **Consumption transaction** (pool checkout 1 s, statement timeout 3 s):
   1. Lock the endpoint purpose's gate row; sample database time; refuse (rollback, 503) if below `floor_ms`; advance the floor.
   2. Refuse (rollback, 403) if `db_now >= exp`.
   3. Delete at most 8 rows of that purpose with `expires_ms <= db_now`, ordered by `expires_ms, digest`; decrement `occupied` by the affected count.
   4. If `occupied >= capacity`: 503; commit only the sweep and floor advance.
   5. Insert the digest; a unique conflict means replay: 403, committing only the sweep and floor advance. Otherwise increment `occupied`.

   *Amended:* an already-stored digest is reported as a replay before the capacity check, so a replay on a full slot is 403, not 503. `Replayed` and `Full` both commit the bounded sweep and floor advance and never a consumption row.
   6. Any affected-count anomaly or partial failure forces rollback (503).
3. **Only the confirmed outer commit `Ok`** constructs the internal consumption receipt and invokes the handler.
4. Responses keep `Cache-Control: no-store` and `Referrer-Policy: no-referrer`; denials are redacted.

## Outcomes

| Condition | Status | Database effect |
|---|---|---|
| Malformed / forged / wrong origin, path, method or version / unknown key / outside application-clock window | 403 | none: no checkout |
| Already consumed | 403, identical body to forgery | no consumption row; bounded sweep and floor advance commit |
| `db_now >= exp` | 403 | rolled back |
| Database clock below floor | 503 | rolled back |
| Store full after the bounded sweep | 503 | no consumption row; bounded sweep and floor advance commit |
| Pool busy, checkout/statement timeout, connection failure | 503 | none or rolled back |
| Commit outcome unknown | 503, never retried | consumed or not; the user requests a fresh link |
| Confirmed commit, then handler/writer failure or disconnect | handler outcome or no response | consumed |

A rolled-back `down` migration removes the tables; `store` construction then fails closed and single-use routes are not served.

No automatic retry, refund or re-admission exists. Recovery is current-state only: an authorized operator can compare `occupied` with the retained row count; a fresh link from the application is the user's path forward.

## Security properties

- Replay protection = signed 256-bit nonce + `UNIQUE(digest)` under a locked gate; independent of signature malleability.
- The provider digest is purpose-bound, so equal values under distinct purposes do not collide.
- v1 and v2 are mutually exclusive per endpoint; a reusable verifier cannot consume, a single-use route cannot skip consumption.
- PQ-default, no RSA: ML-DSA-65 signatures and the existing token digest, both through the existing provider. Loopback-only qualification as today. Token creation, export, import and digest run outside every database checkout.
- Links remain bearer capabilities; keep them out of logs, diagnostics and analytics.
- **Prefetch limitation (documented, accepted for this milestone):** mail security scanners, chat unfurlers and browser prefetch issue GETs and will consume a single-use link before the user does; the user then receives 403. Single-use links must not be delivered through prefetching channels, lifetimes should be short, and issuers should expect "already used" support cases. The GET-confirm → POST-consume variant is the deferred follow-up. This limitation is stated in `docs/routing.md` and in the `routing-03` evidence.
- **Issuance admission:** applications that issue single-use links on demand to unauthenticated callers must rate-limit issuance (for example with `framework-rate-limit`); per-purpose capacity bounds, but does not prevent, a flood.
- HEAD is refused by the router with 405 `Allow: GET` before stateless screening; other methods likewise never reach the database.
- Replay and forgery return identical bodies; a latency difference (database round trip) can distinguish them, which reveals nothing beyond what holding a valid link already implies.

## Testing and evidence

Each behavior change has a failing test first (repo rule), then focused and full gates.

1. **Codec** (`test/signed_url`): v2 issue/verify; v2 refused on reusable, v1 refused on single-use; tampering any signed field, `jti`, `once` or `v` refused; frozen v1 link fixture byte-identical; non-canonical `jti` refused.
2. **Store** (`test/signed_url_once`, owned disposable cluster via `test/with_postgres.py`): first use admitted / second 403; two independent processes race on one link with exactly one admitted; capacity with expired rows occupying slots, bounded sweep of at most 8, then 503 with no change; one purpose at capacity while another purpose still admits; unseeded purpose refused at `store` construction; backward database clock vs floor; `db_now >= exp` while the application clock accepted; **skewed-clock invariant**: a link whose row was swept (database time past `exp`) is refused even when the application clock is moved back so stateless screening passes; role grant matrix including denied DDL and foreign tables; migration up/down/reapply and checksum; only digests stored.
3. **Commit ambiguity:** reuse the owned commit-acknowledgement gate pattern (`test/account_commit_gate.py`): committed-but-unacknowledged consumption yields 503, handler not invoked, row visible on a fresh connection, next use 403; real pre-commit rollback as a separate control.
4. **Wire** (`test/signed_url/test_wire.py` extension or a sibling): first use 200, replay 403, tampered `jti` 403 and HEAD 405 (amended), the last two with zero database statements, storage unavailable 503, headers unchanged. Statements are counted independently of the code under test: the owned cluster runs with `log_statement=all` and the fixture counts runtime-role statements in the server log around each request; a valid first use is the positive control and must show the consumption statements.
5. **Boundary:** negative compilation for the restricted verification library and receipt construction; trusted-module inventory and policy checker updated; warnings 8/74 fatal; installed consumer of the new package in development and release profiles.
6. **Gates:** `framework-demo inspect --json` and `dune build @test/discovery`; `dune build @all`, `dune runtest --force`, `dune build --profile release @all`, `dune runtest --profile release --force` through the pinned switch. **Baseline:** on the current development host (macOS, Darwin 25) the untouched tree at `6fb5ef6` builds but `dune runtest --force` fails four pre-existing, environment-related cases (crypto PQ CLI library provenance against the dyld shared-cache `/usr/lib/libcrypto.46.dylib`, Cmdliner unknown-command wording, `v5_reader_floor` fixture drain, discovery fixture rename). The exact failure set is recorded before implementation; this feature's gate is "same pre-existing set, all new and focused tests pass". Investigating those failures is a separate first plan task, fixed only with their own failing-test evidence and never by weakening a test. Results report the full suites as not green on this host until resolved.
7. **Throughput:** record measured single-purpose consumption throughput (release profile, concurrency 8, owned cluster) in the verification record; serialized per-purpose gate locking is accepted, not optimized.
8. **Docs:** `docs/routing.md` single-use section, `docs/laravel-acceptance.md` and `config/laravel-acceptance.json` `routing-03` → `partial` with exact references, a verification record under `docs/verification/`.

## Out of scope

Transactional consume-with-business-writes, production/non-loopback origins, TCP database deployment, durable per-request outcome attribution, and changes to the reusable v1 behavior.

## Stress Test Results: single-use signed links

### Resolved Decisions
- Prefetch burn: accepted and documented for this milestone; GET-confirm → POST-consume deferred.
- Capacity DoS: capacity partitioned per purpose; on-demand issuance must be rate-limited.
- Gate lock contention: serialized per-purpose locking accepted; throughput measured and recorded.
- Package boundary: restricted `framework-signed-url.internal` sublibrary, consumed only by `framework-signed-url-once`.
- Clocks: application-clock screening plus database-clock authority with a monotone floor; skewed-clock invariant test added.
- Token export: only the restricted internal library imports the bootstrap token export, once per issuance, inventoried.
- Testing: independent server-log statement observer with positive control; gate against the recorded pre-existing failure set.
- (From code) HEAD refused before database access; `down` migration makes `store` fail closed.

### Changes Made
- Gate keyed by purpose, application-seeded via typed helper, `store` takes and validates its purpose list.
- Restricted internal sublibrary and token-export inventory made explicit.
- Added prefetch, issuance-admission, HEAD and timing notes; skewed-clock, per-purpose, HEAD and statement-observer tests; throughput record; baseline gate.

### Deferred / Parking Lot
- GET-confirm → POST-consume single-use variant (prefetch-safe).
- Transactional consume-with-business-writes.
- Production origins (blocked by `crypto-04` / `postgres-04`).
- Pre-existing host test failures (separate first plan task).

### Confidence Assessment
- Overall: High for the at-most-once loopback scope.
- Areas of concern: the prefetch limitation is a real usability hazard; the full suites are not green on this host until the baseline failures are resolved.
