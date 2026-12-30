# Supported multicore HTTP serving

The final release at `4ec8f8d9` served 27,274 and 49,660 median text requests/s at one and four serving domains with 32 clients. JSON throughput was 22,739 and 47,102 requests/s. With two independent authenticated sessions, median successful GETs/s at 1/2/4 domains were 1,034/996/932. The default is one serving domain. The original 22:01 UTC measurements and identities are retained below. The final scoped review approved all three repairs and their qualification evidence. Review record and implementation decisions (historical material omitted)

## Serving profiles

| Development/test profile | CLI serving domains | Owned resources |
| --- | --- | --- |
| Demo, public routes | 1–4 | Local registry |
| Demo, preprovisioned accounts (v1 or mixed password reads) | 1–4 | Local account service, account pool, token and password runtimes |
| Demo, password promotion or recent-password purposes | 1–4 | Selected dedicated role and profile on each worker. Combining recent-password with promotion remains unsupported. |
| Generated public starter | 1–4 | Local providers, registry and bindings to an immutable asset snapshot |
| Generated authenticated owner-notes starter, including its preprovisioned frontend variant | 1–4 | Local services, independently partitioned account and notes pools, local registry and asset bindings |
| Demo accounts with notices, generated registration or recovery, including frontend combinations | 1 | Counts 2–4 refuse startup before opening the selected resources. |
| Other stateful applications | Custom qualification required | The trusted factory owns capture discipline and any shared budgets. |

`serve --http-domains N` defaults to one. In that CLI path, the main domain serves requests and an account listener has two additional executor domains. The additive bootstrap API runs its one-worker case in a child serving domain. At N > 1, the CLI uses N serving domains plus one coordinator. An account listener adds 2N executor domains. Four account workers therefore configure 13 domains. These counts describe framework-configured OCaml domains. Kernel thread counts and process RSS also include runtime/library resources.

Each worker constructs its mutable services, route bindings, registry and optional sink locally. Immutable endpoint declarations, assets and reviewed synchronized objects may be shared. For example, a worker-local counter is independent on each worker, while a captured mutable global log buffer needs synchronization. Construction checks cannot establish arbitrary closure capture safety. Startup initializes workers sequentially, checks equal manifests, binds once and publishes readiness once. The demo enables persistent connections with the explicit `--keep-alive` flag. The generated starters use the default one-request connection mode. A persistent connection stays on its accepting worker. A process-wide connection cap covers all workers. Worker shutdown drains accepted work before resource release. [Bootstrap contract](../../lib/http/framework_http_bootstrap.mli)

Each logical PostgreSQL binding has fixed process totals. The runtime divides connections and waiting slots independently by quotient/remainder in worker order. Each worker requires at least one connection. The demo's four account connections and eight waiting slots give each of four workers one connection and two waiters. A local partition can saturate while another worker has spare capacity. Dedicated roles, private Unix sockets, lease ownership, transaction outcome handling and durable quotas continue to govern database operations. Token admission permits one active operation and eight waiting, and password admission permits one active operation and two waiting per process. The one active 64 MiB Argon2 workspace remains charged until native completion and abandoned-result cleanup. [Accounts](../accounts.md) · [PostgreSQL](../postgresql.md)

The loopback listener refuses production. The default database runtime requires private Unix sockets. Production ingress requires qualified PQ protocol negotiation, peer identity and an RSA-free trust chain. Local IPC relies on OS permissions. This qualification covers the listed application profiles on the recorded host. [Security requirements](../superpowers/specs/2026-12-03-post-quantum-security.md)

## Final release qualification

The workload sizes and three-round order match the historical measurements below. During the new window all 360,000 public requests succeeded. The 16,200 authenticated GET attempts comprised 9,334 successes and 6,866 expected overload refusals, with zero unexpected errors. All 8,100 two-client requests succeeded. Nine sequential password checks returned the expected 303, with session binding, cross-session CSRF refusal, logout and revocation verified. Window (historical material omitted) · Source and frozen inputs (historical material omitted)

| Clients | Case | Domains | Requests/s (range) | p95 ms | Listener CPU µs/req | Managed B/req | Peak RSS MiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 32 | text | 1 | 27,274 (27,261–27,619) | 1.43 | 53.0 | 21,106 | 22.8 |
| 32 | text | 2 | 40,306 (39,807–40,467) | 1.14 | 68.0 | 20,880 | 30.8 |
| 32 | text | 4 | 49,660 (46,588–50,067) | 1.01 | 85.0 | 21,332 | 44.6 |
| 32 | json | 1 | 22,739 (22,069–23,114) | 1.73 | 62.0 | 35,097 | 24.5 |
| 32 | json | 2 | 36,694 (35,039–37,044) | 1.22 | 74.0 | 34,822 | 33.1 |
| 32 | json | 4 | 47,102 (46,903–47,620) | 1.07 | 92.0 | 35,216 | 51.6 |
| 64 | text | 1 | 21,997 (21,230–26,749) | 3.73 | 69.0 | 21,671 | 26.2 |
| 64 | text | 2 | 31,886 (29,525–40,289) | 3.09 | 74.0 | 21,284 | 35.0 |
| 64 | text | 4 | 42,444 (40,302–51,410) | 2.44 | 89.0 | 21,572 | 49.9 |
| 64 | json | 1 | 22,650 (18,840–22,754) | 3.23 | 65.0 | 35,592 | 25.5 |
| 64 | json | 2 | 36,803 (31,319–37,019) | 2.25 | 79.0 | 35,169 | 36.5 |
| 64 | json | 4 | 45,638 (42,143–47,576) | 2.24 | 92.0 | 35,447 | 55.7 |

Both public sidecars record 128 simultaneous connections and 16 responses per persistent connection. The 64-client text samples had wider throughput ranges than the 32-client samples at each worker count. Across both public workloads and both client counts, four workers used more listener CPU per request and peak RSS than one. 32-client data (historical material omitted) · 32-client metadata (historical material omitted) · 64-client data (historical material omitted) · 64-client metadata (historical material omitted)

| Clients | Domains | Successful GET/s (range) | Successful p95 ms | Listener CPU µs/attempt | Managed B/attempt | Peak RSS MiB | 503s/2,700 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 1 | 1,034 (963–1,075) | 2.04 | 477.8 | 324,879 | 97.1 | 0 |
| 2 | 2 | 996 (989–1,009) | 2.26 | 588.9 | 328,020 | 120.1 | 0 |
| 2 | 4 | 932 (901–946) | 2.85 | 688.9 | 331,489 | 153.1 | 0 |
| 24 | 1 | 773 (761–852) | 16.04 | 233.3 | 109,136 | 99.1 | 2,273 |
| 24 | 2 | 742 (729–796) | 16.71 | 322.2 | 119,908 | 123.0 | 2,291 |
| 24 | 4 | 713 (595–748) | 17.74 | 522.2 | 118,649 | 155.7 | 2,302 |

Each 24-client overload run shared one account session. The reported 503 body covers multiple admission paths. Listener CPU excludes the database and driver. Throughput, latency, CPU, allocation and RSS are medians of three runs. The raw account records include the individual login latencies and kernel thread counts. Account controls (historical material omitted)

| Profile case | Managed samples | Estimated managed B/req | Plain GC B/req | Sampled-run GC B/req | External samples |
| --- | ---: | ---: | ---: | ---: | ---: |
| text | 11,157 | 21,791 | 21,986 | 22,791 | 331 |
| json | 18,268 | 35,680 | 35,990 | 37,435 | 1,010 |

The release profiler checked 4,096 complete responses per case. Its timing interval, sampling rate and GC accounting follow the historical attribution method below. Final raw profile (historical material omitted)

A worker-local log sink or provider release that raises out-of-memory or stack overflow through a finalizer or Eio aggregate stops the listener. On all three callback paths (request log, lifecycle log and provider release), real two-worker tests required the originating callback frame at the caller, both worker cleanups, zero response bytes and successful port reuse. The tests also checked that acquired request services and loggers were revoked and that failure during the Started event preceded provider acquisition. Earlier sibling-failure and cancellation tests also passed. [Worker callback checks](../../test/http_multicore/callbacks.ml)

The dev and release builds and forced test suites ran against the updated libraries. Each profile also freshly staged its public starter, authenticated starter with and without frontend, and registration/recovery extensions. The standalone registration, standalone recovery and combined extension executables advertised one domain and refused counts 2–4 before reading account settings. The public and preprovisioned executables advertised 1–4. The independently staged HTTP and native/bytecode Auth package gates, native Chrome account and paged notification gates, compiler policy checks, wire and transaction tests, and native sanitizer controls passed. These fresh runs supersede the earlier installation reuse evidence for the final artifacts. Qualification log identities (historical material omitted)

## Historical allocation attribution

One child serving domain linked the actual HTTP bootstrap. Its local factory built the same registry of 64 text endpoints, one numeric endpoint and one JSON:API endpoint as the scaling fixture. A separate control fiber on that domain bracketed the interval with START/STARTED and STOP. The client warmed up with 128 responses and checked exactly 4,096 measured responses per case, comparing the complete 128-byte text or 16-resource JSON:API body. Both cases used bounded keep-alive, one client, and a new client connection after warmup. The profiler sampled minor and major allocation at 0.001 samples/word, with callstack_size set to 32 raw frames. Symbolization can expand an inlined frame into multiple locations. Each observation adds its word-sample multiplicity. Estimated bytes equal samples × 8 / 0.001. A final yield and minor collection allow pending callbacks to run. Stopping the profile can still drop pending callbacks at the boundary. The profile is discarded before formatting stack locations.

Normal and Marshal samples estimate managed allocation. Custom and Map_file samples represent runtime-accounted external charges. They cannot measure arbitrary native allocations. Callback bookkeeping also allocates managed memory while sampling is suspended on that thread. An independent plain run took serving-domain GC deltas on the same interval and workload. Its pre/post live heap snapshots are process-wide GC observations following full major collections. The live-heap snapshots describe a warmed listener at two points. Measurements of listener RSS below are kernel lifetime high-water marks.

| Case | Managed samples | Estimated managed B/req | Plain GC B/req | Sampled-run GC B/req | External samples | Estimated external B/req | Plain live heap before → after (KiB) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| text | 11,160 | 21,797 (±1.9%) | 21,899 | 22,666 | 360 | 703 | 335.4 → 335.0 |
| json | 18,451 | 36,037 (±1.4%) | 35,833 | 37,355 | 991 | 1,936 | 335.4 → 335.0 |

Estimated managed bytes per request by nearest recorded framework frame

| Nearest frame | Text | JSON |
| --- | ---: | ---: |
| dispatch/response | 1,559 | 1,729 |
| handler/rendering | 141 | 14,104 |
| runtime/library (no framework frame) | 8,207 | 8,289 |
| scope/trace/output | 3,014 | 3,004 |
| transport/ingress | 8,877 | 8,912 |

Leading location pairs in estimated bytes per request

| Case | Managed | Externally charged |
| --- | --- | --- |
| text | `Eio_posix__Sched.run.fork.(fun)` ← `Stdlib__Effect.Deep.match_with.effc` (1,383) and `Lwt_dllist.add_r` ← `Eio__core__Cancel.move_fiber_to` (484) | `Stdlib__Bigarray.Array1.create` ← `Cstruct.create_unsafe` (463) and `Stdlib__Bigarray.Array1.create` ← `Eio__Buf_read.of_flow` (240) |
| json | `Stdlib__Buffer.resize` ← `Stdlib__Buffer.add_substring` (2,061) and `Stdlib__Bytes.sub` ← `Stdlib__Bytes.sub_string` (1,338) | `Stdlib__Bigarray.Array1.create` ← `Cstruct.create_unsafe` (1,648) and `Stdlib__Bigarray.Array1.create` ← `Eio__Buf_read.of_flow` (287) |

The largest text location is the Eio fork path. Its detached stack does not identify a single replaceable framework allocation. Request races, deadlines, cancellation and cleanup rely on these fibers. JSON’s largest location is buffer growth in the JSON:API encoder. The separately sampled external allocations include the Cstruct conversion before a claimed socket write and the connection-local input reader. Changing these lifetimes would require proof that writes cannot retain borrowed data. These observations did not identify a worthwhile, safely removable transport allocation. The implementation retains the profiler and makes no transport optimization or associated speedup claim.

For grouped attribution the nearest framework or fixture frame selects a category. A stack without a framework frame stays in the runtime/library category. Detached scheduler stacks may omit the original requesting fiber, so the profile cannot assign every scheduler allocation to a specific request stage. For a total with k word samples the relative standard error is approximately 1/√k under independent sampling. The table gives the approximate 95% sampling margin, 1.96/√k. This describes sampling noise within one run. Workload variance, truncated stacks, runtime attribution and interval boundaries add uncertainty beyond that estimate. [Profiler](../../test/http_multicore_profile/profile.ml) · Raw stack samples (historical material omitted) · [Grouping script](../../test/http_multicore_profile/summarize.py)

## Historical socket and database measurements

The peer confirmed previous heavy work had exited at 22:01:09 UTC. The frozen supervisor ran from 22:01:28 to 22:02:13 UTC on December 5 (December 6 local). The hold was released at 22:02:28 UTC. All 360,000 measured public requests succeeded. Of 16,200 measured account attempts, 9,425 succeeded and 6,775 received the expected 503 body under overload. There were zero unexpected errors. Warmup refusals are recorded separately. Coordination record (historical material omitted)

The historical public sidecars use `connection_cap: 16` for the maximum number of responses on a persistent connection. Each OCaml listener actually admitted up to 128 simultaneous connections across the process. New sidecars report both limits separately for the selected server variants and modes. A JSON null for the legacy Go server means its fixture configures no process connection cap. Reconnect mode allows one response per connection.

Public sockets used 32 and 64 concurrent clients. Every sample used a fresh listener, one preflight, 1,000 checked warmups and 10,000 measured requests. A frozen Go client compared each 200 response with the checked body and counted actual connections. Keep-alive allowed up to 16 responses per connection. The public fixture observed connection fibers and summed per-serving-domain GC deltas after registry construction through drain. Each workload used three rounds. Domain order rotated 1/2/4, 2/4/1, 4/1/2. The table gives medians of three runs, with the observed throughput range in parentheses.

| Clients | Case | Domains | Requests/s (range) | p95 ms | Listener CPU µs/req | Managed B/req | Peak RSS MiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 32 | text | 1 | 27,609 (27,514–28,013) | 1.43 | 53.0 | 21,100 | 22.7 |
| 32 | text | 2 | 41,027 (40,329–41,228) | 1.11 | 69.0 | 20,872 | 30.5 |
| 32 | text | 4 | 48,963 (47,816–49,564) | 0.99 | 87.0 | 21,338 | 44.7 |
| 32 | json | 1 | 23,625 (23,540–23,684) | 1.65 | 59.0 | 35,092 | 23.4 |
| 32 | json | 2 | 36,454 (36,333–36,581) | 1.22 | 75.0 | 34,812 | 33.4 |
| 32 | json | 4 | 48,208 (46,799–49,088) | 1.02 | 92.0 | 35,203 | 50.3 |
| 64 | text | 1 | 26,828 (26,343–27,084) | 2.82 | 56.0 | 21,607 | 24.5 |
| 64 | text | 2 | 41,233 (40,827–41,265) | 2.04 | 74.0 | 21,216 | 33.2 |
| 64 | text | 4 | 51,572 (51,516–52,165) | 1.88 | 92.0 | 21,713 | 48.3 |
| 64 | json | 1 | 21,678 (21,339–22,698) | 3.53 | 66.0 | 35,594 | 25.6 |
| 64 | json | 2 | 36,692 (36,530–37,091) | 2.26 | 79.0 | 35,162 | 35.6 |
| 64 | json | 4 | 50,076 (48,211–50,219) | 1.92 | 95.0 | 35,525 | 55.3 |

The account fixture used PostgreSQL 15.20 with fsync and synchronous_commit on, separate runtime and provisioning roles and a disposable private socket. Its uninstalled executable uses the demo source, with serving-domain GC brackets outside each request and graceful shutdown for final reporting. Account GETs used the demo default of one request per connection, on a fresh TCP connection for every attempt. Each listener handled 80 warmups and 900 measured requests. The two-client case used independent sessions. The 24-client overload control reused one session and its durable database state. Every successful GET matched the expected entire signed-in account page for that session. A generic 503 with the exact expected body counts as a refusal only in the overload control. Successful throughput excludes refused attempts. The fixture cannot distinguish each underlying cause of that generic status. The successful p95 excludes refusals. The GC denominator includes all measured and warmup attempts. Quantities below are medians across three samples, except the refusals column, which sums the measured refusals out of 2,700 attempts.

| Clients | Domains | Successful GET/s (range) | Successful p95 ms | Listener CPU µs/attempt | Managed B/attempt | Peak RSS MiB | 503s/2,700 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 2 | 1 | 1,038 (1,006–1,040) | 2.09 | 466.7 | 324,858 | 97.2 | 0 |
| 2 | 2 | 1,006 (992–1,016) | 2.19 | 577.8 | 327,897 | 120.3 | 0 |
| 2 | 4 | 911 (770–920) | 2.90 | 688.9 | 331,379 | 153.0 | 0 |
| 24 | 1 | 814 (511–814) | 16.51 | 233.3 | 110,840 | 99.3 | 2,257 |
| 24 | 2 | 687 (636–810) | 22.90 | 322.2 | 121,717 | 122.9 | 2,234 |
| 24 | 4 | 646 (640–682) | 20.79 | 555.6 | 117,845 | 155.7 | 2,284 |

The public fixture’s post-warmup kernel thread counts at 1/2/4 serving domains ranged over 12–22, 15–36 and 20–33 across both public workloads and client counts. The account fixture observed 7–8, 16–18 and 32–34 kernel threads. These are point-in-time counts from each listener process. The 1/2/4-domain account CLIs configure 3/7/13 OCaml domains respectively. In the two-client database case, four domains used a median 153.0 MiB peak RSS and 688.9 µs listener CPU per attempt, compared with 97.2 MiB and 466.7 µs at one. The shared-session overload case combines session-row contention and local pool capacity. Its differing refusal proportions also affect per-attempt CPU and allocation.

Password verification ran separately from account GET throughput. Nine preprovisioned accounts each supplied one real, sequential login POST. Every response rotated its anonymous cookie pair with a 303. The final control checked each durable account/session binding, logout, immediate revocation and cross-session CSRF refusal. These three observations per setting are individual latency samples.

| CLI domains | Login POST latency (ms) |
| ---: | --- |
| 1 | 99.4, 95.721, 96.249 |
| 2 | 110.677, 105.191, 95.992 |
| 4 | 151.519, 100.819, 97.103 |

Socket CPU is the listener’s measured process CPU delta, with Darwin’s sampling granularity. Account CPU excludes PostgreSQL and the Python driver, whose thread scheduling can limit the measured throughput. The raw records include client CPU, warmup observations and lifetime listener CPU/RSS. GC deltas exclude coordinator, executor and database allocations. Kernel RSS includes resident native memory and other process memory. A three-round range gives run-to-run spread on this machine. It is too small to establish a general scaling curve. Public 32-client samples (historical material omitted) · Public 64-client samples (historical material omitted) · Account samples (historical material omitted)

## Reproduction and qualification

Use the existing pinned local switch and its native OpenSSL, Argon2 and PostgreSQL prefixes. The measured release build used OCaml 5.5.2, Eio 1.6 and the previously qualified Go 1.27.4 darwin/arm64 client on a 10-core Apple M1 Pro with 16 GiB. The source identities and frozen executable hashes identify both the product and the uninstalled observers. The PostgreSQL server/tools and linked libpq, libcrypto and libargon2 were fingerprinted at freeze and on both sides of the timing window. Inputs (historical material omitted) · Earlier client qualification (historical material omitted)

`RUN` below denotes the existing-switch wrapper documented in the approved plan. From an ordinary checkout use `opam exec --root .opam-root --switch . --` with the reviewed native prefixes. Set `PG_BINDIR` to the installed PostgreSQL server binaries. These commands create only disposable fixture databases and profiles.

```sh
"$RUN" dune exec ./examples/demo/main.exe -- inspect --json
"$RUN" dune build @test/discovery
"$RUN" dune build @all
"$RUN" dune runtest --force
"$RUN" dune build --profile release @all
"$RUN" dune runtest --profile release --force
"$RUN" dune build --profile release @test/account_browser --force
"$RUN" dune build --profile release --force @test/http_multicore_accounts/crossover \
  @test/http_multicore_profile/allocation
"$RUN" python3 -B test/http_multicore_profile/drive.py \
  _build/default/test/http_multicore_profile/profile.exe --output profile.json
```

For the original qualification, dev and release runs of `test/test_http_consumer.py` and the generated authenticated ordinary/frontend installation drivers qualified independently staged packages. At that revision the staged native/bytecode Auth tests from `1cbce25` covered unchanged libraries, demos, manifests and Auth driver. In the HTTP driver module the Auth gate imports, the only edit was inside the HTTP-specific Kit qualifier. The remainder of the module compares byte-for-byte with that reference. Strict NEON and ASan/UBSan qualification used `test/json_simd/qualify.py --header lib/core/json_scan.h --guard test/json_simd/guard.c --require-neon --require-sanitizers`. The PQ vector driver used `test/test_crypto_pq_vectors.py test/test_crypto_pq_vectors.c _build/default/lib/crypto/crypto_artifact.path --sanitize` with the repository’s Darwin leak-detection setting. The earlier staged public and optional generated-app runs covered the generator, implementation and driver inputs at that revision. The first new HTTP installation gate exposed a stale expectation for fixture-only notification paging. The stock installed demo now explicitly verifies that route returns 404. The distinct paged demo runs its pagination checks. Both verify the stock POST form/JSON workflow and owner-specific revocation. This test-only correction followed the full suites and passed the scoped native and installed gates in both applicable profiles. The negative controls detected both an ordinary installation supplied to an expected frontend lane and a deliberately changed durable peer charge after a genuine 429. Gate evidence (historical material omitted) · Unchanged input identities (historical material omitted)

The historical public runs used `measure.py` at `15969fa`, with SHA-256 `412132557dabb7a095d3433907a62f5db2f86e3e1eaec33d60bf974a2f645fb3`. A later output-handling fix requires fresh JSONL and metadata paths together. A collision preserves existing evidence. If sampling stops after reservation, the driver retains the metadata and any completed rows. Five filesystem ownership checks and a mixed-server limit metadata check run under `@test/http_scaling/provenance`. Recorded inputs (historical material omitted)

For timing, freeze the release binaries from `test/http_scaling/server.exe`, `test/http_multicore_profile/account_listener.exe`, `examples/demo/main.exe` and `test/account_login_setup.exe` under the names below. Use the separately built and response-checked Go client from `test/http_scaling/loadgen` as `loadgen-bin`. The public timing driver uses Darwin socket accounting. These timing flags record the externally coordinated quiet window. The account driver verifies fsync, synchronous_commit, fixture ownership and input hashes.

```sh
"$RUN" python3 -B test/http_scaling/check_loadgen.py "$FROZEN/loadgen-bin"
"$RUN" python3 -B test/http_scaling/measure.py supported32 public32.jsonl \
  --fixtures "$FROZEN" --quiet-window-confirmed
"$RUN" python3 -B test/http_scaling/measure.py supported64 public64.jsonl \
  --fixtures "$FROZEN" --quiet-window-confirmed
"$RUN" python3 -B test/with_postgres.py --fsync --suite-timeout 300 --owned-tree \
  python3 -B test/benchmark_account_http.py "$FROZEN/demo" "$FROZEN/account-setup" \
  --observed-listener "$FROZEN/account-listener" --domains 1 2 4 --rounds 3 \
  --layout independent --concurrency 2 --requests 900 --warmup 80 \
  --overload-concurrency 24 --quiet-window-confirmed
```

The public driver expects the frozen OCaml server as `candidate-server`. Sample rows retain one record for every timed run, including successful throughput, latency quantiles, errors, warmup/connection/GC scope, CPU and RSS. Account rows also include warmup outcomes and measured refusals. The retained data contains timing counts, quantiles, resource measurements, hashes and stack locations. It excludes response payloads, SQL values, cookies, credentials and per-request identifiers.
