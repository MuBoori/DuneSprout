# PostgreSQL role preparation benchmark

Preparing the unchanged runtime role proof increased median successful
throughput from **3,529 to 6,226 requests/s** (+76.4%) in this paired
single-domain test. Median successful p95 fell from **2.576 to 1.514 ms**.
Median measured listener CPU per 4,096 successful reads fell from 0.549 s to
0.398 s. All 24,576 measured attempts completed successfully with zero
denials or unexpected errors. All 3,072 warmup requests succeeded.

The only product source difference was the preparation policy for the
role-proof query. Both versions execute the same SQL on each checkout,
including on reused physical backends. The [component and plan
evidence](postgres-role-proof-components-2026-12-05.md) records the
warmed privilege-drift test and separates PostgreSQL planning from
execution. The executables in this report omit the component probes.

## Method

Both release-installed consumers used the normal one-domain POSIX listener
with two database connections, 16 aggregate waiters, and eight HTTP
connection slots. The client ran eight concurrent request loops with
`GOMAXPROCS=2`. The route served one typed read of a 128-byte note on each
`GET /notes/17`. Both consumers used the same 64 seeded rows, protected
loopback authority, private database socket, and column-limited role. The
preflight verified the measured row, the adjacent row with different bytes,
the missing ID, and two ready database backends. The harness verified that
both connections drained after each listener exited.

Three pairs alternated Direct/Static, Static/Direct, and Direct/Static. Each
sample used a fresh listener in the same disposable PostgreSQL cluster and
a fresh checked Go client for 512 warmup requests and 4,096 measured
requests. HTTP keep-alive used the normal 16-request and two-second idle
limits. Both variants used the same 25-second request, two-second pool
checkout, 20-second SQL statement, and 15-second lock deadlines.

The host was macOS 27.2 arm64 on an Apple M1 Pro with ten logical CPUs.
OCaml was 5.5.2, Dune 3.25.0 and Go 1.27.4. PostgreSQL 19.0 ran with
`fsync=on`, `synchronous_commit=on`, `shared_buffers=128MB`,
`max_connections=100`, `work_mem=4MB`, `wal_level=replica`, and
`unix_socket_permissions=0700`. Timing ran in a coordinated engineering quiet
window on a shared desktop. Ordinary host background activity remained.

CPU covers the listener's user plus system CPU from after warmup through
the measured client exit. RSS is the process lifetime high-water mark
including startup and shutdown. PostgreSQL CPU, PostgreSQL RSS, and
allocations were not measured. These samples establish the effect for
this local workload and fixed connection budget.

## Results

Every round submitted and completed 4,096 successful requests. Attempted,
completed and successful rates are equal because no response failed or
returned 503. Latencies describe successful responses. The first table
reports medians across the three rounds per variant.

| Policy | Successful/s | p50 / p95 / p99 (ms) | Listener CPU (s) | Peak RSS (MiB) |
| --- | ---: | ---: | ---: | ---: |
| direct | 3,528.7 | 2.204 / 2.576 / 2.781 | 0.549 | 17.00 |
| static | 6,225.5 | 1.267 / 1.514 / 1.655 | 0.398 | 16.92 |

| Round | Policy | Successful/s | p50 / p95 / p99 (ms) | Listener CPU (s) | Peak RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | direct | 3,528.7 | 2.204 / 2.576 / 2.847 | 0.553 | 17.03 |
| 1 | static | 6,077.0 | 1.296 / 1.515 / 1.655 | 0.398 | 16.92 |
| 2 | static | 6,239.1 | 1.266 / 1.514 / 1.690 | 0.400 | 16.91 |
| 2 | direct | 3,516.6 | 2.243 / 2.582 / 2.781 | 0.549 | 16.98 |
| 3 | direct | 3,591.6 | 2.199 / 2.489 / 2.758 | 0.541 | 17.00 |
| 3 | static | 6,225.5 | 1.267 / 1.470 / 1.586 | 0.397 | 16.97 |

## Artifacts

The [matched runner](../postgresql.md#matched-http-benchmark) used
`--direct-source` and its default three-pair measurement parameters.

| Artifact | Source commit or SHA-256 |
| --- | --- |
| Direct source | `212dd01d32290c7a9d215d92fd965e513f3b4d33` |
| Static source | `0965b7633123b97c1b0060b5225f3ddd1dbfec47` |
| Direct installed binary | `f9768982bf0dca19a8f05c614467a55334f649ef1a4bed7af05cc413605637a5` |
| Static installed binary | `abd55050b4a6b424115fcfffd34835e04115f11bb7a789c26e310f29f200cd7e` |
| Go load generator | `e3f4ed56562906dafff19021e3de94019c6fecfcd2b934c16746917904bfaafc` |
| PostgreSQL executable | `26785beaa1f6e42ae682794edd86b21b37edc6a61f4a5e1009d37a8e658a3197` |

Raw metadata, per-round measurements, and medians (historical material omitted).
