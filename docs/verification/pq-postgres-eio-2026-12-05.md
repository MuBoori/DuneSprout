# PostgreSQL PQ transport with a real Eio pool

On December 5, 2026, the framework's existing Eio/Caqti driver executed typed, parameterized SQL against a PostgreSQL 19.0 backend authenticated with a dedicated ML-DSA-65 certificate. The private composition accepts an operator-owned helper and gives the caller a scoped Framework_db.Postgres.pool. The installed framework continues to expose its existing private Unix-socket configuration. [Mutual authentication and credential timing](pq-postgres-mutual-2026-12-05.md)

## Protocol and authority

The application process uses postgresql-ocaml 5.4.0+framework1 and the framework's qualified Caqti 3.1.0 driver. On Darwin, the resulting executable loads the project's existing libpq 15.20 dylib. Libpq connects to the private helper through its supported Unix-socket interface and retains SQL encoding, parameter binding, result decoding and asynchronous readiness handling. A separate helper process owns OpenSSL 3.5.10 and the private client credential. It reuses the previously verified direct TLS profile for PostgreSQL 19.0. The authorization boundary therefore includes both the helper binary and the server extension. This combination avoids depending on undocumented libpq poll transitions. A direct libpq TLS integration would need a supported pre-handshake configuration and verification gate. [libpq interface review](pq-postgres-interface-2026-12-05.md) [libpq connection parameters](https://www.postgresql.org/docs/19/libpq-connect.html) [libpq asynchronous parameterized commands](https://www.postgresql.org/docs/19/libpq-async.html)

The application starts the helper as its direct child with a fixed environment and lifetime pipe. The socket directory, credential directory, helper path and their ancestors must be provisioned by the operator. Both directories must be owner-only. The executable must be a regular file owned by the effective UID, executable and singly linked, with group/other writes disabled. The listener is Unix-only. On every accepted socket the helper checks the connecting process's effective UID and kernel PID against its designated parent. Darwin uses getpeereid and LOCAL_PEERPID. Linux uses SO_PEERCRED. A separate same-UID process was refused on both Darwin arm64 and Linux aarch64. Access by hostile code already controlling the operating-system account, application process or provisioning directory is outside this boundary.

The driver-stage identity has the exact subject CN=framework-driver, clientAuth purpose and its own key. The binding includes the exact server authority, db.test SAN, provisioned loopback port, database postgres and login fw_driver. The helper accepts only a bounded PostgreSQL 3.0 startup for that identity. It constructs a canonical startup with fixed UTF8 encoding and application name after peer verification, then requires an actual AuthenticationOk from the remote backend. A separate challenge peer sent AuthenticationCleartextPassword and received exactly the canonical startup, with zero password or other follow-up bytes. A separate CancelRequest or SSLRequest on the private socket is refused before any remote database connection. The framework closes its current connection for cancellation.

## Bounds and lifecycle

| Resource | Qualified bound or behavior |
| --- | --- |
| Helper processes | One supervisor plus at most two workers. At capacity the supervisor stops accepting and waits for a child exit. The kernel listen backlog is requested as two. Three pending local connections created two workers and zero remote database sessions. |
| Pool | Two active and two waiting in the private composition. The dedicated one-active, zero-waiting control returned Busy before its callback. |
| File descriptors | Worker and supervisor inherit a 32-descriptor hard limit. The supervisor closes extraneous inherited descriptors at startup. |
| Buffers | 16 KiB per direction in the relay. Per-socket send and receive budgets request 32 KiB and reject reported values above 64 KiB. Frame headers are incremental with a 1 MiB maximum per frame. Libpq, OpenSSL, kernel metadata and certificate allocations are additional. |
| Time | A five-second worker bootstrap deadline includes local startup, TLS and remote authentication. A worker exits 60 seconds after login. A live idle pool lost its expired session and obtained a new one on a fresh use. |
| Cancellation | During a stalled TLS handshake the remote peer received ClientHello and then EOF while the application and helper supervisor remained alive. During a row-lock wait, Eio canceled the transaction and the same pool served another query. |
| Shutdown | A local half-close terminated the authenticated connection. The supervisor revoked its workers on scope exit. A killed supervisor closed the worker lifetime pipe, the pool reported failure, and a fresh helper admitted another typed query on the same private path. A completed callback result and an unexpected helper exit have separate outcomes. Cleanup checks the original bound socket's device and inode. |

Readiness is emitted only after the listener, lifetime pipe, wake pipe and child-exit notifications are ready. Closing the announcement pipe before startup reproduced a stale socket in the initial prototype. The corrected helper removes its own recorded inode on a failed announcement and the same directory can then restart. A SIGKILL between bind and readiness can still leave an unacknowledged socket. In that case the owner has no established inode identity to remove. A fresh private directory restores service. The fixture kept a pre-existing stale socket intact and admitted the new scope in its own directory.

Local sockets carry PostgreSQL plaintext inside the trusted OS account. Each data direction adds a local kernel socket hop, the helper's 16 KiB user-space buffer and TLS processing. The worker can see queries and results in memory. It records neither. Independent cancel routing, COPY and replication protocols are outside the staged API. An interrupted connection can have an uncertain database effect.

## Database evidence

- A bound string containing SQL punctuation and a 50,000-byte value spanning multiple relay buffers round-tripped exactly. Typed insertion and selection worked, explicit rollback removed the second row, and a saturated pool denied another callback. The certified database role held only the synthetic table's tested column-level grants.
- A held row lock delayed an actual query. Eio cancellation closed the lease and the next checkout succeeded. Granting CREATEDB to an idle role made the framework refuse that warm checkout before the callback. After revocation a fresh connection succeeded.
- A deferred foreign key held a real COMMIT on the server. Once PostgreSQL was waiting in COMMIT, the fixture suspended the specific transport worker, released the database lock and observed the durable row from an independent administrative connection. Killing that worker suppressed acknowledgment. The caller received Commit_unknown and its callback ran once.
- The existing PG15.20 Unix endpoint suite passed 10 checks. The existing PostgreSQL transaction and pool suite passed 48. The dev and release installed framework-db package builds exposed the normal typed pool in bytecode and native consumers. Both ordinary compilers rejected the private transport and its generated executable-module alias.

## Matched local measurements

Each release run used the same PostgreSQL 19.0 fixture, role, parameterized lookup and warm checkout policy. Cold samples create a pool and open its first connection. Warm samples use the same pool. These are elapsed local latencies in milliseconds; the test did not measure a WAN.

| Transport | Cold median / p95, 8 samples | Warm median / p95, 48 samples |
| --- | --- | --- |
| Direct private IPC | 4.564 / 5.872 | 0.338 / 0.466 |
| PQ helper | 14.247 / 17.730 | 0.546 / 0.676 |

The supervisor sampled at 1,760 KiB RSS and its one authenticated worker at 6,352 KiB, including shared pages. An earlier run measured 1,808 and 6,192 KiB. The first two rapid cold-connect benchmark attempts terminated with a database error. A bounded counter identified immediate rejection while both prior workers were retiring. The supervisor now waits for SIGCHLD before admitting from the kernel backlog. The two-worker cap and all I/O deadlines are unchanged. Two additional successful matched runs measured helper cold medians of 13.980 and 14.001 ms and warm medians of 0.643 and 0.720 ms. A later matched repeat including the fragmented-value control measured direct cold 5.480/197.302 ms and warm 0.344/0.499 ms, with helper cold 15.371/17.632 ms and warm 0.846/1.163 ms. Eight observations give a noisy cold p95 on this shared host.

## Reproduction and coverage

Through the project's pinned switch, build the private probe with the release profile. Supply the three native prefixes from the mutual authentication stage. The long control measures the actual session expiry.

```sh
dune build --profile release test/pq_postgres/driver_probe.exe
python3 -B test/pq_postgres/driver_qualify.py \
  --pg-bindir "$QUALIFIED_SERVER_PREFIX/bin" \
  --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$SERVER_OPENSSL_PREFIX" \
  --eio-probe _build/default/test/pq_postgres/driver_probe.exe \
  --long-lifetime
python3 -B test/pq_postgres/check_driver_install.py --profile dev
python3 -B test/pq_postgres/check_driver_install.py --profile release
```

The complete driver run above used Darwin arm64. The standalone Linux peer-credential check compiled the same IPC admission header in a fresh, network-isolated, read-only Linux aarch64 container under UID 1000. It used cached image ID 12c8070375a6, no host mounts, dropped capabilities and no-new-privileges. It can be repeated with python3 -B test/pq_postgres/linux_peer_probe.py --image sha256:<64 hex>; since 2026-12-09 the script reaches the engine through test/pq_containers/engine.py (checked local socket, scrubbed environment, residual line), never pulls, and accepts only an exact local image ID. Production exposure still requires independent review, end-to-end qualification on each deployment platform, an operator-run trust/key rotation and revocation model, deployment ownership, and representative network failure and latency testing.

## Independent integrated run

Release revision `0546ffe` passed the full Darwin arm64 PostgreSQL 19 qualification, including the 60-second session-expiry case. Closing the readiness reader caused the helper to remove its recorded socket, and a new supervisor started in the same directory. The fixture also checked recovery using a fresh directory when an unacknowledged socket existed. Typed reads and rollback, cancellation during startup and a row lock, and recovery after a lost COMMIT acknowledgment passed. An independent connection observed the committed row, and the callback ran once.

| Transport | Cold median / p95, ms | Warm median / p95, ms |
| --- | ---: | ---: |
| Direct private Unix socket | 4.772 / 5.826 | 0.317 / 0.392 |
| Mutually authenticated PQ helper | 21.842 / 57.620 | 0.739 / 0.932 |

Both paths used the same loopback host and database during concurrent development builds. The cold measurements include startup of a new pool and its first connection. The sample sizes were eight cold and 48 warm per path. The helper supervisor sampled at 1,808 KiB RSS and its active worker at 6,288 KiB RSS, including shared pages.

A separate two-endpoint run qualified authenticated reads through physical replay pause, loss and promotion. [Read routing qualification](pq-postgres-routing-2026-12-05.md)
