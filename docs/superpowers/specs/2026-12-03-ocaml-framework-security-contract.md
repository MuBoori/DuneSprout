# OCaml framework security contract

Date: 2026-12-03

Status: Required contract; baseline enforcement has begun. Full compliance is not established. See [implementation evidence and gaps](../../security-status.md).

Parent: [Full-stack architecture](2026-12-03-ocaml-full-stack-framework-design.md).

## Objective and scope

The user requires secure defaults, modeled invalid states excluded by types wherever feasible, low CPU/memory overhead, and explicit auditable exceptions for insecure operations. This document defines what the proposed framework must enforce and how those claims will be verified.

The threat model covers untrusted HTTP input, malicious accounts, tenant/resource boundary violations, hostile remote responses, accidental unsafe application code, and known vulnerable dependencies. Compiler/runtime defects, an administrator replacing the build policy, malicious native dependencies, or a compromised host remain outside guarantees made by application types. Dependencies, PPX rewriters, code generators, and build scripts are part of the trusted supply chain. Untrusted plugins need separate process/OS isolation.

Four layers work together: OCaml's safe subset and compiler checks; restricted typed framework interfaces; a mandatory build-policy checker; and runtime/OS enforcement. A program merely compiling as OCaml does not establish this contract. A compliant release must pass the supported build and deployment checks.

## Protection matrix

| Threat | Required protection | Guarantee boundary |
| --- | --- | --- |
| Buffer overflow | Checked array/string/bytes access; ban unsafe primitives and `-unsafe` | Bounds checks occur at runtime; native code and runtime/compiler defects remain in the trusted base |
| Use-after-free | GC-managed ordinary OCaml values; audited ownership for native resources | Memory safety does not prevent use-after-close of files, sockets, or database handles |
| Null pointer dereference | Optional values use `option`; abstract constructors exclude invalid representations | Missing-value exceptions and nulls in native bindings still need handling |
| Type confusion | Static types and opaque interfaces; forbid `Obj`, untyped deserialization, and unapproved FFI | Native implementations and compiler/runtime correctness are trusted |
| SQL injection | Abstract parameterized queries; runtime data never forms SQL syntax | Typed result decoding alone is insufficient; privileged SQL definitions remain reviewable |
| XSS | Context-safe rendering, URL validation, restricted raw output | Trusted scripts, DOM code, sanitizer quality, and deliberate exceptions need review |
| Broken access control | Explicit route policy and typed authorization witness for protected operations | Policy correctness, live ownership, tenant boundaries, and revocation are runtime concerns |
| Sensitive data leakage | Classification wrappers, restricted serializers/loggers, explicit release of data | No claim of complete information-flow, side-channel, or whole-process confidentiality proof |
| Missing validation | Typed request schemas and private smart constructors | Values are checked at runtime before validated types can be obtained |
| Mass assignment | Separate request/persistence types and explicit writable fields | Business rules and database constraints remain necessary |
| CSRF | Mandatory checks on cookie-authenticated state-changing routes, safe-method semantics | Cookie/Origin/CSRF-token validation is runtime work |
| SSRF | Narrow endpoint capabilities, checked resolution/connect/redirect handling, egress restrictions | DNS and network state are dynamic; strings with a URL type are insufficient |
| Path traversal | Directory capabilities, validated relative paths, confined filesystem operations | Symlinks and concurrent path changes require enforcement during the actual operation |
| Command injection | No shell; fixed executable capabilities, typed argv, option validation | An executable can interpret dangerous arguments even without a shell |
| Race conditions | Immutable cross-domain messages, ownership conventions, locks/atomics and DB transactions | Partial protection; business races and authorization races require tests and runtime coordination |
| Denial of service | Bounded admission, sizes, concurrency, deadlines, and process budgets | Runtime protection; cooperative cancellation is not a hard CPU/memory sandbox |
| Vulnerable dependencies | Pinned inventory, advisory scans, native/toolchain audits, release gates | Known-issue coverage is incomplete; a clean scan is not proof of absence |

The OCaml manual describes checked-access compiler behavior and explicitly exposes unsafe operations; it also documents that `Marshal.from_*` does not provide type-safe decoding. These restrictions must extend beyond banning just one spelling of `Obj.magic`. [Compiler options](https://ocaml.org/manual/5.4/comp.html), [Obj](https://ocaml.org/manual/5.4/api/Obj.html), [Marshal](https://ocaml.org/manual/5.4/api/Marshal.html)

## Mandatory coding restrictions

| Restriction | Enforcement design | Trusted exception boundary |
| --- | --- | --- |
| Ban `Obj.magic` and equivalent representation manipulation | Deny application references to `Obj`, unsafe casts, all `Marshal` operations, and `Stdlib.input_value`/`Stdlib.output_value`; inspect resolved symbols | Versioned, audited compiler/runtime/vendor internals only; no application cast or representation-serialization escape hatch by default |
| Ban unchecked array operations | Deny unchecked array/bytes/string/bigarray operations, unsafe ownership conversions, and `-unsafe` in effective build flags | Narrow internal adapter exceptions require documented preconditions and tests |
| Restrict C bindings | Deny application `external` declarations, Ctypes, foreign stubs, arbitrary object files, and dynamic loading | Explicit native-library allowlist with source/version, ownership, domain-safety, and vulnerability review |
| Reject non-exhaustive matching | Enable and make warning 8 fatal in every profile; do the same for warning 74 where supported | Scoped reviewed suppression only; security state machines use explicit constructors rather than permissive wildcard fallbacks |
| Restrict raw SQL | Repository-only executor accepts abstract query values, not strings; query declarations accept approved static literals | Reviewed repository/query modules and migration tools; no user input interpolation or executor re-export |
| Restrict shell execution | Reject direct process APIs including shell helpers and raw Eio/Unix launchers | Per-executable typed adapter capability; generic shell execution has no default grant |
| Restrict direct filesystem access | Reject ambient Stdlib/Unix filesystem calls and unrestricted Eio paths | Bootstrap grants directory-scoped read/write interfaces to explicit adapters |
| Restrict outbound networking | Reject raw socket, HTTP client, DNS, and unrestricted Eio network access in applications | Named endpoint capabilities; database connections and mail transports have separate scoped grants |
| Require explicit public routes | Route constructors require `public` or a named protected policy; emit a reviewable route manifest | Public declaration is visible and intentional; it does not implicitly disable CSRF or input limits |
| Require dependency auditing | Every build graph change and release produces an inventory and audit report | Per-advisory/source coverage exceptions with owner, rationale, expiry, and compensating controls |

The pinned compiler configuration must enable warnings as well as mark them fatal; marking a disabled warning fatal alone does not help. Do not freeze flags for an unspecified compiler version: generate and verify the supported warning set. Local attributes or build rules that disable required checks are themselves policy violations. [OCaml warnings](https://ocaml.org/manual/5.4/comp.html)

## How the build enforces the restrictions

`framework-policy` is a required build tool, not a proposed regex convention. It checks resolved typed compiler trees after approved PPX expansion, declarations and exports, module dependencies, effective compiler/linker flags, and generated code. It follows module aliases and checks first-class module/interface escapes. Ambiguous restricted access is rejected or requires a recorded exception; hiding a forbidden function behind a helper name must not make it acceptable.

Ordinary application code imports restricted facades; trusted bootstrap and adapter code obtain the broader capabilities. The checker prevents imports of raw database/HTTP/rendering internals and ambient filesystem/process/network APIs, including standard-library access through alternate paths. It also rejects representation serialization such as `Marshal.to_string`, `Marshal.to_bytes`, `Marshal.to_buffer`, and `Stdlib.output_value`; typed abstraction alone cannot stop these functions from serializing hidden fields. Each facade is usable without a direct dependency on its underlying adapter. Newly added dependencies and code generators need review before their interfaces can enter the approved application surface.

This requires a compiler-version-specific implementation and bypass tests before the framework can advertise enforced restrictions. OCaml does not have a built-in effect system that forbids arbitrary I/O in a normal function, and hiding a module in documentation is not enforcement. A modified compiler, malicious dependency, disabled build gate, or privately rebuilt artifact can invalidate the assurance. A release attestation records source, dependencies, policy version, exceptions, and the artifact digest so deployment can require an approved build.

The policy tool runs at build time. CI verifies both the ordinary and optimized release profiles. Runtime code does not traverse source-policy metadata per request.

## Typed states, authorization, and data classification

Represent application states with variants, opaque types, and smart constructors. Separate unparsed input, validated commands, authenticated principals, resource-authorized operations, and public response values. Model only states the application actually needs; types cannot encode every changing external fact.

Conceptual flows, not implemented APIs:

```text
Untrusted bytes -> bounded schema validation -> Create_user command
Credentials -> runtime verification -> authenticated principal
Principal + action + resource + tenant -> runtime policy -> authorized resource
Authorized command -> transaction -> updated domain state
Classified domain data -> approved projection -> public response DTO
```

Authorization witnesses have private constructors and carry the actual resource identity and scope. Protected repositories consume the authorized resource directly, rather than accepting an unrelated ID alongside a generic permission token. Where a separate ID must be accepted, verify equality. Witnesses are not serialized, placed in durable jobs, or reused as permanent grants; a worker evaluates its own service/user policy when the job runs.

OCaml does not enforce linear use or request lifetimes for arbitrary values. Scope/expiry checks and transaction-bound revalidation remain necessary even with phantom/generative types. For sensitive writes, perform the relevant authorization predicate and mutation in the same transaction using appropriate row locking or conditional SQL. Define revocation ordering explicitly; a previously authorized snapshot must not silently authorize a later unrelated write. Deny by default, and check policies for every protected request and operation. [OWASP authorization](https://cheatsheetseries.owasp.org/cheatsheets/Authorization_Cheat_Sheet.html)

Public response records are distinct from domain/persistence records. `Secret` and `Personal` wrappers expose no implicit printer or generic JSON serializer. `Secret` values cannot be downgraded by a polymorphic unwrap function; approved adapters receive a narrow operation such as password verification or token delivery. Declassification of personal data requires an explicit projection with audience/purpose and an authorization context. Template and telemetry adapters receive only permitted fields.

Require reviewed field-specific codecs at persistence, job, and response boundaries. For example, `Marshal.to_string secret []` would bypass an opaque wrapper if allowed, so the policy checker must reject it and all equivalent representation serializers. This restriction applies to approved helpers and generated code too; dependency adapters that need representation access are explicitly trusted and cannot re-export it to applications.

This catches accidental flows through approved APIs, not all possible information leakage. Misclassification, derived strings, implicit control flow, memory dumps, and third-party logging remain review concerns. A garbage-collected string is not guaranteed to be zeroized; minimize secret copies and retention without claiming secure erasure. Logs, traces, exception messages, job payloads, and URLs all belong in the data-flow review.

## SQL and rendering contracts

The normal database API accepts an opaque query plus separately encoded parameters. Static query declarations are checked to be literal definitions in approved modules; a narrow typed builder may compose approved operators and schema identifiers. Parameterized values never become SQL syntax. Dynamic columns, table names, and ordering come from closed enums or separately reviewed constructors, not user strings. Stored procedures and embedded dynamic SQL need review too. [OWASP SQL injection](https://cheatsheetseries.owasp.org/cheatsheets/SQL_Injection_Prevention_Cheat_Sheet.html)

In a compliant application, only designated reviewed repository modules and trusted framework adapters can define queries or obtain an executor/connection. Controllers, jobs, and application services receive repository operations plus an opaque unit-of-work context for composing transactions; that context exposes no query execution or raw handle. Repository interfaces classify each operation as intentionally public, service-scoped, or resource-authorized and require the corresponding capability. Query definitions, executors, and closures that re-export unrestricted execution authority cannot cross that boundary. The build manifest and policy checker enforce these module/export restrictions; repository correctness and policy predicates remain review/test obligations. Standalone use of the lower-level database library does not automatically satisfy the full framework security contract.

Schema/SQL semantic validation against a migrated test database is separate from injection prevention. DDL authority is absent from web/worker credentials. Tenant predicates and authorization checks must be enforced in repositories/transactions; SQL parameterization does not provide access control.

The view facade exposes escaped text, safe attributes, validated URLs, and typed elements. It excludes raw markup, untrusted event-handler attributes, and arbitrary script/style interpolation. The same output policy covers HTML response helpers, not only templates; applications must not bypass it with `Response.html user_string`. Trusted script assets and CSP nonces are explicit. Sanitized rich HTML carries a type tied to the sanitizer policy/version; source typing alone does not sanitize it. Upload/download APIs set safe content types/disposition and do not serve user-controlled HTML as trusted application content.

Security middleware is composed by the kit before application routes; the supported public registration API does not allow replacing the protected pipeline. Cookie-bearing mutation routes receive CSRF validation even when declared public, such as login. Exceptions for machine endpoints must declare their alternative authentication and actual cookie behavior. SameSite alone is insufficient, and wildcard credentialed CORS is rejected.

## Network, filesystem, and process capabilities

Outbound clients require named endpoint policies: allowed scheme, exact host/port rules, HTTP methods, credential scope, request/response limits, and timeouts. No arbitrary URL-fetch helper is exported. Default external endpoints use HTTPS; internal service endpoints require distinct intentional grants.

At connection time, normalize the URL, resolve and validate addresses including IPv4/IPv6 forms, reject forbidden destinations, and connect to the validated address while checking TLS against the intended hostname. Do not let the HTTP client independently re-resolve after the check. Redirects are disabled by default; enabled redirects repeat validation and strip credentials across origins. Connection reuse, proxy configuration, DNS changes, metadata/link-local/loopback/private ranges, and response decompression limits are part of the adapter's test contract. Egress firewall/proxy policy provides an independent boundary. Typed endpoint handles require these runtime checks. [OWASP SSRF](https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html)

Filesystem clients receive an explicit root capability, access mode, and operation set. Path constructors reject traversal, absolute paths, malformed encodings, and unsafe platform forms. Actual opens/creates/renames enforce containment relative to trusted directory handles and a defined symlink policy, preventing validate-then-open races. A string-prefix check or standalone `realpath` check is insufficient. If the platform adapter cannot enforce a required operation safely, it rejects that operation. Uploads use server-generated names and separate storage roots; original names are display metadata. The Eio path abstraction is a candidate foundation whose backend behavior must be qualified. [Eio paths](https://ocaml-multicore.github.io/eio/eio/Eio/Path/index.html)

Process APIs expose individual operations such as mail delivery, not `run string`. Each trusted adapter fixes an executable and approved options, validates values according to that program's grammar, handles option termination where supported, supplies a minimal environment/cwd, closes unrelated descriptors, and bounds runtime/output. Avoiding a shell does not prevent argument/option injection. A local MTA receives only its narrow capability, with recipients and headers validated. [OWASP command injection](https://cheatsheetseries.owasp.org/cheatsheets/OS_Command_Injection_Defense_Cheat_Sheet.html)

Production services run with minimal OS privileges, writable roots, and egress grants. These controls constrain the application process; capability types alone cannot contain malicious native code already running within it.

## Races, denial of service, and overhead

Use immutable messages across domains; keep mutable request state and borrowed database handles local. Locks/atomics protect genuinely shared state. Database constraints, transaction isolation, conditional updates, and idempotency keys protect business invariants. Eio's scheduling does not eliminate interleaving at I/O boundaries. OCaml's memory model provides memory-safety properties under its documented conditions, not correct authorization, balances, or queue behavior. [OCaml memory model](https://ocaml.org/manual/5.4/memorymodel.html)

Bound headers, bodies, multipart uploads, parser depth, collection cardinality, decompressed bytes, database result sizes, pagination, queue payloads/attempts, concurrent requests, pending admissions, database checkout wait, outbound requests, and expensive password work. Include slow-client deadlines and database statement/lock timeouts. Admission happens before expensive parsing or authentication work wherever possible. Security-critical resource failures deny the operation, with overload responses where appropriate.

Per-request wall-clock deadlines are not hard allocation/CPU quotas. Eio cancellation cannot interrupt every loop/native call. Worker/process isolation plus OS resource limits and supervision is required for hard containment. Do not promise reliable recovery from arbitrary process-wide out-of-memory conditions.

Keep the normal path cheap: erase phantom type information, use abstract aliases where suitable, validate inputs once at trust boundaries, compile routes/templates/query definitions, cache immutable policy configuration, avoid redundant serialization, and preserve bounded streaming/backpressure. Runtime checks for freshness, authorization, DNS, paths, and resource accounting remain. Password hashing deliberately consumes resources. Benchmark allocations, latency percentiles, throughput, and saturation behavior against the same workload before claiming an overhead budget. No security check is disabled merely to improve a benchmark.

## Dependency auditing and exceptions

Inventory direct/transitive opam packages, compiler/runtime, native libraries, PPX/build tools, frontend assets, base images, and the MTA. Pin versions and source digests, isolate dependency builds from deployment secrets, and record provenance. Audit on dependency changes and before release; a maintained project should also rescan existing releases as advisories change.

Evaluate `opam-audit` against the OCaml advisory database for opam coverage; use qualified scanners for native OS/container/npm dependencies. Never assume a generic scanner understands every opam package or copied native library. Record scanner versions, feed age, coverage gaps, and results. Unavailable/stale audit data and unreviewed known findings block a compliant release unless an exact, time-limited exception is approved. A clean scan only addresses known covered advisories. [OCaml security](https://ocaml.org/security), [opam-audit](https://ocaml.org/p/opam-audit/latest), [OSV supported artifacts](https://google.github.io/osv-scanner/supported-languages-and-lockfiles/)

Exceptions are version-controlled records with an ID, restricted operation, exact module/symbol or dependency/advisory scope, owner, reviewer, rationale, affected guarantee, compensating controls, tests, and expiry. Exception-bearing adapters are separately reviewed; ordinary application code cannot manufacture an exception token or pass a string to unlock an unsafe function. Build tooling verifies the record and permitted use site and emits an exception inventory with the release. Changes to scope/digest require reapproval; expired exceptions fail the build. No global `unsafe=true` bypass exists.

Approved dependency internals may use native or unsafe primitives; they are an explicit trusted boundary rather than silently exempt from review. The framework cannot claim that all of OCaml's runtime and transitive libraries contain no unsafe operations. The narrow sendmail process grant, SQL migration authority, and vetted cryptographic bindings must appear in this inventory from the first release.

## Required acceptance evidence

| Layer | Evidence before making a protection claim |
| --- | --- |
| Compiler and policy | Negative compilation/policy fixtures for unsafe operations, module aliases, first-class module escapes, PPX/generated code, warning suppression, release flags, raw dependency imports, executor import/re-export outside repository boundaries, and fake/expired exception records |
| Typed interfaces | Fixtures rejecting raw input as a validated command, unknown writable fields, undeclared route access, mismatched resource operations, secret serialization including `Marshal.to_string`/`Stdlib.output_value`, and raw query/HTML/process handles |
| Authorization | Cross-user/cross-tenant reads and writes, resource-ID substitution, revoked/expired principals, stale witnesses, concurrent policy changes, and worker reauthorization |
| Runtime boundaries | SQL metacharacters, XSS contexts/unsafe URLs, CSRF, redirected/rebound DNS and IPv6 SSRF, symlink/path races, option injection, log leakage, and process resource limits |
| Supply chain | Injected vulnerable fixture, scanner/feed failure, untracked native artifact, changed source digest, and attestation mismatch must fail the release gate or require the exact recorded exception |
| Performance and resilience | Concurrent overload/slow-client tests, bounded memory/queue growth under configured load, transaction cleanup, worker crash recovery, and measured overhead |

These are deliverables for implementation. No tests in this list have been executed against a framework yet. Security claims must name their scope and supporting evidence; the design deliberately makes no claim of universal vulnerability prevention.
