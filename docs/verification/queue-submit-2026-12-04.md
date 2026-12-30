# Queue submission through the local CLI

On December 4, 2026 the release CLI at `f743d9d` submitted 456 fresh operations to an owned PostgreSQL 15.20 database over a private Unix socket. The producer role submitted each job. The fixture verified that the gate count, job count and domain item count each reached 456. PostgreSQL reported fsync and synchronous_commit enabled.

| Concurrent CLI processes | Measured successes / attempts | Median successful submissions/s | Range of trial p95 latencies |
|---:|---:|---:|---:|
| 1 | 144 / 144 | 36.2 | 38–48 ms |
| 4 | 144 / 144 | 36.6 | 110–150 ms |
| 8 | 144 / 144 | 34.5 | 369–448 ms |

Each concurrency level had eight warm-up submissions followed by three closed-loop trials of 48 submissions. The host ran both clients and database without CPU isolation. Each timed call launched a new CLI process, opened its pool, submitted one job, read its JSON result and exited. No worker consumed the backlog during measurement. These figures describe operator-command latency. Long-lived application producers and worker throughput require separate measurements.

Run the opt-in benchmark with the local switch and pinned native dependencies configured:

```sh
opam exec --root .opam-root --switch . -- dune build --force --profile release @test/queue/benchmark_submit
```

## Long-lived producers and bounded workers

A release build using the typed producer at `6d5a4b1` reused one application pool across Eio fibers. All 888 submissions, including warm-up, committed and matched the physical gate, queue rows and associated domain items. Each measured trial submitted 96 fresh jobs, with three trials at each concurrency. Median throughput was 101, 160 and 164 successful submissions/s at one, two and four fibers respectively. At four fibers the individual trials ranged from 95 to 217/s on this shared host.

At `3b4bc21` the release worker consumed a backlog of 456 fresh jobs on PostgreSQL 15.20 with fsync and synchronous_commit enabled. Each timed trial started one CLI worker and waited for it to report 48 successful jobs. Eight jobs warmed each slot configuration. All 456 submitted jobs reached the succeeded state and had a durable receipt, including the warm-ups.

| Worker slots | Median completed jobs/s | Range across three measured trials |
|---:|---:|---:|
| 1 | 303 | 289–308 |
| 2 (default) | 421 | 395–430 |
| 4 | 330 | 311–336 |

In a separate live phase of the same run, four concurrent CLI producers submitted 96 additional jobs while a two-slot worker was running. Median time from starting a submission to observing both successful settlement and a committed receipt was 267 ms. The 95th percentile was 380 ms. The independent observer slept 25 ms between database reads, so the measurements include polling delay. The fixture used the local demo handler. These timings include no network service calls or production traffic.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release --force @test/queue/benchmark_pooled_producer
opam exec --root .opam-root --switch . -- dune build --profile release --force @test/queue/benchmark_worker
```

## Worker preload diagnosis

Two earlier release runs at `356b4e9` each confirmed 448 of 456 requested jobs. The old benchmark preserved acknowledged row counts and elapsed time but discarded individual CLI outcomes. The updated benchmark reports an allowlisted outcome histogram for every warm-up and measured trial. Three fresh private PostgreSQL 15.20 clusters on the same development host ran the release CLI from `a33f3d8` with the updated harness, fsync and synchronous commit enabled. Each run checked the physical gate count, queue rows and domain rows against confirmed submissions.

| Run | Confirmed / 456 | Eight-client trial 1 | Trial 2 | Trial 3 |
| --- | ---: | --- | --- | --- |
| Release benchmark | 450 | 46 committed, 2 unavailable | 45 committed, 3 unavailable | 47 committed, 1 unavailable |
| Independent rerun | 454 | 48 committed | 47 committed, 1 unavailable | 47 committed, 1 unavailable |
| Rerun with statement classification | 450 | 46 committed, 2 unavailable | 46 committed, 2 unavailable | 46 committed, 2 unavailable |

All 24 warm-up submissions and all measured submissions at one and four clients committed in each run. An observer classified the disposable PostgreSQL server's errors using fixed categories. The second run recorded two statement timeouts. The third recorded six, all on the `SELECT ... FOR UPDATE` that acquires the single producer admission row in `fw_job_gate`. Each matched a missing confirmation in the eight-client group at the aggregate level. The observed failure occurred during queue admission. The original two runs lack the records needed to attribute their individual failures. All three reruns stopped at the backlog completeness check, before worker timing. The database, CLI deadlines, request count and acceptance threshold retained their existing settings.

Use the release `@test/queue/benchmark_worker` command above to reproduce the workload. The `@test/queue/benchmark_reporting` gate checks code allowlisting, redaction, warm-up counts and successful-only latency calculation. The benchmark emits totals and fixed outcome names without returning CLI errors, operation keys, credentials or SQL.

## Time holding the admission row

Each fresh `queue:submit` process at `ea0c6fb` creates one pool and uses one backend. Before locking the admission row, it validates the private socket directory and expected producer login, initializes the PostgreSQL session, checks for unsafe role privileges at connection creation and checkout, and begins a read-committed transaction. Calls to `Work.with_access` use that same transaction. PostgreSQL enforces the role's column and sequence grants on its statements.

A fresh operation locks the single row in `fw_job_gate`, reads its physical count and clock floor, then probes the job key and domain item. A missing item needs no receipt read. The producer checks capacity, samples the database clock, validates the floor, inserts the job, conditionally updates the gate count and floor, and inserts the domain record before committing. Five typed statements on that path prepare on first use of the connection. For an existing key the producer instead locks any live job and checks the recorded intent, lifecycle and receipt, including retained evidence after pruning. These checks let a repeat resolve even when the queue is full.

An opt-in profile runs the fresh-client release benchmark against an owned PostgreSQL cluster. It times each successful gate SELECT and COMMIT on the backend. The elapsed interval between their completion messages approximates how long the transaction held the gate. It includes statement handling and the final commit. Server log timestamps resolve to one millisecond. The profile verifies coverage against the CLI confirmations and reports aggregate timings and available WAL counters for each client count. Logging is enabled only for the benchmark producer role, with parameter values suppressed.

The same release binary ran on separate fsynced PostgreSQL 15.20 clusters on a shared development host. Each eight-client group attempted 152 jobs, including eight warm-ups. Throughput is the median successful submissions per second across three 48-job measured trials. Every unsuccessful attempt shown below returned `unavailable`. The physical gate count, job rows and domain rows matched the confirmed total after each run.

| Eight-client run | Confirmed / 152 | Successful jobs/s | Gate SELECT p50 / p95 | Gate to COMMIT end p50 / p95 | COMMIT execution p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ordinary run 1 | 148 | 13.7 | — | — | — |
| Ordinary run 2 | 149 | 33.0 | — | — | — |
| Profile run 1 | 150 | 22.2 | 137 / 1188 ms | 40 / 111 ms | 35 / 82 ms |
| Profile run 2 | 144 | 13.1 | 219 / 1224 ms | 56 / 216 ms | 47 / 195 ms |

A separate timing run measured a median of 3.0 ms between completion of the gate SELECT and the start of COMMIT at eight clients. COMMIT accounted for a median 93.5% of the per-transaction elapsed interval. That cluster used `open_datasync` and recorded 63.9 ms of WAL write time across 450 confirmations at all client counts. A separate 10 ms activity sample at eight clients observed 5,744 active gate samples waiting on transaction-ID or tuple locks. Of 899 active COMMIT samples, 897 had no named PostgreSQL wait and two reported WALWrite. The observations localize most of the serialized interval to COMMIT. They leave its operating-system and storage costs unresolved. There is little measured time to recover by shortening evidence queries on this workload. The queue still holds the gate through committed publication and retains its capacity, idempotency and timeout guarantees.

```sh
opam exec --root .opam-root --switch . -- dune build --force --profile release @test/queue/benchmark_admission_profile
```
