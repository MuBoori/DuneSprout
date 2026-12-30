# OCaml full-stack framework architecture

Date: 2026-12-03

Status: Development authorized; initial foundation implemented. The full architecture remains a target. See [current functionality](../../laravel-parity.md) and [security status](../../security-status.md).

Working names: `framework-*` packages and `framework` CLI are placeholders.

## Intent and decisions

Build a full-stack web framework inspired by Laravel's conventions and integrated development experience. A developer should be able to generate an application, create database-backed pages, authenticate users, and dispatch reliable background work without assembling unrelated infrastructure by hand.

The user selected OCaml 5, Eio, authentication, database migrations, templates, durable queues, and separate packages with one default stack, then requested development with full Laravel functionality as the target. The choices below—PostgreSQL, TyXML, the initial authentication flows, process topology, and supported platforms—are architectural recommendations. Deferred features remain in the parity inventory rather than being removed from scope.

The user additionally requires secure defaults, compile-time enforcement wherever feasible, explicit auditable exceptions for restricted operations, dependency auditing, and minimized CPU/memory overhead. The companion [security contract](2026-12-03-ocaml-framework-security-contract.md) is a normative part of this architecture. These are requirements for the future implementation, not protections already implemented in this repository.

Success means one generated application demonstrates registration, verification, login, a protected CRUD workflow, form errors, a migration, and a queued email that survives a worker restart. The framework supplies documentation, useful development errors, testing helpers, and a repeatable deployment workflow along with its libraries.

## Approaches considered

| Approach | Benefit | Cost | Decision |
| --- | --- | --- | --- |
| Separate packages, one default stack, one repository | Clear subsystem boundaries; applications can use parts independently; cohesive starter experience | More public interfaces and integration testing | Selected by the user |
| One integrated framework library | Simplest initial packaging and internal refactoring | Authentication, HTTP, views, and workers become more coupled | Considered, not selected |

Use one release train initially. Package boundaries do not imply microservices, separate repositories, or independently versioned releases. An umbrella package installs the supported combination. Adapters are separate sublibraries or packages where their external dependencies warrant it.

## Default stack and scope

| Concern | Proposed default |
| --- | --- |
| Language and runtime | A pinned, mutually compatible OCaml 5.x and Eio release set |
| Build and distribution | Dune, opam packages, checked dependency resolution |
| HTTP | Framework-owned Eio transport; Cohttp public data interfaces; restricted HTTP/1.1 initially. The candidate `cohttp-eio` parser/writer path failed foundation boundary review and is not used at runtime. |
| Database | PostgreSQL through a Caqti Eio adapter |
| Data access | Abstract parameterized queries with approved static query definitions, model records, repository modules, transaction helpers |
| Authentication | Email/password, database sessions, verification, password reset, authorization policies |
| Views | Compiled TyXML templates, with its HTML PPX available for markup |
| Assets | Plain static assets supported; Vite manifest integration in the default starter |
| Queue | PostgreSQL job table, separate worker process, leases and retries |
| Mail | Mail interface, test capture transport, and a configurable local `sendmail` adapter |
| CLI | Cmdliner-based project generator and application commands |
| Deployment | Linux production, macOS/Linux development, TLS at a reverse proxy |

The HTTP and database adapters are candidates requiring compatibility checks, not a tested dependency set. Caqti's repository labels its Eio connector experimental. Caqti describes typed parameters and results but does not analyze SQL; an annotated query is not proof that it matches the live schema. [Caqti](https://github.com/paurkedal/ocaml-caqti)

Existing foundations include [Cohttp's Eio implementation](https://github.com/mirage/ocaml-cohttp), [TyXML and its HTML PPX](https://github.com/ocsigen/tyxml), and [Cmdliner](https://erratique.ch/software/cmdliner). The framework owns the application conventions and subsystem integration.

The first release includes all four requested subsystems. Additional database engines, a general Active Record ORM, OAuth/passkeys/MFA, realtime broadcasting, distributed scheduling, and a new template language are later extensions. Avoid runtime reflection-based dependency resolution, implicit database reads during rendering, unbounded concurrency, and claims of exactly-once external job effects.

## Package boundaries

| Package | Responsibility and dependency boundary |
| --- | --- |
| `framework-core` | Identifiers, codecs, validation, error types, configuration schemas, typed route descriptions and URL generation; no network/database access |
| `framework-runtime` | Eio startup, resource lifetimes, deadlines, bounded work admission, shutdown, clocks and randomness capabilities |
| `framework-http` | Request/response abstractions, streaming bodies, route dispatch, middleware, cookies, forms, JSON; depends on core/runtime |
| `framework-db` | Query/transaction contracts and Caqti/PostgreSQL adapter; depends on core/runtime |
| `framework-migrations` | Versioned migration manifest, locking, history, execution; depends on db |
| `framework-session` | Session lifecycle and persistence contract; PostgreSQL adapter depends on db; no dependency on auth |
| `framework-auth` | Credentials, principals, reset/verification flows, policy functions; consumes narrow persistence, password, session, and notification capabilities |
| `framework-view` | TyXML rendering, layouts, components, form helpers, safe links and asset manifests; consumes core route descriptions, no database access |
| `framework-queue` | Job codecs, registry, enqueue/claim/lease/retry contracts; PostgreSQL adapter depends on db; no HTTP dependency |
| `framework-mail` | Message construction and delivery adapters; queue integration is wired by the kit |
| `framework-kit` | Default composition, auth route handlers and pages, middleware ordering, configuration, starter conventions |
| `framework-cli` | Project generation and application command registration |
| `framework-testing` | Request simulation, fake capabilities, mail capture, queue helpers, PostgreSQL test setup |
| `framework-security` | Opaque classification/authorization types and narrow outbound, filesystem, and process capabilities; restricted adapters remain private |
| `framework-policy` | Build-time checks for forbidden APIs, compiler options, dependencies, route declarations, and scoped exception records; not in the request hot path |

Core libraries depend downward. The kit connects subsystem capabilities so auth does not import the concrete mail or queue implementation. Third-party integrations implement small contracts and register explicitly at application startup. Compile application modules into the binary; no runtime plugin loading in v1.

Security has a pure types/contracts sublibrary depending only on core; runtime adapters depend on runtime and implement those contracts. Auth issues authorization witnesses through the policy boundary. Higher layers consume the narrow contracts without introducing a dependency from core back to security. The policy checker is a build tool. Dependency checks prevent application modules from importing trusted adapter internals directly.

## Cryptography amendment

The user now requires post-quantum cryptography by default and no RSA support. The [post-quantum security amendment](2026-12-03-post-quantum-security.md) overrides earlier conventional transport assumptions, specifies provider/protocol qualification, and applies to all subsystems and generated applications. The current database adapter rejects TCP until it can enforce that contract; local IPC is not described as encrypted.

## Runtime topology

```mermaid
flowchart TD
    Browser[Browser] --> Proxy[TLS reverse proxy]
    Proxy --> Web[Web application process]
    Web --> Router[Middleware and typed routing]
    Router --> App[Controllers and application services]
    App --> Views[Compiled views]
    App --> Db[(PostgreSQL)]
    App --> Queue[Transactional enqueue]
    Queue --> Db
    Worker[Worker application process] -->|Claim and renew leases| Db
    Worker --> Jobs[Registered job handlers]
    Jobs --> Db
    Jobs --> Mail[Mail adapter and local MTA]
    CLI[Migration command] --> Db
```

The web and worker roles can be subcommands of the same application binary, launched as separate processes with distinct pool limits. Migration commands run as explicit deployment steps.

Each process starts one Eio runtime. The initial web process uses one I/O domain and concurrent request fibers, with an explicitly bounded domain executor for suitable CPU work. Use process replicas for additional request throughput first. A multi-domain acceptor can be introduced after the HTTP adapter and pool ownership model pass dedicated tests.

Eio fibers are cooperatively scheduled within a domain; domains enable CPU parallelism. Eio switches group child fibers and resource cleanup. The Eio documentation also cautions that the type system does not check safe sharing across domains. [Eio](https://github.com/ocaml-multicore/eio#multicore-support)

Our runtime policy:

- A request owns a scope that covers parsing, handler execution, and the complete response stream. The scope outlives the handler's return if the response body is still being written.
- Child tasks must complete or be cancelled before that scope closes. Expected request errors and unexpected handler exceptions are isolated inside the request boundary; a failed request must not terminate the listener.
- Timeouts, detected disconnects, and shutdown initiate cancellation. Cancellation is cooperative; a tight loop or native call is not guaranteed to stop promptly. Hard isolation requires a separate process.
- Apply explicit connection, in-flight request, body-size, DB checkout, CPU-task, and outbound-call limits. Waiting callers are also bounded; an executor pool alone is not overload protection.
- Streaming propagates backpressure. Request bodies and DB handles cannot escape their owning scope. Session changes must be persisted before response headers are sent.
- Ordinary request/job fibers perform I/O. Password hashing and other expensive computation use a bounded executor with a memory budget; native bindings must be audited for runtime-lock behavior and domain safety.
- Long-lived resources belong to application startup. Do not start detached background work from an HTTP handler; use the durable queue for work that must survive a restart.
- On shutdown, stop accepting/claiming, drain within a deadline, cancel remaining work, and release resources. Worker termination leaves unfinished jobs recoverable through leases.

## Application programming model

Handlers are ordinary direct-style OCaml functions. Application services receive small dependency records or modules through arguments/closures. A request context contains request ID, deadline, principal/session access, and logging context; it is not a global service locator.

Routes declare a method, typed path parameters, input decoder, access policy, and handler. A route is either explicitly public with a recorded purpose, or protected by a named policy; omitted access declarations are rejected. Unknown routes deny access. Public asset mounts and operational endpoints are declared explicitly too. The same route description supports reverse URL generation. External input is decoded and validated at the boundary. Protected operations require an opaque authorization witness bound to the principal, action, resource, and applicable tenant; policy decisions are checked at runtime, including within sensitive database transactions. Duplicate exact routes fail startup, and ambiguous parameter routes require deterministic precedence or rejection.

Middleware wraps handlers. The kit defines a consistent order: transport limits and tracing; trusted proxy/host handling; routing; route-specific body limits/decoding; session and CSRF handling where applicable; authentication and authorization; controller execution; session persistence and response writing. A common error boundary encloses the pipeline, including streaming failures.

Application errors use typed results and a consistent HTML/JSON mapping. Malformed input, field validation, missing resources, unauthorized access, and conflicts are distinct. Unexpected exceptions produce a generic response and a correlated internal log. Cancellation is propagated after cleanup rather than converted into a successful application result. Once headers have been sent, a streaming failure closes the stream and is logged; it cannot become a fresh error page.

OCaml function signatures alone do not prove absence of effects. Opaque types enforce modeled state transitions, a compiler-aware policy checker rejects restricted API use, and deployment controls contain process privileges. The supported build path enforces all three layers; ordinary OCaml and Eio are not a sandbox for hostile plugins. See the security contract for guarantees, exceptions, and limits.

## Database and migrations

Models are records, persistence lives in repository modules, and services own transaction boundaries. V1 supplies typed query helpers and generated CRUD examples. Application code cannot submit SQL strings directly: abstract query values come from approved static query definitions or a restricted typed builder. Values are bound parameters, and dynamic identifiers/orderings come from closed generated enumerations. Raw SQL facilities are restricted to reviewed query definitions, migration commands, and scoped exceptions. No compile-time SQL/schema verification or automatic relationship loading is promised. Request records are distinct from persistence records; constructors explicitly select writable fields to prevent mass assignment.

Only designated reviewed repositories and trusted adapters receive query-definition and executor capabilities. Controllers, jobs, and services use policy-bearing repository operations and opaque unit-of-work contexts; they cannot execute an otherwise approved query directly to bypass authorization. Policy checks reject executor/connection imports and authority re-exports outside those modules.

Every connection is borrowed from a bounded process-local pool. A transaction pins one connection to one scope; operations on it are serialized, not fanned out with concurrent fibers. Handles become invalid outside that scope, and result streams must be consumed before release. Domain executor jobs receive immutable input, not borrowed connections.

On success, commit; on error/cancellation, attempt rollback with bounded protected cleanup. Discard a connection whose protocol or transaction state is uncertain. A lost commit acknowledgement has an unknown outcome: do not blindly retry the business transaction. Applications can use explicit idempotency keys to reconcile retried requests. Nested transaction scopes are rejected in v1; savepoints may be added later.

Migrations are immutable versioned SQL resources included in an ordered build manifest, with checksums and explicit transaction mode. Their raw-SQL authority belongs to a separately configured migration role; web and worker roles receive only the permissions their registered operations require. Track version, checksum, batch, and applied time. One dedicated database session holds a session-level advisory lock across the entire run, including migrations that cannot execute inside a transaction. Never return that lock-holding session to the ordinary pool. PostgreSQL distinguishes session and transaction advisory-lock lifetimes. [PostgreSQL locking](https://www.postgresql.org/docs/current/explicit-locking.html)

Transactional migrations atomically apply SQL and record success. Nontransactional migrations have a durable started/failed state and require explicit operator repair after an ambiguous interruption. Stop on checksum drift. Optional down scripts support development rollback, but irreversible migrations are labeled and production upgrades use an expand/contract approach. Do not run migrations automatically on web startup. Deployment readiness checks a declared schema compatibility range.

## Authentication and sessions

Provide a complete email/password starter: registration, verification, login/logout, forgotten-password/reset, protected routes, and policy-based authorization. Applications can replace the user store and principal type while reusing the flows. The initial kit includes a concrete user model and migrations.

Use an established Argon2id implementation with configurable cost and rehash-on-login. Check the selected native binding before integrating it. Bound concurrent password work by both CPU and memory, and apply rate limits before expensive verification. This follows OWASP's preference for modern adaptive password hashing. [OWASP password storage](https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html)

Sessions use unpredictable opaque cookie tokens, with token digests and session records in PostgreSQL. Production cookies are Secure, HttpOnly, and SameSite=Lax with host-only scope. Rotate the token at authentication and privilege changes; implement idle/absolute expiry and revocation. Concurrent requests patch specific session fields using version checks, rather than overwriting whole snapshots. A revoked session cannot be recreated by a late response. [OWASP sessions](https://cheatsheetseries.owasp.org/cheatsheets/Session_Management_Cheat_Sheet.html)

Cookie-authenticated unsafe requests, including login/logout, use CSRF validation and appropriate origin checks. GET routes do not perform account mutations; verification links show a confirmation step before consuming the token. SameSite is an additional control, not the sole CSRF mechanism. [OWASP CSRF](https://cheatsheetseries.owasp.org/cheatsheets/Cross-Site_Request_Forgery_Prevention_Cheat_Sheet.html)

Reset and verification tokens are random, purpose-bound, expiring, and single-use; their store contains digests. Consume them atomically. Password reset revokes existing sessions and outstanding reset tokens. Reset requests avoid account enumeration. [OWASP password reset](https://cheatsheetseries.owasp.org/cheatsheets/Forgot_Password_Cheat_Sheet.html)

The default rate-limit store is PostgreSQL so limits apply across replicas. Admission limits protect the limiter and database from overload; a failed security-critical check denies the operation. Authorization policies receive principal, action, resource, and applicable tenant; authentication does not imply permission. Secrets, cookies, passwords, and reset links are excluded from normal logs. Classified values have no generic logging or response serializer; approved projections produce public response records, while narrowly scoped delivery capabilities handle necessary confidential output.

Application use of all `Marshal` operations and representation serializers such as `Stdlib.output_value` is forbidden: opaque types alone do not stop serialization of their hidden contents. Reviewed field-specific codecs preserve classification at persistence, job, and response boundaries.

Authentication writes and notification jobs use one database transaction. Token-bearing notification payloads are encrypted using a vetted authenticated-encryption library with a configured versioned keyring; retain required keys while queued payloads exist. Mail jobs expire no later than their token and are scrubbed on completion or expiry. This is a proposal to prevent raw reset tokens from accumulating in job records, not a claim that database access is harmless.

## Templates, forms, and assets

Views are typed OCaml modules using TyXML combinators or its existing HTML PPX. Controllers construct view-model records; layouts and reusable components are functions. Template references and argument types are checked at build time. The starter places templates under `resources/views/` and compiles that directory as an application library. TyXML already supports HTML-like syntax through its PPX. [TyXML](https://github.com/ocsigen/tyxml)

Supply form helpers for labels, errors, previous safe values, CSRF fields, and named-route URLs. Templates perform no database queries. Safe text/attribute constructors escape dynamic data. URL helpers validate allowed schemes, and inline script/style interpolation is outside the normal API. The application facade excludes raw TyXML/HTML constructors that bypass escaping; raw HTML requires a scoped, recorded exception or an approved sanitizer-produced value. Typed HTML structure does not make all URLs or JavaScript safe. [OWASP output encoding](https://cheatsheetseries.owasp.org/cheatsheets/Cross_Site_Scripting_Prevention_Cheat_Sheet.html)

Render ordinary pages before sending headers so template failures can produce useful errors. Streaming is an explicit HTTP API for downloads and large responses, not an accidental consequence of every view. Development rebuilds templates with the application and restarts the process.

The default starter uses Vite for optional JS/CSS development and reads the production asset manifest for hashed URLs. Deployment includes those generated assets. Node tooling is a build/development dependency, not required to execute the OCaml server. Plain static files remain supported. [Vite backend integration](https://vite.dev/guide/backend-integration)

## Durable queues and mail

Jobs have a stable name, payload schema version, codec, handler, attempt limit, timeout, retry policy, and optional application idempotency key. Store structured JSON-compatible payloads, not OCaml closures or `Marshal` values. Workers register supported job versions explicitly; incompatible payloads are quarantined visibly, never silently discarded.

Use a PostgreSQL queue initially. Applications insert a job using the same transaction as their business write, so both commit or neither does. A later external broker adapter must use a transactional outbox; an in-memory after-commit callback is insufficient for this durability contract.

A worker claims ready jobs in a short transaction using row locks with `SKIP LOCKED`, sets a fresh lease token and expiry, and increments the attempt count. It commits before executing the handler. PostgreSQL documents this locking option as useful for multiple consumers of a queue-like table. [PostgreSQL SELECT](https://www.postgresql.org/docs/current/sql-select.html)

Claim only up to available worker capacity. Heartbeats renew active leases. Renewal, acknowledgement, and failure updates require the current token and an unexpired lease, preventing an old worker from changing a reclaimed job's status. Lease expiry makes crashed work eligible again; database time is authoritative. Token checks protect queue state, not external side effects from a stale worker.

Delivery is at least once. Retries use capped exponential backoff with jitter; final failures retain diagnostic metadata and support an explicit retry command. Applications make side effects idempotent with transactional uniqueness checks or provider idempotency keys. An email may be sent twice if a worker dies after delivery but before acknowledgement; the framework must document this.

Workers execute independent jobs in bounded scopes, preserving cancellation. A timeout cannot safely kill an arbitrary native function; jobs that require a hard kill must execute in isolated subprocesses. Jobs do not inherit HTTP request scopes or database handles. Logs carry job ID, attempt, and originating request/trace ID without exposing payload secrets.

The default mail adapter has a reviewed process capability for one configured `sendmail`-compatible executable. It never invokes a shell and enforces fixed options, validated recipients/headers, a sanitized environment, output limits, and a timeout. Ordinary application modules cannot obtain a general process launcher. Operators must provision that MTA/relay; the framework does not deliver Internet mail itself. Development/test transports capture messages. Acceptance by an MTA is not proof of inbox delivery. Provider HTTP or SMTP adapters can follow the same mail contract later through explicit endpoint grants. This conservative default avoids pretending an Eio SMTP integration has already been validated.

## Developer experience and operations

Proposed generated application layout:

```text
app/
  controllers/  services/  models/  repositories/  policies/  jobs/
bootstrap/                  # explicit composition and registration
config/                     # typed configuration
routes/                     # route declarations
database/migrations/        # compiled immutable schema definitions
resources/views/            # compiled OCaml/TyXML templates
resources/assets/           # CSS and optional JavaScript
public/                     # generated/static public assets
bin/                        # application entry point
test/                       # unit, integration, and browser tests
dune-project
```

The project generator creates this layout with visible, editable source. Application commands include `serve`, `dev`, `routes`, `migrate`, `migrate:status`, `queue:work`, `queue:failed`, `queue:retry`, `security:check`, `security:exceptions`, and `make:*` generators. These names describe intended UX, not existing commands. A development supervisor rebuilds/restarts the application; browser asset hot reload is handled by Vite. Generated builds and CI reject unsafe compiler settings, unapproved restricted APIs, missing route policies, unaudited dependencies, and expired exceptions. There is no global switch that silently disables security checks for release artifacts.

Configuration is parsed and validated once at startup, with secrets injected at runtime. HTTP bind address, trusted proxies/hosts, database URL, pool budgets, timeouts, keyring, mail transport, and queue concurrency have documented defaults or required values. Production startup rejects development-only settings. Do not claim universally static binaries: deployment may include native-library dependencies.

Expose separate liveness/readiness checks, structured logs, request/job correlation, and metrics for latency, errors, pool wait, job age, retries, and active leases. Avoid user-controlled metric labels. Reserve database capacity for web, workers, migrations, and operations; compute limits across all replicas, not merely one process.

The release workflow builds and tests binaries/assets, runs reviewed migrations once, deploys compatible web/worker versions, verifies readiness, and drains the old processes. Old and new workers may overlap, so additive job payload changes or concurrent version handlers are required during rolling upgrades.

## AI-native developer architecture

AI agents are first-class development clients. They use the same typed APIs, repository boundaries, compiler policy, test suite, and deployment permissions as human developers. Agent convenience must never introduce a raw SQL endpoint, unrestricted tool runner, hidden production credential, or bypass of authorization. The framework does not need an LLM to boot, serve requests, migrate, or build.

- **Discoverable contracts:** package interfaces, route declarations, request schemas, repository operations and registered jobs are the source of truth. A versioned application manifest will expose their names, schemas, effects, required capabilities and source locations. Generate it from declarations; do not maintain a second handwritten API model.
- **Deterministic tools:** CLI commands expose stable exit codes and a versioned `--json` envelope with operation, result/error code, safe diagnostics and next actions. Inspection and mutation are distinct operations. Migration previews expose ordered SQL syntax and checksums without credentials or bound data; execution revalidates live history under the migration lock. A preview is not an authorization token or a guarantee against intervening changes.
- **Reviewable generation:** `make:*` writes conventional, typed, editable source with exclusive creation, explicit registration and no automatic deployment. Agents can inspect a proposed change, compile, run policy checks and test against an isolated database before requesting release approval where the operator requires it.
- **Small development context:** maintain a concise agent guide, architectural decisions, runnable examples, package dependency graph and a truthful feature matrix. Generated command schemas and compiler diagnostics should let agents discover capabilities instead of guessing framework internals.
- **Scoped tool integration:** a future optional MCP adapter maps the same CLI/application contracts to tools. Development tools receive only a workspace/test capability by default. Production data access, migrations and external side effects require separate operator-issued capabilities and audit records. Tool output, retrieved documents and database content are untrusted input; they cannot grant a new capability. Never expose secrets or confidential model fields in discovery, traces or diagnostics.
- **Runtime AI applications:** a later `framework-ai` package may provide provider adapters, typed structured output validation, explicit tool registries, token/cost/concurrency budgets, deadlines, redacted tracing and durable queued agent jobs. Model output remains untrusted and passes ordinary schemas/authorization before an action. No autonomous retry of non-idempotent operations. This is an architecture contract, not an implemented agent runtime.

The PostgreSQL milestone begins this contract with inspectable compiled migrations, deterministic command behavior, machine-readable CLI output and an agent workflow guide. Full application introspection, MCP integration and runtime AI providers remain separately tracked work.

## Validation and milestones

These are architecture checkpoints, not an implementation plan or a promise of measured performance.

1. **Prove dependencies, policy enforcement, and lifetimes.** Pin versions; demonstrate rejection of unsafe primitives, policy bypass through aliases/generated code, and missing access declarations. Qualify dependency-audit coverage and scoped exceptions. Exercise HTTP streaming, cancellation, shutdown and body limits; verify Caqti transaction cleanup/pool reuse; review password, encryption, and mail dependencies. Resolve adapter failures before broad scaffolding. Cohttp/Caqti alternatives require an explicit architecture amendment if the candidate stack fails.
2. **Prove one database-backed page.** Generate an app, migrate PostgreSQL, route a request, validate a form, render a compiled view, and exercise errors and rollback.
3. **Prove authentication.** Complete register/verify/login/reset/logout flows, CSRF protection, replica-wide rate limits, session revocation and concurrent updates, authorization, and queued email delivery.
4. **Prove queue recovery.** Kill workers before/after claims and side effects; expire leases; run concurrent workers; verify no lost transactional enqueue, bounded retries, stale acknowledgement rejection, and documented duplicates.
5. **Prove the release workflow.** Compile/test the starter on supported platforms, deploy behind TLS, overlap compatible binaries, interrupt a migration, drain processes, and measure resource usage under a stated workload.

Testing combines pure codec/policy/view tests, real-PostgreSQL integration tests, HTTP/browser flows, and process-failure tests. Include negative compilation fixtures for typed route/view examples, but do not confuse compilation with SQL or concurrency correctness. Establish performance baselines experimentally without promising throughput ahead of measurement.

The security contract adds required adversarial tests for tenant/resource authorization, SQL construction, XSS contexts, CSRF, DNS rebinding/redirect SSRF, symlink traversal, process option injection, classification leaks, races, dependency-gate failures, and resource exhaustion. These are part of release acceptance rather than optional hardening after the first release.

## Remaining choices and handoff

The architect recommends PostgreSQL-only support initially, TyXML templates, email/password with database sessions, process replicas plus bounded CPU execution, and a local-MTA mail adapter. These are concrete defaults for review. The user has approved the package approach, not yet the complete design.

The implementer can choose internal module/file names, exact compatible package versions, error representations, codec libraries, migration filename conventions, metric plumbing, native crypto bindings, and concrete numeric limits within these contracts. Dependency qualification must report any failure to meet a contract; it must not silently weaken durability or authentication behavior.

Before implementation, review this proposal and resolve changes to these defaults. Then derive a staged implementation plan from the accepted architecture.
