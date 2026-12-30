# outbound-01: typed, endpoint-scoped post-quantum HTTP client — design

Date: 2026-12-20. Status: approved design (brainstorming), before implementation plan.
Acceptance item: `outbound-01` (config/laravel-acceptance.json). Related: `outbound-02`, `outbound-03` (out of scope), `crypto-04`, docs/grants.md (`external` class).
Governing documents: AGENTS.md; docs/superpowers/specs/2026-12-03-post-quantum-security.md (the qualified profile); docs/superpowers/specs/2026-12-03-ocaml-framework-security-contract.md (lines 52, 106, 108; threat rows 32, 143).

This design makes no Laravel parity or production-readiness claim.

## User decisions (2026-12-20, verbatim choices)

| # | Question | Answer |
|---|---|---|
| D1 | TLS scope | "Strict PQ only (Recommended)" — only the qualified profile; incompatible endpoints (including today's public APIs) are refused with a clear error. No classical or hybrid tier. |
| D2 | TLS architecture | "Helper process (Recommended)" — a reviewed C helper per connection owns OpenSSL; OCaml validates and resolves, the helper connects to the checked IP, enforces the profile and relays plaintext over pipes. |
| D3 | Plain HTTP | "HTTPS only (Recommended)" — every endpoint, including internal ones, uses the qualified PQ TLS profile. |
| D4 | Trust roots | "Per-endpoint roots (Recommended)" — each endpoint names its own ML-DSA-65 root file via operator configuration; checked by algorithm, never shared. |
| D5 | Address rule | "Class-bound (Recommended)" — external endpoints reach public addresses only; internal endpoints reach only their declared ranges under a separate grant; every resolved address checked; no re-resolve. |
| D6 | Redirects and retries | "Off by default, both opt-in (Recommended)". |
| D7 | Production grants | "Include it (Recommended)" — outbound-01 supplies the reviewed `external` effect constructor. |

## 1. Architecture and components

- **`lib/outbound` (public package, e.g. `framework.outbound`)** — the only application-facing way to make outbound HTTP calls. There is no URL-string API and no general fetch helper.
- **Endpoint declarations** — compiled values in application code, registered explicitly (like routes/commands). Each fixes:
  - name (unique, stable identifier);
  - class: `External` (public addresses only) or `Internal of address ranges` (separate grant);
  - scheme `https` only; exact host — always a DNS name, normalized, never an IP literal, for both classes (S4); exact port;
  - allowed methods; path prefix;
  - credential-bearing header names (in addition to the always-secret Authorization, Cookie, Proxy-Authorization);
  - limits: max request body, max response head bytes and header count, max response body;
  - timeouts: resolve, connect, handshake, per-read idle, total;
  - redirect policy (default: refuse) and retry policy (default: none);
  - max concurrent calls.
  Registered endpoints appear in `framework-demo inspect --json` and `capabilities --json` (schema update and discovery tests follow the existing schema rules).
- **Operator configuration** (never code) supplies, per endpoint name, the path of an ML-DSA-65 root file and, optionally, an ML-DSA-65-signed CRL file. Both are read and validated **once at startup** (S1, S2): root SPKI and self-signature ML-DSA-65 (RSA, ML-DSA-44 or any other algorithm refused); CRL signed by that root with ML-DSA-65 and current. The exact bytes and their SHA-256 digests are kept in memory; the helper receives the bytes over its pipe, never a path. Changing a root or CRL requires a restart. A missing, unreadable, non-ML-DSA-65, stale or badly signed item disables that endpoint only; inspect reports each endpoint's root digest, CRL state (`crl:<digest>` or `no revocation`) or its fixed disabled reason. No online revocation (OCSP) lookups.
- **`lib/outbound_pq/native/client.c`** — a reviewed C helper process:
  - built against the pinned static OpenSSL 3.5.10 like `lib/http_pq/native/server.c` (same provenance rules, docs/http-pq.md);
  - reuses `lib/db_pq/native/cert_policy.h`. The hard-coded ALPN `"postgresql"` becomes a parameter; the PostgreSQL callers pass `"postgresql"` and behaviour there is unchanged (existing tests must stay green); the HTTP client passes `"http/1.1"`;
  - one helper per connection; connects to the already-checked IP and port; sets SNI and hostname verification; requires the full qualified profile and the endpoint's root; relays plaintext over pipes;
  - gets a row in `config/trusted-modules.md` with its limits and evidence.
- **HTTP/1.1 only**, one request per connection (no keep-alive pooling), no content-encoding decoding in this milestone. A per-endpoint semaphore bounds concurrency; process-wide caps bound DNS resolutions in flight and running helpers (S5). A resolution that times out keeps its slot until its system thread really returns. A call that cannot get a slot fails immediately with `Overloaded`.
- **Helper launch** (S6) — the helper is started by its absolute installed path, and its digest is checked against the build-time record (as for the `lib/http_pq` helper). It runs with an empty environment plus a fixed allow-list; proxy variables (`HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `NO_PROXY`, any case) are never passed or honoured.
- **Production grants** — an outbound call is a declared `external` effect. In production it requires a single-use operator grant of class `external` (lifetime at most 15 minutes, per docs/grants.md). This is the "reviewed external-effect constructor" docs/grants.md:328-329 waits for. Scope (S3): a grant is consumed by admitting **one command run**; it lists the endpoints that run may call; every call, retry and redirect hop is checked against that list (a redirect to a declared but unlisted endpoint fails `Grant_refused`); no call may start after the grant expires.

## 2. Data flow and limits

1. **Admission** (no network yet). Typed request:
   - method from the endpoint's allowed set;
   - relative path under the prefix; refuse `..` segments, encoded separators (`%2f`, `%5c`), NUL/control characters;
   - query parameters and headers; refuse Host, hop-by-hop headers (Connection, Keep-Alive, Transfer-Encoding, TE, Trailer, Upgrade, Proxy-*), and any CR/LF in names or values;
   - bounded body.
   In production the grant check happens here.
2. **Resolution** — `Eio.Net.getaddrinfo` under the resolve deadline. Every returned address is classified:
   - external endpoints refuse loopback, RFC 1918 private, link-local, CGNAT (100.64/10), cloud metadata (169.254.169.254, fd00:ec2::254), multicast, reserved, unspecified, documentation and benchmarking ranges, unique-local IPv6, and IPv4-mapped / NAT64 (64:ff9b::/96) / 6to4 (2002::/16) addresses embedding any of those;
   - internal endpoints accept only addresses inside their declared ranges.
   If any returned address is refused, the whole call is refused (`Address_refused` with category). One checked address is used; the host is never re-resolved within the call.
3. **Connection** — the helper is spawned under the call's Eio switch with address, port, hostname, ALPN and root path as fixed arguments and a minimal environment. It connects to exactly that address, completes the handshake under the handshake deadline and, before any application bytes, writes either a fixed "profile ok" record (TLS 1.3, TLS_AES_256_GCM_SHA384, MLKEM768, ML-DSA-65 peer signature, not resumed, no early data, chain validated against the endpoint root with ML-DSA-65 throughout) or a fixed refusal reason.
4. **Exchange** — OCaml writes the request; a bounded HTTP/1.1 response parser accepts `Content-Length` or chunked bodies, enforces head size, header count and body limits, a per-read idle timeout and the total deadline. 1xx handling limited to ignoring 100 Continue. Ambiguous framing is `Malformed_response`: both `Content-Length` and `Transfer-Encoding`, more than one `Content-Length` value (even if equal), any transfer coding other than a single final `chunked`, chunk-size overflow, or bytes after the declared end (S7).
5. **Redirects** (only if the endpoint allows them) — statuses 301, 302, 303, 307, 308 only; the target must be a URL whose scheme/host/port/path match another *declared* endpoint (or the same one); steps 1–4 run again in full (including grant scope for the target endpoint); hop limit; credential headers dropped when the origin changes; 303 becomes GET without a body.
6. **Retries** (only if the endpoint allows them) — only for idempotent methods (GET, HEAD, PUT, DELETE, OPTIONS) or requests carrying an explicit idempotency key; only after a connection/handshake failure before any response bytes, or a declared retryable status; fixed attempt budget; jittered backoff; one total deadline covering all attempts.
7. **Cancellation** — caller-fiber cancellation or any deadline ends the switch: the helper is killed and reaped, pipes are closed; no process survives.

## 3. Errors, redaction and boundaries

- **Closed typed errors** with fixed reasons, no free-form text from the network:
  `Endpoint_unknown`, `Endpoint_disabled of reason`, `Overloaded`, `Method_not_allowed`, `Path_refused`, `Header_refused`, `Body_too_large`, `Grant_required`, `Grant_refused`, `Resolve_failed`, `Address_refused of category`, `Tls_refused of reason` (`wrong_name`, `untrusted_root`, `issuer_algorithm`, `rsa_or_classical`, `version`, `group`, `cipher`, `resumption`, `early_data`, `helper_failed`), `Timeout of phase` (resolve, connect, handshake, idle, total), `Response_too_large`, `Malformed_response`, `Redirect_refused of reason` (`not_allowed`, `undeclared_target`, `hop_limit`, `bad_status`), `Retry_exhausted of last_cause`, `Outcome_unknown`, `Cancelled`.
- **`Outcome_unknown`** — a non-idempotent request without an idempotency key that may have reached the server (bytes written, no complete response). Never retried, mirroring the database `commit_unknown` rule.
- **Untrusted content** — response bodies and headers are data. They never grant authority or change behaviour beyond the documented redirect handling.
- **Redaction** — credential headers (endpoint-declared plus Authorization, Cookie, Proxy-Authorization) are held in a secret type; errors, logs, discovery output and failure reports never contain them; request/response bodies are never logged. A sentinel test proves seeded secrets never appear in any output.
- **Boundaries** — application code cannot reach raw sockets, DNS, the helper or a URL-string API; the existing policy checker is extended and negative-compilation tests prove refusal. Only `lib/outbound` may spawn the helper. The helper's outputs to OCaml are the fixed status record and relayed bytes; its logs contain no peer data.
- **Fail closed at startup** — if the OpenSSL build or provider cannot enforce the profile, every endpoint is refused at startup.
- **No RSA anywhere**, no classical or hybrid fallback, and no configuration switch that loosens the profile.
- **Documented limits** (S6): the SNI hostname is visible on the network (no Encrypted Client Hello); certificate and CRL validity depend on the system clock.

## 4. Testing and evidence

All tests are local; nothing contacts the internet. Certificates are generated per test in a temporary directory; disposable RSA/X25519/hybrid/ML-DSA-44 peers exist only in that directory and only for negative controls (consistent with Amendment 9 of the container-hosts spec).

- **PQ TLS fixture** — a loopback server based on the existing `lib/http_pq` PQ helper, serving fresh ML-DSA-65 certificates. Positive control: compliant GET and POST succeed and the status record shows the full profile.
- **TLS negatives** (each its own fixed reason): wrong hostname; untrusted root; mixed-issuer chains (ML-DSA-65 leaf under RSA or ML-DSA-44 root); RSA leaf; TLS 1.2-only; X25519-only; hybrid-only; wrong suite; mldsa44; server attempting resumption; handshake stall.
- **Address tests** — a test-only resolver substitution: every refused category for external endpoints; mapped/NAT64/6to4 tricks; mixed public+private answers refused as a whole; internal endpoints in and out of their ranges; proof of no second resolution. One real `getaddrinfo` loopback test exercises the production path.
- **HTTP and limit tests** — oversized head/body/header count; malformed chunked encoding; slow-sending server (idle and total timeouts); CRLF injection; Host and hop-by-hop overrides; path traversal and encoded separators.
- **Redirect and retry tests** — refused by default; undeclared target; hop limit; credential stripping across origins; 303 → GET; retries only for idempotent/keyed requests; `Outcome_unknown` for a possibly-delivered POST, never retried; budget and total deadline.
- **Cancellation and concurrency** — cancel mid-handshake and mid-body leaves no helper (process-tree check); the per-endpoint concurrency bound holds under parallel calls.
- **Grant and discovery** — production refusal without an `external` grant; grant for another endpoint refused; expired or reused grant refused; endpoints listed in inspect/capabilities (schema-valid).
- **Policy and compilation** — negative-compilation tests for raw network/DNS/helper/URL-string access from application code; trusted-modules row; the PostgreSQL certificate-policy tests stay green after the ALPN parameterization.
- **Redaction sentinel** across logs, errors and discovery output.
- **Stress-test additions** — root/CRL swapped on disk after startup has no effect; revoked leaf refused with a CRL, stale or mis-signed CRL disables the endpoint; grant scope across retries and redirects; IP-literal endpoint declarations rejected at registration; `Overloaded` at both caps, including a hung resolver keeping its slot; helper digest mismatch and a planted `HTTPS_PROXY` both refused or ignored; ambiguous response framing refused.
- **Measurements** (PQ spec line 27) — dev and release: helper start time, handshake time and size, CPU per call and throughput at the caps, recorded in the evidence; the docs state the expected limit and that connection reuse is future work.
- **Gates** — behaviour-changing security tests written RED before the fix; every task verified in dev and release; the release runtest also on a fresh `git archive` copy (no `.git`); warnings 8/74 remain errors. Evidence recorded in `docs/verification/outbound-01-<date>.md`.

## Out of scope

- outbound-02 (reviewed process runner) and outbound-03 (shared test doubles with recorded calls) — separate items. outbound-01 exposes only the test resolver seam its own tests need.
- Keep-alive pooling, HTTP/2, content-encoding decoding, proxies, client certificates (mTLS) — not in this milestone; any later addition needs its own design.
- Any public internet provider without the qualified profile — refused by design (D1).

## Acceptance mapping (outbound-01 text)

| Acceptance clause | Where |
|---|---|
| typed, endpoint-scoped | §1 endpoint declarations, no URL-string API |
| bounded request, body and response | §2 steps 1 and 4 |
| DNS/IP and redirect checks | §2 steps 2 and 5 |
| qualified TLS profile | §1 helper, §2 step 3, D1/D4 |
| timeouts, cancellation, concurrency | §2 steps 2–4 and 7, §1 semaphore |
| explicit idempotent retries | §2 step 6, `Outcome_unknown` |
| tests: invalid/private targets, redirects, redaction, incompatible peers, downgrade rejection | §4 |

## Stress Test Results: outbound-01 design (2026-12-20)

### Resolved Decisions (all six branches: "Agree" to the recommendation)
- S1 Root files: read and validated once at startup; bytes and digest kept in memory and handed to the helper over its pipe; restart to change; inspect shows the digest.
- S2 Revocation: optional per-endpoint ML-DSA-65-signed CRL, read at startup, enforced by the helper; stale or mis-signed disables the endpoint; otherwise inspect shows `no revocation`; no OCSP.
- S3 Grant scope: one command run per grant; the grant lists endpoints; every call, retry and redirect hop is checked; nothing starts after expiry.
- S4 Endpoint hosts are DNS names only, for both classes; no IP literals.
- S5 Process-wide caps on DNS resolutions in flight and running helpers, typed `Overloaded`; measured costs recorded in dev and release.
- S6 Helper started by absolute path with digest check; empty environment plus allow-list, proxy variables ignored; SNI visibility and clock dependence documented as limits.

### Changes Made
- §1 operator configuration, host rule, concurrency caps, helper launch and grant scope rewritten; §2 step 4 framing strictness; §3 `Overloaded` error and documented limits; §4 stress-test tests and measurements.
- S7 (added by the self-review pass, tightening only): ambiguous HTTP response framing is refused as `Malformed_response`.

### Deferred / Parking Lot
- Keep-alive pooling and HTTP/2 (would cut per-call process and handshake cost).
- Encrypted Client Hello.
- Raw IP-literal endpoints (would need IP-SAN identity checking — own design).
- Online revocation (OCSP).

### Confidence Assessment
- Overall: High for the security model; Medium for throughput until the measurements exist.
- Areas of concern: per-call process plus full PQ handshake cost; operators must provision ML-DSA-65 PKI and names for internal services; no public API is reachable until providers support the profile.

## Amendment 1 (2026-12-20): user answers to the plan's open items U1–U6

Verbatim user choices (U1–U5); U6 decided by the controller (test-only, no security latitude).
- U1 Grant endpoint list: "Command-line options (Recommended)" — commands take `--outbound <name>` and `--outbound-internal <name>`; the existing `framework.grant.v1` already binds the exact argv, so the grant fixes the endpoint list. No grant format change.
- U2 Runtime trust state: "New outbound:status (Recommended)" — `inspect`/`capabilities` stay compiled-only and show endpoint declarations; a new offline `outbound:status --json` reads operator configuration and reports each endpoint's root digest, CRL state (`crl:<digest>` / `no revocation`) or fixed disabled reason. This supersedes the §1 sentence placing that state in inspect.
- U3 TLS reasons: "Add reasons + crafted peers (Recommended)" — the closed `Tls_refused` list gains `revoked`, `alpn` and `peer_aborted`, plus a connect-failure outcome. Real non-compliant peers (RSA leaf, X25519-only, hybrid-only, wrong suite, ML-DSA-44) are expected to yield `peer_aborted`; crafted ServerHello peers prove the distinct `version`, `group`, `cipher` and `resumption` reasons.
- U4 PostgreSQL regression after the ALPN parameterization: "Container rerun (Recommended)" — rebuild the Linux container stages and rerun the container-host postgres-02 and postgres-04 checks after Task 1; results recorded per the container-hosts records discipline (records-only commit last).
- U5 External constructor reach: "Demo + audit command (Recommended)" — only the demo registry and `Framework_audit_command` get the external constructor; generated starters and the scheduler keep refusing `external` in production until separately reviewed.
- U6 Test fixture (controller): the `lib/http_pq` helper is mutual-TLS only, so the PQ TLS fixture is a derived, test-only server without client authentication, built from the same pinned OpenSSL; it never ships.

## Amendment 2 (2026-12-21): internal range limits

User choice: "Limit both (Recommended)". Internal endpoint ranges wider than /8 (IPv4) or /32 (IPv6) are refused at declaration. Cloud metadata addresses (169.254.169.254 and fd00:ec2::254) are always refused, including inside a declared internal range. This supersedes the plan interpretation that internal endpoints accept metadata addresses inside declared ranges.

Controller clarification (2026-12-21, within the user's Amendment 2 intent, re-review finding I-A): an IPv6 range that overlaps an IPv4-embedding prefix (`::/96`, `::ffff:0:0/96`, `::ffff:0:0:0/96`, `64:ff9b::/96`, `64:ff9b:1::/48`, `2002::/16`) is refused at declaration, so the /8 IPv4 limit cannot be bypassed through IPv6; IPv4-embedded answers are checked against IPv4 ranges by their embedded address. The always-refused metadata set also includes Alibaba Cloud's 100.100.100.200 and every embedded form (IPv4-compatible, mapped, NAT64 well-known and local-use, 6to4) of a metadata IPv4 address.

Controller clarification 2 (2026-12-21, Task 3 fix round 4): exactly `::1/128` may be declared as an internal range (the only exception to the IPv4-embedding overlap refusal); `::1` is never unwrapped to IPv4, so a dual-stack `localhost` answer needs both `127.0.0.0/8` and `::1/128` declared or it is refused whole. Internal ranges overlapping `0.0.0.0/8` are refused at declaration, and any internal answer whose dialled IPv4 (plain or unwrapped) is in `0.0.0.0/8` is refused. Documented limit: network-specific NAT64 prefixes (RFC 6052), Teredo and ISATAP embeddings are not detectable from the address; the operator's egress firewall remains a separate boundary.

## Amendment 3 (2026-12-23): two connection and helper error codes

User choice: "Add two codes (Recommended)". The closed error list in §3 gains `Connect_failed` (`connect_failed`: the server refused the connection or could not be reached; this is the connect-failure outcome of Amendment 1, U3) and `Helper_broken` (`helper_broken`: the helper process itself failed). `Tls_refused helper_failed` remains only for a refusal the helper itself reported. `Outcome_unknown` takes precedence over both. The exact mapping is the plan's execution amendment E10.

## Amendment 4 (2026-12-25): no request body from internal to external by redirect

User choice: "Refuse it (Recommended)". A redirect from an `Internal` endpoint to an `External` one is refused (`redirect_refused:not_allowed`) when the next request would carry a body. Redirects without a body, and redirects between endpoints of the same class, still follow §2 step 5. A redirect from an `External` endpoint to an `Internal` one is always refused (plan amendment E11).

## Amendment 5 (2026-12-25): the crafted resumption peer

Controller decision, made under the user's instruction to decide without asking; it changes one expectation of Amendment 1, U3. A crafted ServerHello that selects a PSK is refused with `tls_refused:helper_failed`, not with a distinct `resumption` reason, because OpenSSL refuses the unsolicited extension itself. The connection is closed with a fatal alert and no request byte is sent. The refusal is retryable before the write, only for an idempotent or keyed request and within the endpoint's budget (measured with `attempts=3`: 3 connections for a GET, 3 for a keyed POST, 1 for an unkeyed POST). Reasons and rejected alternatives are in the plan's execution amendment E14.
