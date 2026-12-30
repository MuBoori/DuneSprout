# PostgreSQL queue uniqueness cost

Two release runs on fresh PostgreSQL 19.0 clusters measured enqueue through successful worker settlement. Both runs used private Unix sockets, fsync, synchronous commit, one pooled producer, and one separately credentialed pooled worker. The ordinary and unique job declarations used the same payload, domain adapter, and receipt-writing handler. The unique declaration reacquired one shared scope after each settlement.

| Run | Job policy | Enqueue median (ms) | Worker median (ms) | Lifecycle median (ms) | Lifecycle p95 (ms) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | Ordinary | 1.019 | 2.692 | 3.718 | 4.990 |
| 1 | Unique while active | 1.061 | 3.552 | 4.609 | 5.626 |
| 2 | Ordinary | 1.075 | 2.965 | 4.059 | 6.009 |
| 2 | Unique while active | 1.214 | 4.057 | 5.282 | 6.719 |

Each run warmed up with six jobs per policy, then alternated block order across four rounds of 24 jobs per policy. The table reports the median across each round's statistic. The worker window includes claim, business effect, receipt, and settlement. The total also includes producer admission and its durable commit. Startup, schema installation, and connection pool creation are outside these windows. Other builds shared the machine during measurement.

All 408 jobs, including warm-ups, produced a domain record and a receipt. Both databases ended with zero active uniqueness reservations. The second run also joined every receipt back to its expected terminal job and operation ID. The timings cover uncontended, sequential successful jobs. They do not measure suppression under competing producers, crash recovery, or backlog throughput.

Run from the checkout with the pinned switch and a PostgreSQL 19 server binary directory in `PG_BINDIR`. The fixture starts its own cluster.

```sh
opam exec --root .opam-root --switch . -- dune build --force --profile release @test/queue_uniqueness_benchmark/benchmark
```
