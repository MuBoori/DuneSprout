# Durable write to verified standby visibility

Two release runs at source revision `fdec9b2` exercised an owned PostgreSQL
19.0 primary and physical standby on one Apple M1 Pro running macOS 27.2.
Each run used the installed operator policy and physical credential packer
with the uninstalled supervised relay on IPv4 loopback. The stream used
mutual post-quantum TLS. Development and verification jobs shared the host.

| Run | Measured rows verified | Median primary commit observation (ms/batch) | Median standby visibility observation (ms/batch) | Standby visibility range (ms/batch) |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1,792 | 16.53 | 38.55 | 36.62–42.52 |
| 2 | 1,792 | 11.62 | 28.97 | 27.73–29.90 |

Each transaction inserted 256 new primary-keyed rows with 512 bytes of
deterministic text per row. One warm-up transaction preceded seven sequential
measured transactions. The primary used `fsync=on` and
`synchronous_commit=on`. Timing began before launching the primary `psql`
process and included generating and inserting the rows, committing the
transaction, and reading the primary's flushed WAL position.

The visibility timer stopped when a local standby query confirmed recovery
mode, receive and replay positions at or beyond that fence, all 256 keys in
the expected range, and the exact payload for every key. Both timers include
local client-process overhead. Standby observation includes polling and value
verification. A single authenticated WAL sender remained active across all
eight transactions. Connection setup, policy admission, reconnect and the
forced-failure controls ran outside the timed window. These results describe
sequential batch visibility on this host. Concurrent workload capacity and
cross-host latency require separate measurements.

## Reproduction

Run the installed operator qualification twice with the approved local
PostgreSQL 19 and OpenSSL toolchain paths. Each invocation owns its clusters
and prints a JSON record containing per-batch timings in microseconds.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/pq_postgres/check_operator_install.py \
  --profile release --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL" --measure-replay
```
