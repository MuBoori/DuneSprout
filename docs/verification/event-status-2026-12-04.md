# Durable event status at capacity

The release benchmark called the typed report status API from one long-lived OCaml process using a PostgreSQL 15.20 cluster on a Unix socket. Both fsync and synchronous commit were enabled. The fixture verified 4,096 retained occurrences, 8,192 deliveries, 4,096 live jobs and 4,096 retained receipts before timing.

| Lookup | Before, lookups/s | After, lookups/s | Before p95, ms | After p95, ms |
|---|---:|---:|---:|---:|
| Unknown event ID | 107 | 764 | 10.35 | 1.85 |
| Two waiting listeners | 87 | 437 | 14.88 | 2.99 |
| Two pruned jobs with receipts | 90 | 506 | 12.97 | 2.61 |

Each column shows the median of three trials for that lookup. Each trial warmed up three times, then timed 64 sequential calls for the same ID and checked every returned state. Both builds returned the expected result on all 576 timed calls. This measures warm repeated lookups on a shared development host. Random IDs, concurrent writers, HTTP, TLS, and end-to-end request handling require separate measurements.

The baseline used benchmark commit `994910f`. The measured revision `b1e2907` combined all eight candidate delivery keys into one parameterized lookup and used indexable equality for required SQL parameters. Nullable parameters retained their null-safe semantics. The two changes were measured together.

With the project's native dependencies configured and `PG_BINDIR` pointing to the PostgreSQL binaries, reproduce the run from the repository root.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release --force @test/event_publication/benchmark_status
```
