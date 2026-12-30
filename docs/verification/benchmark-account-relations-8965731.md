# Account HTTP and PostgreSQL relations

Measured on December 5, 2026 on an Apple M1 Pro running macOS 27.2. The release build used checkout `8965731` with the pending `Catalog.has_columns` changes. Both workloads used disposable PostgreSQL 15.20 clusters on a private Unix socket with fsync enabled. The HTTP fixture also verified synchronous commit. The client, database and listener shared the host.

## Authenticated account page

Each row used a fresh loopback listener, 60 warm-up requests and 600 measured GET requests. All 3,600 measured responses and 360 warm-ups passed. Eight setup logins succeeded, all eight logouts were confirmed and cross-session CSRF was denied. CPU covers listener time during the timed batch. RSS is the listener lifetime peak and excludes the client and database.

| Clients | Sessions | Requests/s | Median ms | p95 ms | CPU seconds | Peak RSS MiB |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Shared | 354.52 | 2.368 | 4.548 | 0.47 | 96.2 |
| 1 | Independent | 405.41 | 2.324 | 3.086 | 0.44 | 96.1 |
| 4 | Shared | 1051.93 | 3.571 | 4.372 | 0.41 | 96.5 |
| 4 | Independent | 1005.11 | 3.676 | 4.978 | 0.42 | 96.6 |
| 8 | Shared | 1168.68 | 6.576 | 8.132 | 0.38 | 97.0 |
| 8 | Independent | 929.68 | 8.135 | 13.549 | 0.43 | 97.2 |

## Repository relations

The database contained 4,096 parents and 16,384 children. Each method had one warm-up and 20 measured trials. PostgreSQL statement logs confirmed one eager SELECT or 32 individual SELECTs per load, and one SELECT per parent filter.

| Operation | Work per trial | Median ms | p95 ms |
| --- | --- | ---: | ---: |
| Eager load | 128 children for 32 parents | 1.244 | 1.526 |
| Individual loads | Same rows, one query per parent | 7.970 | 17.604 |
| Parents with matching children | 32 selected from 64 candidates | 0.919 | 8.393 |
| Parents without matching children | 32 selected from 64 candidates | 1.006 | 3.886 |

These short local runs cover the account page and repository operations. Production capacity, sustained multicore scaling, remote PQ transport and a matched Laravel comparison remain unmeasured here.

To reproduce HTTP, follow the [account benchmark commands](benchmark-account-http-3425502.md#reproduce). With the same release environment and PostgreSQL binaries, run the relation fixture through the pinned switch:

```sh
opam exec --root .opam-root --switch . -- dune build --profile release --force @test/relation_benchmark/benchmark
```
