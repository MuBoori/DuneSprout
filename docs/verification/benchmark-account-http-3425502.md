# Authenticated HTTP with shared and independent sessions

The release application came from `3425502` and used the pinned OCaml switch. The benchmark compares a shared session with one independently authenticated account and session per concurrent client. The listener, client and PostgreSQL 15.20 ran on one Apple M1 Pro host with macOS 27.2 on arm64. PostgreSQL used an owned private Unix socket with `fsync=on` and `synchronous_commit=on`.

Each run preprovisioned and signed in eight accounts through the normal account routes. The fixture verified distinct cookie pairs, the database's account-to-session binding, and the single matching CSRF field in each account's logout form. Each client strand held a fixed cookie pair and verified both HTTP 200 and its full expected page on every GET. Both layouts kept the same eight authenticated sessions in the database. Shared workers all used the first pair, and independent workers used one distinct pair each. The benchmark confirmed that a different session's CSRF value could not log out the current session. It then logged out each account and verified that its old cookies produced 403 and the durable session gate returned to zero. Results contain counts and aggregate metrics.

Each point ran a fresh listener process with 60 warm-up and 600 measured `GET /account` requests. Clients connected over numeric loopback HTTP and opened a fresh TCP connection for each request. Runs alternated the order of shared and independent layouts at each level. Throughput counts validated responses per measured wall-clock second. Nearest-rank p50 and p95 cover client latency for successful measured requests and include network, session authorization, rendering and response validation. Setup, warm-up, logout and resource sampling are outside measured wall time.

Measured listener CPU is the delta between process CPU samples bracketing each measured batch. It includes all listener threads and has centisecond resolution on this host. The kernel peak resident set comes from `wait4` for that listener's lifetime. It includes startup, including the account password dummy hash, and the warm-up and measured work. JSON reports CPU seconds and peak RSS bytes. The table converts peak RSS to MiB using 1 MiB = 1,048,576 bytes. Python client usage and PostgreSQL usage are outside the process metrics. [Account startup](../../lib/auth/bootstrap/account_bootstrap.ml) · [Darwin resource usage units](https://github.com/apple/darwin-xnu/blob/main/bsd/man/man2/getrusage.2)

## Results

Both runs completed with zero request errors across 7,200 measured GETs and 720 warm-up GETs. Eight logins and eight logouts completed in each run. Login POST p50/p95 was 120.980/124.829 ms in run 1 and 125.276/155.919 ms in run 2.

| Run | Clients | Session layout | Validated GETs | Requests/s | p50 (ms) | p95 (ms) | Measured listener CPU (s) | Lifetime CPU (s) | Peak RSS (MiB) |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | shared | 600 | 296.18 | 2.904 | 6.187 | 0.59 | 0.829 | 94.66 |
| 1 | 1 | independent | 600 | 231.81 | 3.728 | 8.057 | 0.71 | 0.954 | 94.78 |
| 1 | 4 | shared | 600 | 624.53 | 5.883 | 10.454 | 0.61 | 0.857 | 95.48 |
| 1 | 4 | independent | 600 | 328.42 | 10.629 | 23.345 | 0.75 | 1.028 | 95.05 |
| 1 | 8 | shared | 600 | 357.03 | 20.591 | 35.448 | 0.77 | 1.068 | 95.53 |
| 1 | 8 | independent | 600 | 366.42 | 19.748 | 38.436 | 0.75 | 1.038 | 95.69 |
| 2 | 1 | shared | 600 | 204.75 | 3.456 | 8.250 | 0.72 | 0.983 | 94.91 |
| 2 | 1 | independent | 600 | 214.84 | 3.921 | 9.581 | 0.77 | 1.042 | 94.61 |
| 2 | 4 | shared | 600 | 478.49 | 7.514 | 16.557 | 0.66 | 0.929 | 95.16 |
| 2 | 4 | independent | 600 | 484.09 | 7.411 | 16.406 | 0.67 | 0.928 | 95.06 |
| 2 | 8 | shared | 600 | 311.29 | 22.323 | 47.712 | 0.73 | 1.002 | 95.58 |
| 2 | 8 | independent | 600 | 468.95 | 15.251 | 31.313 | 0.68 | 0.946 | 95.58 |

The single-client cases use the same account and session, and their throughputs varied from 204.75 to 296.18 requests/s. The four-client ordering changed between runs. At eight clients, independent sessions were faster in both runs, with a small difference in run 1 and a larger difference in run 2. Both layouts still run through the shared session gate and the account database pool, and every request measures the durable database path. Other activity on the host was uncontrolled. These observations characterize the tested workloads and leave the relative layout performance under controlled replication open. [Session authorization](../../lib/auth/service/session_repository.ml)

## Reproduce

Use the qualified dependencies and pinned switch in the [development guide](../development.md). Both commands create and clean up independent PostgreSQL clusters.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release @all
export PG_BINDIR="$PWD/.postgres/install/bin"
python3 -B test/with_postgres.py --expect-server 15.20 --fsync --owned-tree \
  python3 -B test/benchmark_account_http.py \
  _build/default/examples/demo/main.exe _build/default/test/account_login_setup.exe
python3 -B test/with_postgres.py --expect-server 15.20 --fsync --owned-tree \
  python3 -B test/benchmark_account_http.py \
  _build/default/examples/demo/main.exe _build/default/test/account_login_setup.exe \
  --independent-first
```

The earlier shared-session-only measurements used a different application revision and listener lifecycle. [Earlier benchmark](benchmark-account-http-ece4bc5.md)
