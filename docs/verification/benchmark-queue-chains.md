# PostgreSQL ordered queue chain timings

On this Darwin arm64 development host, eight-step chains took 35.0–35.9 ms at the median from submission through the last receipt-backed settlement. The same worker processing eight ordinary jobs took 29.9–30.0 ms. Atomic chain submission took 3.35–3.55 ms for eight jobs. Eight separately committed ordinary submissions took 7.59–7.73 ms. The worker spent more time settling the ordered steps, which also verify and activate the next eligible step.

Each pair of numbers gives the results of two separate release runs in chronological order, in milliseconds per group. Phase medians are calculated independently.

| Steps | Mode | Admission median | Worker median | End-to-end median | End-to-end p95 |
| ---: | --- | ---: | ---: | ---: | ---: |
| 2 | Ordinary | 1.97 / 1.86 | 5.43 / 5.17 | 7.43 / 7.08 | 9.34 / 9.13 |
| 2 | Ordered | 2.06 / 1.99 | 8.04 / 7.54 | 10.08 / 9.60 | 11.76 / 11.89 |
| 4 | Ordinary | 3.83 / 3.69 | 10.66 / 10.34 | 14.48 / 14.21 | 17.01 / 18.19 |
| 4 | Ordered | 2.51 / 2.53 | 15.60 / 15.50 | 18.00 / 18.12 | 22.33 / 26.12 |
| 8 | Ordinary | 7.59 / 7.73 | 22.19 / 21.73 | 29.95 / 29.98 | 48.16 / 43.42 |
| 8 | Ordered | 3.55 / 3.35 | 32.27 / 31.46 | 35.86 / 34.98 | 66.14 / 55.80 |

Each run used a fresh PostgreSQL 19.0 cluster with fsync and synchronous commit, private Unix sockets, a pooled producer and a separately credentialed pooled worker. Each group used the same payload, domain adapter and receipt-writing handler. The producer finished admitting the group before the worker claimed the first job. Sampling alternated ordinary and ordered groups. Each size and mode contributed 48 measured groups after two warm-ups. Startup, migrations, plan construction and final database verification ran outside the timing windows.

Each database contained 1,400 terminal jobs joined to their own domain records and receipts, including warm-ups, with 700 chain membership rows. Other test workloads shared the host. These results measure serial processing with warm pools. Contended throughput, memory use and remote-network latency require separate measurements.

Set `PG_BINDIR` to the PostgreSQL 19 server binaries and use the pinned switch. The alias starts its own database.

```sh
opam exec --root .opam-root --switch . -- dune build --force --profile release @test/queue_chain_benchmark/benchmark
```

## Terminal callback comparison

Two PostgreSQL 19.0 release runs on the Darwin arm64 development host
compared an ordered chain with a chain of the same length ending in a
success callback. For example, the eight-job callback group runs seven
ordered steps and one callback. Both groups use the same job declaration,
payload, worker and receipt handler. Neither configures a failure callback.
Timing starts at submission and ends after the last settlement.

| Jobs per group | Execution | End-to-end median, ms (run 1 / run 2) | End-to-end p95, ms (run 1 / run 2) |
| ---: | --- | ---: | ---: |
| 3 | Ordered steps | 43.5 / 35.3 | 152.7 / 79.2 |
| 3 | Final success callback | 44.1 / 27.6 | 149.8 / 78.7 |
| 5 | Ordered steps | 70.4 / 56.9 | 170.9 / 129.0 |
| 5 | Final success callback | 70.0 / 54.4 | 164.2 / 120.9 |
| 8 | Ordered steps | 159.9 / 90.4 | 301.1 / 228.9 |
| 8 | Final success callback | 127.5 / 88.9 | 355.6 / 232.4 |

Each run used a fresh fsync-enabled cluster and 48 measured groups for each
size and execution mode after two warmups. Modes alternated within each
size. Independent SQL checks found all 1,600 terminal jobs, domain records,
receipts and chain memberships per run, including 150 successful callbacks.
Framework builds and integration tests ran concurrently on the same host.
The run-to-run variation limits conclusions about the cost of an individual
callback. These measurements cover successful serial delivery only.

```sh
opam exec --root .opam-root --switch . -- dune build --force --profile release @test/queue_chain_benchmark/benchmark_callbacks
```
