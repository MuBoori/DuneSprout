# Prerequisites for guarded PostgreSQL physical WAL over TCP

The PostgreSQL 19.0/OpenSSL 3.5.10 SQL routing fixture uses a private Unix socket for its base backup and physical WAL stream. Its application SQL uses mutually authenticated post-quantum transport. The separate physical relay described below carries WAL over mutually authenticated loopback TCP. The installed listener has also replayed committed WAL through a bounded reconnect on the same host. Cross-host operation and network base backup remain open. [SQL routing fixture](pq-postgres-routing-2026-12-05.md) · [Installed WAL listener](pq-postgres-wal-installed-startup.md)

On the qualified Darwin build, both the stock `libpqwalreceiver.dylib` and `pg_basebackup` link the installed `libpq.5.dylib`. The physical relay performs the framework's additional peer and transport checks.

## Verified boundaries

| Component | Relevant behavior |
| --- | --- |
| PostgreSQL physical receiver and backup client | `libpqrcv_connect` in `src/backend/replication/libpqwalreceiver/libpqwalreceiver.c` calls libpq with `replication=true`. The base-backup utility also opens a libpq replication connection. The physical stream is independent of an SQL database name. |
| Stock PostgreSQL TLS client | `open_client_SSL` in `src/interfaces/libpq/fe-secure-openssl.c` completes `SSL_connect` before calling `pq_verify_peer_name_matches_certificate`. Standard chain verification happens during the handshake. The hostname check happens after the handshake that can present the client's certificate and proof. Stock `verify-full` can match wildcard SANs or fall back to the common name. The reviewed SQL helper instead checks exact DNS SAN, pinned authority, the full ML-DSA-65 path, and negotiated protocol before releasing client proof. OpenSSL group and algorithm settings alone leave these identity and release-order differences. |
| Reviewed SQL helper | Its local startup accepts only the fixed SQL fields. It synthesizes its own remote SQL startup and its front-end frame allowlist excludes the physical stream's COPY data. The helper also has a bounded SQL connection lifetime. A WAL connection requires its own admission, streaming and reconnect contract. |
| Reviewed server guard fixture | `check_login` pins the client certificate identity, role, TLS and HBA rule to a nonempty SQL database name. `ProcessStartupPacket` in `src/backend/tcop/backend_startup.c` clears the database name for a physical WAL sender before authentication. The existing SQL guard has no separate replication principal profile. |

The isolated startup test launched the unchanged SQL helper with an owned loopback TCP observer and an empty credential directory. Physical replication startup closed the private socket with no TCP connection. An ordinary SQL startup from the same process reached the observer. The observer has no PostgreSQL service or TLS credentials, and the test did not attempt a replication handshake. [Startup control](../../test/pq_postgres/driver_qualify.py) · [PostgreSQL libpq certificate and name checks](https://www.postgresql.org/docs/19/libpq-ssl.html) · [PostgreSQL standby connection configuration](https://www.postgresql.org/docs/19/runtime-config-replication.html#GUC-PRIMARY-CONNINFO)

Reproduce the boundary with the pinned switch and the previously qualified
local PostgreSQL and OpenSSL toolchains.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release test/pq_postgres/driver_probe.exe
python3 -B test/pq_postgres/driver_qualify.py --startup-only \
  --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL" \
  --eio-probe _build/default/test/pq_postgres/driver_probe.exe
```

## Physical startup and authentication fixture

The uninstalled WAL probe qualifies one fixed physical replication principal on
an owned PostgreSQL 19.0 primary over IPv4 loopback. It parses a bounded protocol
3.0 startup from its fixture controller before connecting. The expected request
contains the named role, physical replication mode, fixture application name
and replication database placeholder. It checks a privately pinned TCP port and
then uses the same reviewed mutual-PQ client-proof barrier as the SQL helper.
The probe emits its own fixed remote startup and permits a single
`IDENTIFY_SYSTEM`. It accepts only AuthenticationOk, bounded result frames and
the expected system identity and timeline. The PostgreSQL result must have no
SQL database identification.

The separate guard qualification profile requires a physical WAL sender,
certificate-only replication HBA, the matching ML-DSA-65 client path and
subject mapping, and a dedicated replication login without superuser,
database, schema, role-administration or bypass-RLS privileges. SQL and
logical controls use separate test executables and deliberate fixture HBA
rules to exercise refusal by the authenticated server guard. Revoking
REPLICATION also prevents a new physical admission. Roles and certificates
belong to the disposable fixture.

Malformed, duplicate, wrong-role, wrong-mode, oversized and unsupported
startup frames and a mismatched port caused no TCP traffic. Loopback peers
with a wrong exact SAN, a matching SAN under an unapproved authority,
an RSA server certificate or conventional key exchange were refused before
client proof was built or released. Each peer recorded one ClientHello and
zero client Certificate, CertificateVerify or Finished messages. The SAN and
authority controls also recorded transmission of their server certificate. The real PostgreSQL
server refused an independently issued client chain and the SQL and logical
modes. Changing only the expected cluster system identifier or only the
expected timeline caused the probe to reject the result of `IDENTIFY_SYSTEM`
after authenticating the endpoint. These checks qualify physical authentication
and identification in the default probe.

```sh
python3 -B test/pq_postgres/wal_qualify.py --pg-bindir "$PG19_BIN" \
  --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL"
```

## Physical streaming and reconnect on loopback

Pass `--stream` to the command above to also build the uninstalled relay and
start an owned physical standby. A clean shutdown provides a local baseline
copy with no external tablespaces or WAL directory. The standby connects over a
private Unix socket to the test relay. The relay checks the WAL receiver's
kernel-supplied process ID and UID on that same duplex socket before TCP. The
primary connection runs the mutual-PQ proof barrier and dedicated replication
role checks on every attempt. The relay verifies the pinned decimal system ID
and timeline through `IDENTIFY_SYSTEM` before admitting one exact, slotless
`START_REPLICATION` on that timeline at a positive LSN at or below the verified
primary flush point. The fixture never sends application queries over the relay.

The relay accepts physical CopyBoth frames with contiguous WAL byte positions,
validated keepalives, status updates from the authenticated local receiver, and
zero-xmin clearing feedback. It bounds WAL payloads to 128 KiB, limits each
connection to 1,024 forwarded frames across both directions, caps forwarding at
16 MiB toward the standby and 16 KiB toward the primary, and limits streaming to
45 seconds. PostgreSQL validates WAL records during recovery. Receiver status
can include inherited local positions during segment re-copy. The qualification
checks receive and replay directly from the standby, independently of the
relayed feedback.

Negative controls reject an incorrect local peer, mismatched timeline, and a
wrong-timeline or oversized start command. On each successful connection the
primary reports one streaming WAL sender using the dedicated role and TLS 1.3
cipher, and the standby reports the pinned timeline. The first connection
carries a committed synthetic marker past both the receive and replay fences.
After the fixture terminates the relay and observes zero senders for the role,
it commits another marker and verifies the standby still cannot see it. A new
sender process then carries that marker to both standby fences and the standby
returns the expected marker values.

The retention control disconnects the standby, commits a marker and advances
the primary through ordinary WAL switches and checkpoints until PostgreSQL
recycles the segment needed by the standby. On reconnect, the authenticated
server reports SQLSTATE `58P01` (undefined file). The relay closes and emits
only the fixed diagnostic `stream_wal_file_unavailable`. The fixture separately
verifies the primary's record of the requested segment, absence of a surviving
sender, and a standby still in recovery behind the marker. The diagnostic
alone does not identify the missing file or authorize reseeding.

For explicit cold-seed recovery qualification, add `--reseed` to the
`--stream` invocation. The fixture leaves the stale standby's data directory
intact, cleanly shuts down its disposable primary, and creates a fresh
standby in another directory with a new private relay socket. It verifies the
previously unreachable row in the seed and independently observes receipt,
replay and contents of a transaction committed after the new stream starts.
This procedure requires primary downtime and remains a local fixture.

Additional live CopyBoth controls send an oversized status header without
its payload and require a refusal within five seconds. The primary's receiver
feedback trace confirms delivery of the 420th valid status frame at 16,380
wire bytes. The fixture then waits across the sender's keepalive interval
without issuing any SQL writes before sending the over-budget 421st frame and
verifies that it never arrived. The relay polls for local feedback even when
the remote socket is readable but TLS has delivered only control records or
part of a PostgreSQL frame header. The
sender-side control generates logged fixture WAL and reads complete frames up
to the 16 MiB forwarding cap. It requires byte-budget refusal within one
maximum wire frame of the cap before reaching the aggregate frame-count limit.
Each refusal is followed by zero remaining senders for the fixture role.

A separate slow-receiver case generates more WAL than the local socket can
absorb and withholds receiver reads while sending feedback. The relay queues
one validated frame, polls for writable space and continues to admit bounded
feedback on the same socket. The primary observes the last permitted feedback
and the relay refuses the next frame within the test deadline. Partial local
writes resume at the saved offset before another upstream frame is read.

The scope is a disposable, same-timeline physical pair on one host. The relay
has no installed entry point. It closes on non-stream framing or stream limits.
Deploying across hosts still requires approved endpoints and a reviewed
long-lived receiver, supervision, retention and failure policy. Replication
slots, backup, promotion and timeline changes remain outside this fixture.

## Purpose-bound physical credential bundles

The installed `framework-pq-pack-generation` can explicitly prepare a physical
bundle with `--purpose wal-receiver --database replication`. The ordinary
packer invocation keeps the existing SQL format. The two formats have distinct
purpose markers. Their readers reject a bundle of the other purpose even when
its digest, role, sequence and database field match the offered values.

Use the qualification command above with `--physical-packer` pointing to the
packer from a separately installed operator package. The new loopback probe
loads a private, bounded, regular file and checks the SHA-384 digest, physical
purpose, sequence and expected replication role before TCP. It validates the
pinned ML-DSA credential material and uses those same in-memory bytes and the
bundled address for mutual PQ authentication. The PG19 fixture verifies the
actual physical role and fresh system and timeline identity on that connection.
A TCP observer verifies preconnect refusal for digest, purpose, role, sequence
and private file violations. The ordinary installed SQL helper refuses a
correctly pinned physical bundle before publishing a local endpoint.

This qualification probe remains uninstalled. The installed command prepares
bundle files and prints their approval digest. The same loader is exercised in the supervised fixture below.

## Installed policy in supervised CopyBoth

Pass `--supervise --adopt-policy --physical-packer` with the three toolchain
paths and the exact stage-installed packer. The harness compiles a separate
OCaml executable against the installed operator interface in that prefix.
The stage contains core, db and the operator package. An ordinary db-only
consumer fails compilation when it refers to the WAL policy.

In this qualification, the Python supervisor owns the private local listener,
verifies the owned receiver PID and provides a one-shot launch grant. The
independently compiled policy rechecks the approved generation against the floor read from its dedicated PostgreSQL store
and verifies the private directory before each launch. The C child reads
and verifies the physical-purpose bundle before TCP and retains exactly those
bytes through mutual PQ authentication. Its kernel peer check uses the same
Unix descriptor that carries local WAL receiver traffic.

The second private pipe holds the relay before CopyBoth. The C child sends
the bounded system ID and timeline from the authenticated response to
`IDENTIFY_SYSTEM`. The OCaml policy checks both pins and only then can the
supervisor grant CopyBoth. Both one-shot grants are checked against the
absolute native monotonic deadline. The supervised relay also checks that
deadline immediately before opening the upstream connection and immediately
before sending the complete streaming request. The deadline check and the
kernel or TLS operation are separate operations. A deliberately different OCaml cluster
pin prevents CopyBoth even when the C child's separate cluster check passes.
The primary records no `START_REPLICATION` request for that attempt.

After checking the authenticated identity and before returning the decision
that permits the second grant, the OCaml policy reads the durable floor again.
The live fixture raises the floor or removes the authority's Unix socket at
this point and verifies that PostgreSQL received `IDENTIFY_SYSTEM` and no
new `START_REPLICATION`. The grant reflects the floor visible to the SELECT.
A raise committed after that snapshot can race the grant and the later start
command. That qualification fixture checks the floor at admission. The installed bounded listener also polls it during streaming.

A refused TCP connect is the sole native `Transport_lost` classification in
this fixture. The policy supplies the retry delay and finite count. The live
test starts the primary after one such refusal, verifies a fresh handshake
and identity, and waits for a committed WAL record to replay. Terminating
the active sender afterward leads to a terminal inspection decision. A
separately credentialed operator raises the durable floor after a refused
connection and before the next attempt. The floor authority restarts and the
primary becomes reachable again. The stale generation is refused without TCP. Taking the authority
database offline also prevents a fresh launch while the primary remains
available. [Durable floor and reconciliation](pq-postgres-wal-floor.md). Provisioning sets the initial floor to 6. A separate writer commits floor 7
and the stored value survives a clean authority restart. This observation governs
admission at the time of the read. The separately installed listener also stops an active stream after observing revocation. [Installed active-floor checks](pq-postgres-wal-installed-startup.md#listen-on-the-private-standby-socket). Deployment of a long-running receiver,
cross-host wiring, durable operations and the wider transport classifier
remain pending.
