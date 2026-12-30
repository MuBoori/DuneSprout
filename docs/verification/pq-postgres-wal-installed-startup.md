# Installed physical WAL startup preflight

Install `framework-db-pq-wal` separately on a reviewed operator host. The
installed command reads configuration from an already-open private regular
file. It accepts only effective-user-owned mode 0600 files with one link.
Open the file once from a trusted directory and keep the contents stable
while reading. The command reads at most 8192 bytes and requires a terminal
newline. Pipes, devices and arguments carrying configuration are refused.

```sh
framework-pq-wal-receiver --verify < /private/operator/wal.conf
```

Provision the independent PostgreSQL floor authority before using the command.
Supply its local Unix directory, database and dedicated reader login.
Use distinct private directories for the receiver and authority sockets. Each approval records both filesystem identities and rechecks them around the floor read. A replacement authority directory requires fresh approval even when it contains the original live database socket.
Configure reviewed local PostgreSQL authentication and protect the socket and
all parent directories. Runtime and SQL credentials grant no floor authority.
The command constructs the private authority URI from explicit components.
It does not select database settings from application URLs or invoke
operator-selected subprocess commands. [Durable authority and grants](pq-postgres-wal-floor.md)

The configuration is one ASCII `key=value` pair per line, in any order.
All fields are required and occur once. Values use canonical decimal numbers
or the exact approved text. Unknown fields are rejected.

| Fields | Purpose |
|---|---|
| `version` | Configuration version `1` |
| `system_identifier`, `timeline`, `physical_role`, `endpoint_key` | The exact approved physical binding provisioned in the floor store |
| `physical_sequence`, `physical_bundle`, `physical_sha384` | Proposed physical generation and its independently approved digest |
| `sql_role`, `sql_sequence`, `sql_bundle`, `sql_sha384` | Separate SQL trust pins, used to reject role or bundle cross-use |
| `receiver_directory` | Precreated private directory for the independently managed future receiver socket |
| `authority_directory`, `authority_database`, `authority_login` | Dedicated floor reader on a separate private PostgreSQL socket |
| `retry_count`, `retry_initial_ms`, `retry_maximum_ms` | Typed bounded retry policy, with 0–8 retries and 100–30,000 ms delays |

The result is a fixed startup status or refusal code. It prints no
configuration values. The preflight validates the approved metadata and
current floor, including the private receiver directory. It does not read
private key material, inspect the transport bundle bytes, open upstream TCP,
or launch a receiver. A later receiver process must open its own private
configuration, repeat approval, verify the actual physical-purpose bundle and
authenticate the peer. The supervisor must recheck the durable floor before
every relay launch and again before granting CopyBoth. The startup result
cannot authorize another process.

Test the separately installed entry point and ordinary-package refusal
using an owned PostgreSQL server directory.

```sh
PG_BINDIR="$PG19_BIN" opam exec --root .opam-root --switch . -- \
  python3 -B test/pq_postgres/check_operator_install.py --profile release --wal-startup
```

The live floor authority runs on an owned private socket with fsync enabled.
The suite covers valid admission, unavailable or absent authority, durable
revocation, role and binding mismatches, and private configuration transport.
The same package installs a private physical relay. Its installed build
requires an approved physical-purpose bundle, the exact expected replication
role, kernel-bound local peer and both inherited grants. The bundle digest
pins the trust anchors, DNS identity, client certificate and numeric endpoint.
The startup CLI selects the loopback transport. For one enrolled private
endpoint pair, reviewed operator code uses the separate
`serve_private_observed` API with a prepared receiver admission policy. The
owner supplies the private relay with the pinned endpoint and trust values
through an inherited descriptor. [Private receiver enrollment](pq-postgres-private-pair-enrollment.md)

To qualify the installed relay with the owned supervisor, also give the
installed checker its `--pg-bindir`, `--openssl-prefix` and
`--server-openssl-prefix` paths. This exercises actual slotless CopyBoth,
durable prelaunch and prestream checks and replay in a PostgreSQL 19 pair.
## Installed owner for one accepted socket

A trusted listener owner can start `framework-pq-wal-receiver --serve-one
RECEIVER_PID` with the private configuration file on descriptor 0 and the
connected Unix stream on descriptor 1. Close the listener process's own copy of the accepted descriptor once the child has inherited it. An open copy keeps the connection alive even after the owner exits. Supply the expected PID independently
from the reviewed local receiver lifecycle. The socket must have been accepted
at `.s.PGSQL.5432` in the configured receiver directory. Each invocation serves a single connection. The startup file requires retry settings for the typed policy, but this command never initiates a retry. The relay checks the kernel peer on
that same descriptor before reading local startup. The owner never writes
diagnostics to the socket. Fixed decisions go to standard error.

The executable locates its private relay at the fixed package-relative path
and compares its bytes to the build digest under trusted installation
directories. It marks unrelated inherited descriptors close-on-exec and
gives the child only the connected socket, error sink and private proof/grant
pipes, with a fixed environment. Descriptor sealing uses the OS descriptor
listing at `/proc/self/fd` on Linux or `/dev/fd` on macOS and refuses startup
when that listing is unavailable. The owner reads the
durable floor before process admission, again before the launch grant, and
again after parsing the relay's authenticated identity before granting
CopyBoth. A scoped grant applies to that child and its connection.

The owner and relay use the same POSIX monotonic clock for the launch and
identity grant deadline. For cleanup the owner closes the grant pipes,
waits 250 ms, sends SIGTERM if needed, waits one second, then sends SIGKILL
and waits another second. Eio's process scope still waits for the OS to
reap the child on release. Those escalation intervals therefore do not
guarantee a wall-clock bound on process exit. SIGINT and SIGTERM request
that same cleanup. A killed
owner cannot run cleanup. The relay retains its own finite deadline and
streaming limits. A revocation committed after the final floor read can race
the grant and requires separate live termination if a stream must stop.

The installed PostgreSQL 19 fixture verifies receipt and replay, rejects an
unrelated socket and an altered private relay, distinguishes a refused TCP
connect, checks that a late policy refusal does not reach
`START_REPLICATION`, and verifies the active sender disappears after either SIGTERM or SIGINT. The
listener owner and continuous reconnect policy remain deployment
responsibilities. Cross-host qualification remains separate.

### Interpreting one-connection results

The owner reports a single `wal_session` decision on standard error. Malformed command syntax uses `wal_startup_refused arguments`. Keep descriptor 1 connected to the accepted socket throughout the session.

| Exit | Decision | Meaning |
| ---: | --- | --- |
| 0 | `finished`, `stopped` | Relay completion or an explicit stop request. |
| 1 | Admission, socket, identity, descriptor, relay, or availability refusal | Inspect the fixed decision and the current authority state. `relay_refused` also covers an expired native grant detected by an explicit clock check. |
| 2 | `peer_pid` or argument refusal | The command or PID is invalid. |
| 3 | `deadline` | The owner hit a timeout or observed a child terminated by its alarm. |
| 4 | `transport_refused` | The relay reported a refused initial upstream TCP connection. |
| 5 | `cleanup_failed` | The owner's final escalation wait elapsed. The Eio scope must still release the child before the command can return. |

Fresh admission requires a new handoff from the trusted listener. An ambiguous active-stream loss requires current-state inspection.

## Observe the receiver on the intended standby

A trusted listener can use `framework-pq-wal-receiver --serve-observed` with
the accepted Unix stream on descriptor 1 and a private version 2 startup
file on descriptor 0. Version 2 adds three required fields to version 1.

| Field | Purpose |
|---|---|
| `observer_directory` | The approved local PostgreSQL socket directory of the intended standby |
| `observer_database` | Its separately provisioned read-only observer database |
| `observer_login` | Its dedicated observer login, distinct from SQL, replication and floor logins |

The listener supplies no PID in this mode. The owner reads one typed PID
for the approved cluster through a fresh connection to the observer. It
refuses absent identity or an unavailable observer and never falls back to
version 1 or process enumeration. The relay compares the observed PID and
owner UID to the kernel peer on the same accepted socket before opening
upstream TCP. A stale PID that differs from the socket peer is refused. Run
the observer and listener in the same host and PID namespace and hand off
accepted sockets promptly. The PID check relies on the trusted local account
and listener ownership. Fresh authenticated physical system and timeline
checks still precede CopyBoth.

`--verify` checks the startup configuration and approval. Both
`--serve-observed` and `--listen-observed` perform a fresh standby PID lookup for each accepted
socket. A successful verification supplies no reusable receiver identity.

Provision the observer on the designated primary before creating the
standby and carry its state through the physical seed. Revoke PUBLIC access
to the dedicated observer database and grant its login CONNECT. In the
standby's ordered `pg_hba.conf`, allow this login only through the reviewed
local socket rule for the observer database. Reject the login on other
databases and on TCP ahead of any broader rules.

Run `share/framework-db-pq-wal/observer/standby-identity.sql` in the dedicated
database using a reviewed bootstrap superuser or the catalog owner with the
required grant rights. Database ownership alone does not authorize changes
to the catalog grants. The script expects a dedicated unprivileged
`fw_wal_observer` login with no role memberships. Preserve that restriction
after installation, including SET-only and indirect access to
`pg_read_all_stats` through roles such as `pg_monitor`. The SQL observer view
rechecks memberships, recovery and read-only state and binds the login's
role OID to the recorded cluster identifier. Recreating the login requires
deliberate reprovisioning of that binding.

The provisioning script records the unsigned decimal system identifier
used by the physical replication protocol. PostgreSQL exposes those bits
as a signed `bigint` in `pg_control_system()`. The observer converts the
value before storing it, including identifiers above 9223372036854775807.

The SQL grants access to the PID and status columns of the statistics view
and grants EXECUTE on its underlying function. PostgreSQL 19 redacts every
function result field except PID for an unprivileged caller. Membership in
a statistics role can change what a direct function call discloses even
when the owner refuses that login. Grant no observer privileges to
application logins. [Provisioning SQL](../../test/pq_postgres/wal_receiver_observer.sql)

The qualified PostgreSQL 19 binary publishes the walreceiver PID in
`pg_stat_wal_receiver` while its state is `connecting`, before the receiver
has received a startup reply. A login without `pg_read_all_stats` receives
the PID with other status fields null. The owned fixture holds both the
initial socket and the reconnect socket before startup reply. It verifies a
privileged control sees `connecting`, then uses the installed observed owner
to authenticate both distinct kernel peers and replay committed markers.
It checks direct function redaction against a privileged witness during
active streaming. A valid observed PID on an unrelated accepted socket,
an authenticated non-recovery observer, mismatched cluster, unavailable
observer, SET-only statistics membership and same-name role replacement
are refused without a new upstream TCP connection.
Other PostgreSQL versions need independent timing qualification. The installed bounded listener below uses the same observer. Cross-host deployment remains open.

Run the observed-owner scenario with the installed checker and all three
qualified paths. The checker stages the separate receiver package before
starting the owned PostgreSQL fixtures.

```sh
PG_BINDIR="$PG19_BIN" FRAMEWORK_OPENSSL_PREFIX="$FRAMEWORK_OPENSSL_PREFIX" \
  opam exec --root .opam-root --switch . -- \
  python3 -B test/pq_postgres/check_operator_install.py --profile release --wal-startup \
  --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL"
```

## Listen on the private standby socket

With the version 2 configuration and the dedicated standby observer
provisioned, launch the installed command under the reviewed local service
account. The standby must be able to answer private hot-standby queries when
it attempts to connect. A seed that still needs WAL to reach a readable
recovery state cannot bootstrap through this observer-dependent listener.
Prepare a consistent seed through the [separately authorized seed workflow](#bring-a-seed-to-readable-recovery).

```sh
framework-pq-wal-receiver --listen-observed < /private/operator/wal.conf
```

The command binds only `.s.PGSQL.5432` inside the configured, already
existing owner-only receiver directory. An existing path causes refusal.
The listener remembers the inode it created and removes that socket on
exit only while the directory and pathname still identify its own socket.
If another object replaces it, cleanup preserves that object and reports
failure. The process handles one accepted connection at a time.

The listener uses a 90-second socket lifetime and a finite retry budget
for the entire lifetime. Only an initial upstream connection refusal or a
clean local CopyDone/Terminate after validated CopyBoth can consume a retry.
With either outcome, an exhausted budget reports `wal_listener retry_exhausted`
on standard error and exits 4. This includes a listener whose last stream
closed cleanly. The one-connection modes report an initial TCP refusal as
`wal_session transport_refused` with the same exit status.
Each accepted connection obtains a fresh standby PID and repeats both
durable policy grants. The listener retains its original approval, highest
observed revocation floor, and the receiver, observer and authority
directory identities across retries. In the PostgreSQL 19 regression an
approved generation 7 session replayed at floor 6. After restoration of
an older floor 5 snapshot at the same socket directory, the listener
refused the reconnect before upstream TCP. Authentication failure, missing/revoked observer
authority, unavailable retained WAL, abrupt relay loss and other ambiguous
outcomes stop the listener. The service never switches endpoints or reseeds.
SIGINT or SIGTERM stops admission and reaps any active relay before socket
cleanup. `--serve-one` and `--serve-observed` remain available for a
separate trusted listener owner.

Run `check_operator_install.py` with the qualified paths above and
`--wal-listener` to exercise the real installed service. The owned PG19
suite checks initial and replacement streaming, marker replay following
an initial refused connection, terminal abrupt sender loss, SIGINT,
socket collision and replacement, and cleanup after the real 90-second idle
deadline. It also checks retry exhaustion and observer grant revocation
applied through WAL. This is bounded loopback qualification.
Continuous operation, restart policy and cross-host deployment remain
separate operator responsibilities.

### Live listener floor checks

After issuing the second grant, the listening service waits one second
between completed checks and reads the same durable floor using its original
approval. Each read has a two-second deadline. The scope's directories are
checked before and after the read. Refusal or timeout stops the admitted
listener, terminates and reaps its relay, and removes the unchanged owned
socket. It does not use the retry budget for a floor failure. The inherited
one-connection commands still check before their two grants and do not run
the periodic watcher.

A revocation that commits after a read's snapshot may be observed by the
next check. The explicit polling interval and per-read deadline are not a
real-time bound on scheduling, PostgreSQL cancellation, or child reaping.
The owned PG19 gate tests an active durable floor raise, actual loss of the
private authority socket, and an active read blocked by a database lock. It
also keeps the separate stale-authority restart during reconnect control.

In a paced release comparison on one shared macOS arm64 host, each owned
PG19 run committed eight batches of 256 rows with 512-byte payloads, one
second apart, and checked the standby fence and exact contents. Both
authorities used `fsync` and synchronous commit. The first batch was excluded
from latency. The nearest-rank p95 is the largest of seven samples.

| Listener | Active floor SELECTs | Commit-to-visibility p50 / p95, including commit |
|---|---:|---:|
| Before the live watch | 0 in 7.375 s | 35.246 / 49.099 ms |
| With the live watch | 7 in 7.334 s | 29.326 / 52.366 ms |

The watched SELECTs took 27–40 µs in PostgreSQL, with a median of 33 µs.
Those timings exclude local connection setup and directory checks. This
small shared-host comparison estimates query frequency and does not
establish a causal latency difference. To reproduce the sample on a
staged install, run `wal_qualify.py` with the qualified paths,
`--supervise --adopt-policy --observe-receiver --listen-receiver`,
`--measure-listener-floor`, and the exact installed packer and owner.

### Acknowledged WAL rotation

`framework-pq-wal-receiver --listen-rotating COUNT < PRIVATE_V2_CONFIG`
selects a separate listener profile. `COUNT` is a canonical decimal integer
from 1 through 4. The existing observed and one-connection profiles retain
their original budgets. Rotating mode retains the listener's 90-second lease,
independent retry budget and fixed 45-second native streaming deadline.

Apply the installed `observer/rotation-identity.sql` after
`observer/standby-identity.sql` in the designated primary's existing
observer database, then wait for replay on the standby. Its dedicated
read-only rotation view requires standby `fsync=on` and a
`wal_receiver_status_interval` of one second on every admission. Keep those
settings fixed during the listener lease and use storage that honors fsync.

The authenticated physical session must report a 16 MiB WAL segment size to
the relay's fixed `SHOW wal_segment_size` query. The requested start LSN must
be segment-aligned. Each connection has a 32 MiB upstream wire limit, 128 KiB
receiver-feedback wire limit, and 4,096 combined frame limit. The relay keeps
at most one validated WAL frame queued. Once its contiguous WAL payload
reaches 24 MiB, the relay drains that frame and stops accepting further
upstream WAL. It allows at most three seconds, within the original streaming
deadline, for a genuine status frame from the pinned receiver with both
write and flush equal to the exact delivered end LSN. The status travels
upstream unchanged. Only that native outcome authorizes a planned reconnect.
The standby can confirm receipt durably before it replays the WAL. Replay
must be observed separately on the standby when required.

Rotation intentionally closes the local connection after the acknowledgement.
PostgreSQL 19 then opens a fresh connection. The relay admits only the start
of the segment containing the reported durable boundary. A refused initial
TCP connection leaves that expected start pinned for the allowed retry.
After that stream is established and closes cleanly, its acknowledged segment
remains the lower bound for any ordinary retry. A
tail of the last segment can be retransmitted. The observer admits a fresh
kernel-bound peer and the original approval, directory pins and monotone
floor apply across the listener lifetime. Bundle, physical identity, and both
native grants are checked again. The active floor watch continues through the
drain. If an acknowledgement is missing, a deadline or failure ends the
listener. Observed upstream failure during active streaming is terminal. A TLS close
behind queued data may be unread when rotation succeeds. The receipt attests
the pinned standby's flush at the reported boundary under the settings above.
A successful TLS write forwards that receipt. Primary-side logs in the owned
fixture independently confirm that the primary processed it on successful
rotations.
When the rotation count is spent, the next acknowledged boundary closes the
listener with `rotation_exhausted` and exit status 4. No additional connection
is admitted by that listener. The operator controls any subsequent service
start. This mode is still a finite lease for private loopback deployments.

Use the separately staged release owner and physical bundle packer with the
owned PostgreSQL 19 and OpenSSL installations.

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/pq_postgres/wal_qualify.py \
  --supervise --adopt-policy --observe-receiver --listen-receiver --rotate-receiver \
  --installed-owner "$STAGE/bin/framework-pq-wal-receiver" \
  --physical-packer "$STAGE/bin/framework-pq-pack-generation" \
  --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL"
```

The gate checks default-segment advancement, exact primary-side flush
feedback, replayed durable markers before and after reconnect, replay
beyond one rotating wire budget, count exhaustion with zero ordinary retries,
abrupt sender loss in flight, an observable TCP reset during drain, withheld
feedback, inadmissible standby settings, and earlier and later starts refused
before upstream dispatch.

## Bring a seed to readable recovery

A standby can request physical WAL before its private SQL observer can
answer. When the boot checkpoint and end-of-backup WAL have yet to be
replayed, the installed listener refuses that connection before opening
upstream TCP. Prepare the seed with enough verified local WAL to reach
readable recovery before launching the listener.

1. Separately authorize the backup source, destination, and restore. Approve
   the physical system identifier, timeline, same-version PostgreSQL tools,
   and backup origin through trusted operator records. Retain the backup and
   all WAL needed through the backup consistency point. Prepare the seed
   without application or receiver credentials. A backup manifest and WAL
   record checks can detect damaged media. Establish provenance independently
   of those checks and keep the accepted source private and immutable through
   staging. A seed from an unknown source with the expected system identifier
   does not establish provenance.
2. Provision `observer/standby-identity.sql` and the additive
   `observer/seed-readiness.sql` on the designated primary in the dedicated
   observer database before taking the seed. For a verified manifest-backed
   backup, run the same PostgreSQL major's `pg_verifybackup` with the approved
   local WAL directory. Compare the authenticated records and the offline
   `pg_controldata` system and checkpoint identity. Preserve the required
   timeline history where applicable. If verification fails or any required
   segment is missing, keep the standby offline and obtain the missing data
   from the approved backup authority or authorize a different verified
   backup. The receiver does not make that decision.
3. Stage a fresh, stopped standby directory from the verified source and
   place the retained boot WAL in its private local `pg_wal`. Preserve
   any prior seed for inspection. Follow PostgreSQL restore procedures for
   file ownership, permissions and durable staging. Enable `standby.signal`,
   the private observer socket rule, and hot standby. Set `primary_conninfo`
   to the private framework receiver socket only and keep that listener
   stopped for this check. Disable the standby's PostgreSQL TCP listeners
   and leave `restore_command` unset. Start the new local standby.
4. Check it using the same private version 2 configuration intended for
   the listener.

   ```sh
   framework-pq-wal-receiver --check-seed < /private/operator/wal.conf
   ```

   `wal_seed ready` and exit status 0 mean that the dedicated observer
   returned the provisioned cluster identifier and PostgreSQL reported
   read-only hot standby. The view binds the observer login and role OID to
   the recorded identifier. Inspect the seed's offline control data separately.
   The later physical handshake checks the authenticated upstream system and
   timeline. The command reads
   the durable floor at the start and rechecks the pinned directories around
   the observer query. A floor change after that snapshot can be observed by
   later admission. The command opens no upstream TCP, identifies no receiver
   PID, and grants no future stream. An unavailable observer, missing or
   mismatched binding, generation refused by the initial floor, or expired
   check stops this step. Inspect the seed and local PostgreSQL state using current operator
   authorization.
5. Explicitly start the observed listener after seed readiness. It makes a
   fresh SQL receiver observation and repeats its existing kernel peer,
   bundle, floor, physical identity and timeline checks before admitting a
   stream. Verify receipt and replay on the standby. Retention beyond the
   staged boot WAL remains a separate requirement.

The owned staged PG19 fixture is available with
`wal_qualify.py --supervise --adopt-policy --observe-receiver --listen-receiver
--qualify-seed-recovery` and the release paths above. It creates a hot physical
backup through a separately authorized private Unix SQL connection and the
PostgreSQL backup start/stop API. It validates the retained fixture file
inventory and decodes the exact boot WAL range with `pg_waldump`. The
incomplete restored copy lacks its later segment. The listener and the
readiness check refuse it before upstream TCP. The staged complete copy
reaches hot standby from local boot WAL, the readiness check succeeds before
transport, and the unchanged observed listener admits a real PostgreSQL WAL
stream and replays a separately committed marker. The fixture covers one
owned host, filesystem and timeline.
