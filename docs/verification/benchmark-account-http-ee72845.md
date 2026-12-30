# Authenticated HTTP with eight independent sessions

The release demo built at `ee72845` served 12,000 validated account-page requests in 92.523 seconds on an Apple M1 Pro running macOS 27.2. Eight clients used eight distinct accounts. The client and listener used loopback HTTP with a fresh connection per request. PostgreSQL 15.20 used a private Unix socket in a fresh disposable cluster with fsync and synchronous commit enabled.

| Successful GETs | Errors | Requests/s | Median latency | p95 latency | Listener CPU during batch | Peak listener RSS |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 12,000 | 0 | 129.70 | 35.621 ms | 214.792 ms | 15.78 s | 95.97 MiB |

All 600 warm-up reads succeeded. Each client checked the entire account page including its session-specific CSRF form. The harness checked session ownership in PostgreSQL, rejected a cross-session logout token, and verified all eight logouts. The CPU figure covers the listener during measurement. The kernel RSS high-water mark covers its lifetime. PostgreSQL and client resource consumption are outside both figures.

Other builds and integration suites shared the machine. The figures describe one completed run under that load. An earlier 60,000-request attempt hit the disposable fixture's 180-second deadline before emitting batch measurements. That attempt supplies no throughput or latency result. Capacity planning and framework comparisons require controlled, matched workloads.

## Reproduce

Use the [account benchmark setup](benchmark-account-http-3425502.md#reproduce), build the demo and account setup executables in release mode, and run from the project root.

```sh
PG_BINDIR="$PWD/.postgres/install/bin" python3 -B test/with_postgres.py \
  --expect-server 15.20 --fsync --suite-timeout 600 --owned-tree \
  python3 -B test/benchmark_account_http.py _build/default/examples/demo/main.exe \
  _build/default/test/account_login_setup.exe --layout independent \
  --concurrency 8 --warmup 600 --requests 12000
```
