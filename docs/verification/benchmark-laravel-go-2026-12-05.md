**OCaml framework compared with Laravel Go — 2026-12-05**

This local HTTP benchmark compares the project's pinned revision `38137e3db0e8ab2868d863b64e596ccaeae83af3` with official **Laravel Go v0.2.0**, source revision `1e08ef38b3d1d36472d5587814714397d28b703c`, compiled using Go 1.27.4. The OCaml fixture uses OCaml 5.5.2 and Dune 3.25.0. The Go fixture uses `laravel.New`, the real HTTP kernel and the stateless API routing group described in the [official routing documentation](https://laravel.com/go/docs/routing). This is a comparison of these specific endpoint implementations and runtime configurations.

On this run, Laravel Go delivered higher median request throughput on all tested endpoints. The OCaml fixture used less peak resident memory. With default Go runtime parallelism, OCaml also used less CPU per request; restricting Go to one runtime execution slot reversed that CPU result on the two endpoints checked. The primary run allowed Go multiple cores while OCaml used one Eio I/O domain. Runtime configuration matters to the comparison.

**Throughput.** Values are the median of three separate batches; brackets show the minimum and maximum of those three batch results. No accepted slow samples were discarded. Higher requests per second is better.

| Endpoint | Concurrent clients | OCaml requests/s [range] | Laravel Go requests/s [range] | Go / OCaml |
|---|---:|---:|---:|---:|
| Text, 3 routes | 1 | 4,579 [4,570–5,092] | 5,565 [5,552–6,083] | 1.22× |
| Text, 66 routes | 1 | 4,418 [2,036–4,564] | 5,146 [5,116–5,371] | 1.16× |
| Numeric ID, 66 routes | 1 | 4,558 [4,404–4,639] | 5,385 [5,218–5,434] | 1.18× |
| JSON, 66 routes | 1 | 4,328 [4,233–4,345] | 5,123 [5,030–5,170] | 1.18× |
| Text, 3 routes | 8 | 15,580 [15,035–15,751] | 18,946 [18,905–19,644] | 1.22× |
| Text, 66 routes | 8 | 14,860 [14,432–15,631] | 17,863 [17,812–18,296] | 1.20× |
| Numeric ID, 66 routes | 8 | 13,788 [13,590–15,641] | 18,683 [18,423–18,775] | 1.36× |
| JSON, 66 routes | 8 | 12,926 [12,917–13,167] | 17,552 [17,324–18,226] | 1.36× |
| Text, 3 routes | 32 | 16,248 [16,137–16,950] | 20,422 [20,274–20,637] | 1.26× |
| Text, 66 routes | 32 | 15,529 [10,597–15,945] | 19,860 [19,385–20,959] | 1.28× |
| Numeric ID, 66 routes | 32 | 15,631 [14,974–15,760] | 20,812 [19,680–21,120] | 1.33× |
| JSON, 66 routes | 32 | 12,517 [11,827–12,803] | 20,280 [19,820–20,803] | 1.62× |

**Latency at 32 concurrent clients.** These are medians of each batch's percentiles, not percentiles pooled across batches. The closed-loop client measures a complete local HTTP request and response, including opening and closing its TCP connection. Lower is better.

| Endpoint | OCaml p50 / p95 / p99, ms | Laravel Go p50 / p95 / p99, ms |
|---|---:|---:|
| Text, 3 routes | 1.946 / 2.241 / 2.423 | 1.523 / 2.027 / 2.418 |
| Text, 66 routes | 2.042 / 2.379 / 2.646 | 1.472 / 2.029 / 2.476 |
| Numeric ID, 66 routes | 1.958 / 2.247 / 2.485 | 1.508 / 1.980 / 2.319 |
| JSON, 66 routes | 2.412 / 2.811 / 3.073 | 1.513 / 2.123 / 2.585 |

**Server resources at 32 concurrent clients.** CPU is approximate process CPU time per validated request, from `ps` snapshots with centisecond resolution. Resident memory is process-lifetime peak RSS from macOS `wait4`, including startup and warmup, and excluding the client. Values are medians across three server processes per cell.

| Endpoint | OCaml CPU, µs/request | Go CPU, µs/request | OCaml peak RSS, MiB | Go peak RSS, MiB | OCaml / Go average CPU cores during batch |
|---|---:|---:|---:|---:|---:|
| Text, 3 routes | 58 | 132 | 15.6 | 30.9 | 0.95 / 2.68 |
| Text, 66 routes | 61 | 132 | 15.8 | 31.2 | 0.92 / 2.62 |
| Numeric ID, 66 routes | 59 | 135 | 15.8 | 31.2 | 0.91 / 2.81 |
| JSON, 66 routes | 74 | 154 | 15.5 | 31.7 | 0.93 / 3.12 |

**Go runtime parallelism control.** A separate paired run repeats text and JSON with 32 clients and `GOMAXPROCS=1` for the Go server. It has three batches per endpoint and implementation, the same 1,000-request warmup and 10,000 timed requests per batch, and 120,000 validated responses with zero errors. OCaml was measured again alongside Go. This limits Go's simultaneous runtime execution; it is not OS CPU affinity or a hard hardware CPU quota. Both servers averaged approximately one CPU core during these batches.

| Endpoint | OCaml requests/s [range] | Go P=1 requests/s [range] | Go / OCaml | OCaml / Go CPU, µs/request | OCaml / Go peak RSS, MiB |
|---|---:|---:|---:|---:|---:|
| Text, 66 routes | 16,135 [15,259–16,278] | 20,469 [20,256–20,516] | 1.27× | 59 / 48 | 15.8 / 26.9 |
| JSON, 66 routes | 12,819 [12,523–12,888] | 18,137 [17,968–18,311] | 1.41× | 73 / 55 | 15.5 / 27.3 |

Go remains faster in this control and uses less CPU per request than OCaml. Its memory footprint also falls relative to its default parallelism setting, while remaining higher than OCaml's. The default-run CPU difference should therefore not be presented as an inherent OCaml efficiency advantage.


**Setup and checks.** The host is an Apple M1 Pro with 10 logical CPUs and 16 GiB RAM. It is a desktop machine with background applications, without CPU affinity or a dedicated external load generator. The other project agent paused heavy builds/tests for the measurement window. The recorded pre-run CPU idle samples were approximately 78–83%; memory compression was already present.

The OS reported `macOS-27.2-arm64-arm-64bit-Mach-O`. The OCaml server was built with the existing local switch and Dune's release profile, using `-j 2`; the temporary Go programs used `go build -mod=readonly -p 2 -trimpath` after dependency resolution. Build parallelism is unrelated to runtime parallelism. The native Go client uses `GOMAXPROCS=4`; the Go server uses its default runtime configuration on this 10-CPU host. The busiest measured client batch averaged 2.64 CPU cores. This is not proof that the load generator can measure maximum server capacity.

Both servers bind to `127.0.0.1` and serve HTTP/1.1 with one request per TCP connection. Go keep-alive was explicitly disabled to match the existing OCaml transport's connection-closing behavior. No TLS, database, authentication, sessions, queue jobs or remote services are exercised. OCaml uses `FRAMEWORK_ENV=test` for this development fixture; Go uses `APP_ENV=production`, debug disabled, memory-backed infrastructure and an ephemeral in-memory application key. Logging is suppressed in both fixtures. These settings do not establish equivalent production security behavior or post-quantum protocol enforcement.

The text handlers allocate the same 128-byte body. The numeric handlers accept canonical positive signed 64-bit IDs and return the same 14-byte body. The JSON handlers encode the same 16 records into a 1,327-byte JSON:API document on every request; OCaml uses its typed, size-bounded JSON:API facade, and Go uses typed structs with `web.JSON`. Their validation, middleware and serialization work are not identical. The fixtures explicitly declare either one or 64 static text routes, plus one numeric route and one JSON route, for totals of 3 or 66 declared GET routes; these counts do not assert that framework-provided implicit routes are identical. The 66-route static workload hits the final registered text route.

The accepted run contains **720,000 validated timed responses, zero errors**, across 72 blocks: four endpoints × three concurrency levels × two implementations × three rounds. Each block starts a fresh server, performs 1,000 warmup requests, then times exactly 10,000 requests. Case, concurrency and framework order vary between rounds. Timed batches lasted 0.473–4.912 seconds; these short batches are exploratory measurements, not a sustained-load or soak test.

The client checks HTTP 200 and exact expected body bytes on every response. Preflight checks JSON semantic equality and equal sizes across implementations, valid numeric boundaries, invalid-ID rejection and absence of session cookies. It deliberately supplies an incorrect expected body and confirms that the client fails. The OCaml typed handler's compiled manifest also passed the existing policy checker. Framework implementation files were not changed, and this benchmark did not rerun the entire framework test suite.

Initial duration-based and unpaced trial runs exhausted macOS source ports or socket buffers. Those incomplete runs are excluded entirely from these tables. The accepted harness binds reusable loopback client ports with `SO_REUSEADDR`, uses disjoint warmup and measurement port ranges, and waits before starting a block until `net.inet.tcp.pcbcount` is below 50,000. It changes no OS settings. Cooldown totals 364.6 seconds, all outside measurements; the largest recorded post-block socket count is 71,837. TCP teardown, loopback scheduling and socket-table state still contribute to the measured cost.

One accepted OCaml single-client text batch was substantially slower (2,036 requests/s, versus approximately 4,400–4,600 in the other two batches). The 32-client OCaml text group also spans 10,597–15,945 requests/s. These slower batches are retained in the displayed ranges; their causes were not established. Short measurements on a shared desktop are noisy, so medians and ranges should be read together.

These measurements support a narrow conclusion: on this host and these routes, the Go fixture provides more throughput, and the current OCaml fixture uses less peak resident memory. CPU cost changes materially with Go runtime parallelism; the P=1 control favors Go on the two endpoints checked. These results do not establish language-wide performance rankings, production readiness, full Laravel parity, database throughput, TLS performance or capacity under sustained real traffic. A separate-machine, sustained-load test would answer different questions.

The raw results (historical material omitted), summary (historical material omitted), metadata (historical material omitted), P=1 control results (historical material omitted) and fixtures and rerun instructions (historical material omitted) preserve the measurements and their provenance. The benchmark harness and measured binaries remain under `.audit/benchmark-laravel-go-20261205`. Temporary compiler downloads and build caches are removed after measurement; existing project toolchains and other agents' artifacts are retained.
