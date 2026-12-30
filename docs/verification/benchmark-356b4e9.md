# Queue and event performance on a shared development host

On December 4, 2026, release build `356b4e9` ran on an Apple M1 Pro with PostgreSQL 15.20 over a private Unix socket. Each benchmark used its own disposable database and verified that fsync and synchronous_commit were enabled. Other development and test processes shared the host. These measurements can guide follow-up profiling. Production capacity, CPU cost per request and peak memory require separate measurement.

| Pooled queue producer | Successful measured submissions | Median commits/s | Trial p95 latency range |
|---|---:|---:|---:|
| 1 Eio fiber | 288/288 | 634 | 1.99–2.72 ms |
| 2 Eio fibers | 288/288 | 643 | 2.28–10.97 ms |
| 4 Eio fibers | 288/288 | 1,045 | 5.63–10.84 ms |

Each setting had eight warm-up submissions and three closed-loop trials of 96. Database counts for jobs, work items and the queue gate matched all 888 acknowledged submissions, including warm-ups.

| Event status lookup | Successful measured reads | Median reads/s | Trial p95 latency range |
|---|---:|---:|---:|
| Absent event | 192/192 | 349 | 2.14–9.24 ms |
| Waiting deliveries | 192/192 | 285 | 5.99–60.89 ms |
| Pruned deliveries with receipts | 192/192 | 320 | 3.63–15.66 ms |

Each event trial repeatedly queried one key in a warm database containing 4,096 retained events, 8,192 deliveries and 4,096 live jobs. The harness checked both delivery states and receipt presence.

The first fresh-process CLI run acknowledged 448 of 456 submissions, including warm-ups. All eight missed confirmations occurred during the eight-client measured trials. Database counts matched the acknowledged submissions. The harness did not record individual failure causes. It stopped before worker timing because a partially populated backlog would invalidate that measurement.

A second run of the worker benchmark alone used the same settings and also confirmed 448 of 456 submissions. The eight misses again occurred at eight concurrent CLI processes. Neither run produced a worker throughput measurement.

Reproduce the workloads from the repository root with the configured local switch and native dependencies.

```sh
export PG_BINDIR="$PWD/.postgres/install/bin"
export FRAMEWORK_OPENSSL_PREFIX="$PWD/.postgres/openssl"
export FRAMEWORK_ARGON2_PREFIX="$PWD/.postgres/argon2"
opam exec --root .opam-root --switch . -- dune build --force --profile release -j 1 @test/queue/benchmark_pooled_producer
opam exec --root .opam-root --switch . -- dune build --force --profile release -j 1 @test/event_publication/benchmark_status
opam exec --root .opam-root --switch . -- dune build --force --profile release -j 1 @test/queue/benchmark_worker
```

## Pooled producer repeat on December 5

Release build `00334eb` ran the same durable PostgreSQL 15.20 workload while other builds and tests shared the host. The harness verified all 888 acknowledged submissions in the database, including warm-ups. Each row summarizes three trials of 96 measured submissions.

| Eio fibers | Successful submissions | Median commits/s | Trial p95 latency range |
|---:|---:|---:|---:|
| 1 | 288/288 | 190 | 3.32–25.00 ms |
| 2 | 288/288 | 1,376 | 1.96–45.63 ms |
| 4 | 288/288 | 764 | 5.30–33.21 ms |

Latency varied substantially between trials. These short shared-host runs do not establish a scaling curve or support a change to the default pool size.

## Integrated release baseline at 79ace0e

On December 5 the pooled producer and event status harnesses ran against isolated PostgreSQL 15.20 clusters on the shared development host. Both clusters used private Unix sockets and durable commits. Each row reports the median throughput and the range of trial p95 latencies over three measured trials.

| Operation | Successes / attempts | Median operations/s | Trial p95 range |
|---|---:|---:|---:|
| Submit, one Eio fiber | 288/288 | 884 | 1.27–1.63 ms |
| Submit, two Eio fibers | 288/288 | 1,651 | 1.33–1.55 ms |
| Submit, four Eio fibers | 288/288 | 1,422 | 4.95–10.14 ms |
| Look up absent event | 192/192 | 696 | 1.66–2.48 ms |
| Look up waiting deliveries | 192/192 | 445 | 2.28–2.91 ms |
| Look up pruned deliveries and receipts | 192/192 | 462 | 1.95–3.98 ms |

The database held all 888 acknowledged queue submissions, including 24 warm-ups. Event reads checked delivery state and receipt presence against 4,096 retained events, 8,192 deliveries and 4,096 live jobs. These timings cover local database workloads. HTTP response time, process memory, CPU cost and post-quantum transport overhead require separate measurements.

## Grouped-count release baseline at ec91825

The December 5 repeat used the same pooled producer and event workloads on PostgreSQL 15.20 with durable local commits. Each throughput figure is the median of three trials. Latency ranges cover the three trial p95 values. Other development work shared the host.

| Operation | Successful measured operations | Median operations/s | Trial p95 range |
|---|---:|---:|---:|
| Submit, one fiber | 288/288 | 1,047 | 1.13–1.26 ms |
| Submit, two fibers | 288/288 | 2,045 | 1.06–1.31 ms |
| Submit, four fibers | 288/288 | 1,461 | 4.52–8.28 ms |
| Look up absent event | 192/192 | 802 | 1.46–1.86 ms |
| Look up waiting deliveries | 192/192 | 406 | 3.09–3.79 ms |
| Look up pruned deliveries and receipts | 192/192 | 502 | 2.50–2.52 ms |

The queue harness confirmed 888 database rows including 24 warm-ups. The event harness verified the expected states with 4,096 retained occurrences, 8,192 deliveries and 4,096 live jobs. These workloads measure submission and lookup through the local database path. End-to-end HTTP, job execution, and matched Laravel comparison workloads need separate runs.
