# Authenticated HTTP benchmark

The application was built from `ece4bc5` with the pinned OCaml switch using `dune build --profile release @all`. The client, listener and database ran on one Apple M1 Pro host with macOS 27.2 on arm64. PostgreSQL 15.20 used a disposable cluster and a private Unix socket with `fsync=on` and `synchronous_commit=on`. The listener used numeric loopback HTTP in the test environment.

The benchmark inspects the compiled application, runs its migrations, grants the fixture roles and preprovisions one account. The client visits the normal login form and submits its CSRF field, Origin and credentials. It verifies the 303 response and rotated cookies. All workers then share that one authenticated session. Each request opens a fresh TCP connection, as the listener closes the connection after the reply. Every protected GET must return HTTP 200 and the byte-for-byte expected rendered account page. The first authenticated page is checked for its visible sign-in marker and correctly scoped logout field before it becomes the reference body. The client also checks HTTP 403 before login and for the revoked session after logout.

Each concurrency level uses 60 warm-up requests, followed by 600 measured requests in a closed loop, with at most one request in flight per worker. Throughput divides validated responses by wall-clock time for the measured batch. Nearest-rank client latency starts before opening the connection and ends after HTTP parsing and response validation. Percentiles cover validated requests. Setup, login, warm-up and logout are outside GET throughput. The login POST observation is a single sample from each fresh cluster.

| Run | Concurrency | Validated GETs | Errors | Requests/s | p50 (ms) | p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 600 | 0 | 33.28 | 20.319 | 88.803 |
| 1 | 4 | 600 | 0 | 62.65 | 44.002 | 188.641 |
| 1 | 8 | 600 | 0 | 73.27 | 85.287 | 252.619 |
| 2 | 1 | 600 | 0 | 37.41 | 15.013 | 95.999 |
| 2 | 4 | 600 | 0 | 86.47 | 22.887 | 162.453 |
| 2 | 8 | 600 | 0 | 82.21 | 69.716 | 261.272 |

The login POST took 974.687 ms in run 1 and 1,232.136 ms in run 2. Both runs recorded zero warm-up errors. The protected GET takes the session gate lock and can update session idle state in its authorization transaction. All workers contend on the same account session. All processes share host CPU and storage, and host load was not controlled. The results describe this local fixture and run configuration.

## Reproduce

Run from a checkout with the qualified native prefixes and pinned switch described in the [development guide](../development.md). Set `PG_BINDIR` to the pinned PostgreSQL 15.20 binaries.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release @all
PG_BINDIR="$PWD/.postgres/install/bin" python3 -B test/with_postgres.py \
  --expect-server 15.20 --fsync --owned-tree python3 -B test/benchmark_account_http.py \
  _build/default/examples/demo/main.exe _build/default/test/account_login_setup.exe
```

Use `--concurrency`, `--requests` and `--warmup` after the executable paths to change the workload. The harness cleans up the listener and cluster. It prints measurements and aggregate error categories, with credentials and cookies held in process memory.
