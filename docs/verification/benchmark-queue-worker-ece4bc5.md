# Durable queue worker batch drain

Release build `ece4bc5` ran on an Apple M1 Pro with macOS 27.2 on arm64. Each run used a fresh PostgreSQL 15.20 database over a private Unix socket with `fsync=on` and `synchronous_commit=on`. Other development and verification processes shared this host.

The existing pooled producer submitted 888 zero-delay typed summary jobs through the normal submission service before timing began. The harness required all 888 commit confirmations and reconciled the exact operation IDs, queued job state, queue gate and linked work items in PostgreSQL. No producer ran during the drain. The worker used its separate database role and ran the normal `queue:work` CLI, including lease acquisition, the registered handler's committed receipt, and acknowledgement.

Each slot count used a separate 8-job warm-up invocation followed by three 96-job measured invocations. Each batch started a fresh process. Its wall time includes process and pool startup, job processing and process shutdown. The independent database verification after each batch is outside the timer. It checks that completed jobs are in the first-attempt terminal success state with linked receipts, and remaining jobs are waiting without receipts. The CLI must also confirm the exact batch count and zero errors, rejections, releases, terminalizations, lost leases or unknown outcomes.

| Run | Worker slots | Measured completions | Worker errors | Median jobs/s | 96-job drain times (s) |
| --- | ---: | ---: | ---: | ---: | --- |
| 1 | 1 | 288/288 | 0 | 27.01 | 4.404, 3.554, 3.265 |
| 1 | 2 | 288/288 | 0 | 41.69 | 1.378, 3.238, 2.303 |
| 1 | 4 | 288/288 | 0 | 44.64 | 2.675, 1.092, 2.151 |
| 2 | 1 | 288/288 | 0 | 67.13 | 1.973, 1.430, 0.818 |
| 2 | 2 | 288/288 | 0 | 59.20 | 1.622, 1.533, 2.049 |
| 2 | 4 | 288/288 | 0 | 65.80 | 1.678, 1.459, 1.459 |

The SQL evidence includes all 24 warm-up completions as well as the 864 measured completions per run. These measurements cover a single worker process at varying slot counts with a preloaded backlog, a small database handler and durable local commits. Slot counts run in ascending order and later batches have smaller backlogs. Batch times varied across repeats and the measurements do not establish a slot scaling curve. The batches do not measure individual job latency or time from submission to dispatch.

## Reproduce

Use the pinned switch and qualified native dependencies from the [development guide](../development.md). Run from the checkout root.

```sh
export PG_BINDIR="$PWD/.postgres/install/bin"
export FRAMEWORK_OPENSSL_PREFIX="$PWD/.postgres/openssl"
export FRAMEWORK_ARGON2_PREFIX="$PWD/.postgres/argon2"
opam exec --root .opam-root --switch . -- dune build --force --profile release -j 1 @test/queue/benchmark_worker
```

The fresh-process submission probes remain available as `@test/queue/benchmark_submit` and `@test/queue/benchmark_admission_profile`. The previous combined CLI submission and live completion-observation probe is `@test/queue/benchmark_worker_live`, and still requires an entirely successful fresh-process backlog before it can time the worker.

## Independent repeat after cursor integration

The integrated release working tree used the same worker and benchmark code as commit `9ca8bce`, with the query changes subsequently committed in `28e3240`. A fresh durable PostgreSQL 15.20 cluster confirmed all 888 completions on their first attempt and 888 linked receipts, including 24 warm-ups. The worker reported zero errors.

| Worker slots | Median jobs/s | Three 96-job batch times (s) |
|---:|---:|---|
| 1 | 214.36 | 0.4479, 0.4376, 0.4632 |
| 2 | 88.14 | 0.4641, 1.0892, 1.3289 |
| 4 | 46.38 | 0.9562, 2.0698, 2.5875 |

The one-slot median ranged from 27.01 to 214.36 jobs/s across the three runs. This variation on the shared host prevents using these measurements to select a production slot count.
