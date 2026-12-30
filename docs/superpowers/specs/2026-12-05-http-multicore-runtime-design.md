# Supported multicore HTTP and allocation profiling

Status: approved by the user on 2026-12-05; implemented and independently qualified on 2026-12-06 (local date) for the documented development/test profiles. See the [verification report](../../verification/http-multicore-2026-12-05.md) and implementation review (historical material omitted).
Baseline: `482b018` on `codex/http-scaling-profile`.

## Intent and scope

The user requested that the measured multicore experiment become supported and safe to use, including PostgreSQL pools and account middleware, and that subsequent memory/CPU work target transport/request lifecycle allocations. They selected **domain-local application/PostgreSQL/account stacks with shared resource budgets** on 2026-12-05.

Deliver a documented bootstrap API and `--http-domains` option for qualified application profiles. Preserve existing APIs and the default of one serving domain. Add allocation attribution before choosing lifecycle optimizations. Retain an optimization only when behavior and ownership remain identical and measurements justify it.

“Supported” here means a qualified framework API under the current deployment boundaries. The loopback development/test listener still refuses production, PQ/no-RSA requirements remain enforced, and this work does not enable database TCP or claim production readiness. No live/application account or database effects are authorized by this design; qualification uses disposable fixtures.

The previous 632 bytes/head and roughly 21 KB/socket request measurements have different scopes. They establish that head parsing is relatively small, not an exact additive allocation breakdown. The remainder includes dispatch, response construction and JSON rendering as well as transport/lifecycle costs. Profile and classify those separately; do not label all remaining bytes as transport or claim they can all be eliminated. A new JSON engine/decoder is outside this phase.

## Approaches

1. **Selected: domain-local stacks, globally bounded resources.** Construct routes, pools, account services, crypto contexts and local sinks on their serving domain. Share only reviewed immutable inputs and narrow synchronized admission/control objects. Preserve foreign-domain rejection. Costs: additional local idle resources, partitioned database capacity and explicit factory contracts.
2. **Shared pool/account/runtime redesign.** Make mutable leases, idle connections, service state and native execution ownership cross-domain. Potentially better capacity sharing, but changes transaction/cancellation/credential lifetime boundaries and invalidates substantial existing safety evidence. The user selected the first approach.
3. A process-per-worker deployment provides stronger separation for arbitrary mutable globals, but it is a different deployment model and does not fulfill this phase's in-process domain objective.

## Current source constraints

- `Postgres.pool`, sessions and unit-of-work managers have explicit domain checks. `idle`, `leases`, `admitted` and lifecycle state are domain-owned (`lib/db/postgres.ml`). Preserve these checks and mutable ownership.
- Crypto `Worker.t` has an owner domain, protected execution lifetime and bounded local admission. Abandoned results are drained/disposed before admission is returned. Runtime context closure follows worker drain and OpenSSL domain-exit cleanup (`lib/crypto/{worker,runtime}.ml`).
- Account bootstrap owns one database pool plus separate one-worker token/password runtimes. The service closes over all three. Account grants, input frames, output reservations and transaction evidence remain bound to their request/fiber/domain.
- Durable account quotas and session state already live in PostgreSQL. They must stay shared across workers through the same database policies; do not replace them with per-worker counters.
- Current HTTP uses one application closure in `Eio.Net.run_server`. The experimental `additional_domains` wrapper only qualified immutable public handlers, not account services.
- Logging sinks are arbitrary synchronous callbacks; the logger's atomic quota does not make a captured mutable sink thread-safe.
- The current policy checker is not a proof of arbitrary closure/dataflow race freedom. OCaml 5.5 does not provide a Send-like proof for these callbacks.

Compiled offline inspection of this baseline succeeded via the existing local switch. Evidence is in `.audit/http-multicore-20261205/inspect.json`. The managed worktree has no independent switch; use the original project's existing switch and native prefixes by absolute path, not a new switch.

## Supported entry points and defaults

Add a separate multicore bootstrap surface under `Framework_http_bootstrap`, with a private implementation module if needed. Exact OCaml naming/signatures may be settled during planning, but these contracts are fixed:

- A pure domain-count constructor accepts integers 1 through 4. Zero, negative, larger and overflow/invalid CLI values fail before resources or sockets are opened. Test 3 as well as the measured 1/2/4 cases.
- An opaque worker context identifies the worker index/count, owner domain and active initialization lifetime. No public ordinary module gains domain-manager, database or crypto-bootstrap authority.
- A callback-style `with_worker` factory constructs and lexically owns the local services and application. Its supplied continuation may be entered once, on the worker's own domain. It cannot escape and later start another listener or serve after resource release. Returning without handing over an application is a startup failure; double/foreign/stale continuation use is refused.
- Construct the route registry and route bindings inside this factory. Add private construction-owner metadata to route bindings/registries and check it at multicore startup. Immutable endpoint declarations, schemas and view/asset snapshots may be shared; a prebuilt parent's route list or registry must not be adopted by a child. Legacy single-domain behavior remains compatible.
- The worker application bundles the local registry and optional locally constructed logging sink. The multicore entry point does not accept an arbitrary shared sink or shared stateful entropy reader. Use the reviewed OS entropy source. Existing one-domain APIs retain their arguments.
- `run_workers_validated` (provisional name) owns the coordinator, readiness barrier, single listener, shared connection budget and worker cancellation. This is an additive entry point, not `?domains` on the existing function accepting a prebuilt `Http.t`.
- The one-domain CLI/default path retains the existing serving behavior. With multiple serving domains, the coordinator is an additional control domain and does not handle requests. Account executors are additional domains; document actual thread/domain footprint rather than equating the serving count to all process threads.

Fresh construction rejects common accidental reuse of live stacks, but cannot prove that a handler function has not captured a mutable module-global value. The trusted factory must close over immutable configuration or explicitly synchronized shared state. Ordinary per-request mutable values remain lawful. Document examples of valid local state and invalid shared references. Do not advertise arbitrary preexisting applications as automatically multicore-safe or claim the policy checker proves it.

## Startup, serving and shutdown

1. Resolve immutable settings and validate environment, requested domains, resource budgets and profile compatibility before spawning workers or opening a database/listener. Snapshot reviewed static assets once where they are immutable.
2. Initialize one worker stack at a time. Each worker performs its required read-only database/configuration checks and constructs local resources. Sequential initialization avoids a startup burst exceeding shared crypto queue limits. Each ready worker then waits without serving.
3. The parent receives only bounded readiness/failure metadata and the immutable route manifest, not the worker's live pool, credentials or handler closures. Compare route manifests across workers. A mismatch refuses the whole startup.
4. After every worker is ready, bind the listener once, derive the actual loopback origin/Host, publish the existing listening callback once, and release the accept gate. A failed worker, failed bind or cancellation cancels and joins all initialized workers. No partial readiness callback or client application response is permitted.
5. A single shared admission limit bounds accepted connections across all workers. Each accepted connection stays on one domain through all sequential keep-alive messages. All existing body/header bounds, 16-response cap, idle limit, request deadline, fresh scope/trace and post-write reuse semantics remain intact.
6. Per-domain accept loops must use supported public Eio primitives and correctly transfer ownership of one admission permit from accept to the connection. Accept/fork failures and cancellation return permits exactly once. Do not rely on Eio's private `run_server_loop`, one independent max_connections per worker, or unbounded accepted fibers waiting for admission.
7. On stop or worker failure, stop accepting, cancel/join connection handlers, revoke request capabilities, drain accepted crypto work, release each worker's services in reverse dependency order, then join domains. A worker exiting unexpectedly stops the entire listener; no implicit restart/replay of requests or writes.

Preserve fatal exception/backtrace propagation and fixed redacted ordinary failures. Cooperative deadlines and native-drain limitations remain explicit; no hard termination of arbitrary CPU/native code is promised.

## PostgreSQL resource budget

Use a validated **process-total budget per logical database binding**, statically partitioned across serving domains. This avoids sharing connections or allowing idle connections on one domain to monopolize a dynamically shared connection allowance.

- Add a pure trusted `Postgres.Config` partition operation (provisional `partition_runtime ~parts`). It returns a private/read-only list of runtime configurations with the same endpoint, credentials, login restrictions, timeouts and private-directory checks.
- Split `max_connections` by quotient/remainder, in worker-index order, preserving the exact total. Every worker must receive at least one connection; refuse `parts > max_connections` before startup.
- Split `max_waiting` the same way, allowing zero. Preserve the exact total. No cross-worker borrowing or work stealing in this version.
- Validate every requested partition before effects. Each logical role/binding is partitioned independently; total process connections are the sum of those declared bindings, not one ambiguous limit for unrelated roles.
- Allocate the pool itself on its worker and retain all existing foreign-domain/session/work refusals. Never dispatch a request with another domain's borrowed session, manager, grant or live transaction.
- Keep checkout timeout, cancellation, lease revocation, unsafe-role rechecks, private directory pinning, commit-unknown handling and rollback-only behavior unchanged.
- Existing single-domain constructor defaults remain unchanged. Example: the demo's four account connections and eight waiters become one connection/two waiters per worker at four domains, not sixteen connections/thirty-two waiters.

Tradeoff: a busy worker cannot consume an idle worker's pool slots. Measure this explicitly. A shared physical connection cache, work-stealing pool or changing driver ownership is a separate future design.

## Shared crypto admission with local runtimes

Add an opaque bootstrap-only process admission object, backed by reviewed domain-safe synchronization. It bounds active operations and admitted waiting operations across multiple domain-owned runtimes. Keep token and password admission objects separate.

- Default account process totals preserve current behavior: one active password operation plus two waiting, and one active token operation plus eight waiting. Raising serving domains does not raise those budgets. A later explicitly configured budget can be qualified separately; this phase need not expose additional CLI tuning flags.
- Each worker still owns fresh token/password runtimes and native contexts. Never share token/key handles or submit through a foreign owner's runtime. Cookies are parsed into fresh local handles on the receiving worker; database records/digests are the durable cross-worker state.
- The global reservation is acquired only after local/foreign-domain validity checks. Fail fast when the global admitted capacity is exhausted. Waiting for an execution slot occurs in owned service fibers with a finite admitted count, not an unbounded caller queue or while blocking all HTTP work.
- Hold global execution/admission until the accepted native job has completed and any abandoned result has been disposed. Caller cancellation must not prematurely free a slot while an Argon2 job still uses its workspace. Release each local/global reservation exactly once across every existing worker fault path, including allocation failure and dispatch failure.
- Local per-runtime limits still apply. No native context/secret/key representation or cryptographic algorithm changes are required. Retain the domain-exit cleanup hook and all current native gates.
- The current password workspace is 64 MiB. One shared active slot limits password workspaces to one even with four account workers. Document the additional idle executor/context overhead and the maximum configured total number of domains.

The global limiter belongs in the owned Worker/Runtime lifecycle, not a wrapper around the HTTP login callback: such a wrapper could release admission before abandoned native work drains. Update the trusted inventory and provide failure-injection and real native evidence for this change.

## Account and application integration matrix

Initial supported/qualified profiles:

| Profile | Multicore scope |
|---|---|
| Demo/public routes | Supported with local registry construction |
| Demo accounts v1 and mixed | Local account stacks, shared crypto totals, partitioned account pool |
| Demo promotion and recent-password | Same domain-local rules, dedicated login and profile guards retained |
| Generated public starter | Worker-local providers/route bindings; immutable asset snapshots |
| Generated authenticated owner-notes starter | Independently partitioned account/notes bindings, local account/notes repositories |
| Authenticated frontend variant | Same owned-note/account service boundary; qualify native browser traffic |
| Optional notice, registration, recovery and other custom stateful integrations | Retain single-domain behavior; fail multicore selection before resource effects until their own factories/budgets are qualified |

This is an explicit first supported matrix, not silently disabled routes or fallback to fewer domains. Domain count defaults to one in the demo and generated applications. The `--http-domains` help and runbooks explain unsupported combinations and resource totals. Existing JSON operation schemas/effect declarations remain unchanged unless a genuinely new output is introduced; do not add an unrelated CLI protocol.

For arbitrary custom bootstrap, the factory contract is available, but qualified framework examples are not a certification of custom captured state. Process-local memory caches must be documented as per-worker; cross-worker security/admission state remains durable or explicitly synchronized. Do not clone a cache silently and claim coherence.

## Allocation/CPU attribution and targeted optimization

Do this before selecting a transport change:

1. Add an uninstalled same-source allocation profiler using OCaml 5.5 `Gc.Memprof` with a declared sampling rate and bounded callstack depth. Report statistical estimated bytes by allocation stack/source location, samples, workload and sampling uncertainty. Native/Cstruct backing storage is outside managed allocation; report it separately when measured, otherwise leave it unclaimed.
2. Use fixed validated text/JSON requests and request counts, with warmup and a clearly signaled profiling interval. Collect minor/major allocation samples without recording values, request payloads, credentials or SQL. Keep callbacks safe for thread/domain concurrency, preferably profiling one serving domain first. Stop/flush correctly; profiler instrumentation must not enter production modules.
3. Keep instrumented runs separate from throughput runs. Collect total managed allocation independently to cross-check sampling scale. Measure retained heap/RSS separately from allocated bytes. Use uninstrumented paired CPU/socket controls for any retained change.
4. Investigate the largest measured transport/lifecycle sites: request/deadline fibers and cancellation contexts, trace entropy/formatting, scoped delivery scaffolding, ingress/header handling, output staging and native byte copying. These are hypotheses, not measured conclusions or a promise to rewrite all of them.
5. Avoid cross-request pooling of authority, scope, output state, credentials or mutable body buffers. Reuse only connection-local capacity with explicit reset/ownership and no retained borrowed references, or remove redundant allocations without changing lifetime. Do not remove entropy, deadlines, validation, redaction or output-commit checks to improve a benchmark.
6. Retain only measured gains with exact compatibility and no repeatable material (>5%) CPU/socket regression. If no safe worthwhile optimization is found, preserve the profile and report that result; supported multicore does not depend on an arbitrary percentage gain.

## Qualification and red/green requirements

Write regressions before each behavior-changing security/lifetime change. Existing foreign-domain rejection tests remain required positive evidence of the boundary, not tests to weaken for multicore.

- Pure count/budget partition tests: 1/2/3/4 domains, nondivisible totals, zero waiting, insufficient capacity, upper bounds, exact sums and identical endpoint/timeout/login policy. Refusals precede all callbacks/native work/listener creation.
- Worker factory tests: foreign/prebuilt registry or routes, stale/double/cross-domain continuation, return-without-ready, differing route manifests, partial initialization failure, bind failure, cancellation during startup, and exactly one ready/listening signal. No application request before all workers are ready.
- Actual sockets: actual requests served on each domain, one global connection cap including accept failures, idle clients, fragmented/pipelined messages, body/head/error precedence, fresh scopes/traces, authorization and keep-alive ordering. Cancel/fail each worker and prove all sockets/resources/domains are released and the port can be rebound.
- Actual disposable PostgreSQL: independently owned worker pools, no foreign handle use, concurrent reads/writes with transaction isolation, total backend/queue limits per binding, saturation of one worker, lease timeout/cancellation, pending checkout during shutdown, retained handle refusal and no cross-owner data. Preserve commit-unknown semantics and existing negative compilation/policy cases.
- Account wire/native browser: authenticate on one domain and consume cookies on another; CSRF/Origin checks, rotation and logout across domains, immediate subsequent denial after revocation, account/tenant isolation, shared durable quotas, mixed/promote/recent profiles, concurrent password work and rejection at shared budgets, and cancellation while native work still runs. Use test-only observations/barriers to force domain crossover, not probabilistic routing or public worker-ID headers.
- Native crypto: global/local admission counters under stress, two distinct budgets, queued cancellation, executing abandonment, failure injection, exactly-once disposal/release, maximum simultaneous Argon2 workspaces, context cleanup after drain and OpenSSL domain-exit hook. No secret values in observations. All existing worker/native/bytecode/sanitizer/installed gates remain green.
- Installed package/generator: public and authenticated starters from separately staged packages, CLI count parsing/help and documented unsupported-mode failures. Compile-failure controls reject ordinary access to budget constructors, worker contexts and private transport handles. Update inventory and exact compiler artifacts; warning 8/74 remain errors.
- Run compiled inspection and `@test/discovery` first, then development `@all`, forced development tests, release `@all`, forced release tests, explicit native `@test/account_browser`, required installed/native gates and targeted new aliases through the existing switch. Never substitute an application database URL.
- After builds/tests finish, coordinate a short quiet window for alternating 1/2/4-domain public and database/account-backed fixtures, at least three rounds and higher concurrency controls. Retain all samples, source/binary hashes, CPU, latency, errors, managed allocation scope and RSS. Password operations have separate latency/resource tests; do not represent a public text benchmark as authenticated throughput.

One fresh independent final review checks the complete product/test/evidence diff. Fix substantive findings with reproducing regressions; retain qualified defaults, capability boundaries and honest performance limitations.

## Delivery and decisions left to the builder

Deliver the supported bootstrap API, demo and qualified generator options, scoped resource budgeting, real account/PG/native qualification, allocation profile and any measured safe transport change, updated trusted inventory/runbooks, and a reproducible report. Retain one-domain defaults and all production/PQ guards.

Builder choices: exact private module layout and type names; Memprof rate/stack grouping; bounded test scheduling; which measured allocation site to optimize; deterministic failure probes; precise schema-neutral help text. These choices may not weaken ownership, budgets, supported-mode refusals or verification.

The first-phase support matrix, 1–4 serving-domain range, static database partitioning, sequential startup and unchanged global crypto totals are recommendations made from the source audit. They are presented for design approval, not attributed to the user as previously chosen details.

## Design review

Before implementation, a fresh read-only builder check returned “nothing important left”. No further product questions were raised. Source exploration and compiled inspection were complete at that design checkpoint. The subsequent implementation, qualification and final review are recorded in the linked verification report.
