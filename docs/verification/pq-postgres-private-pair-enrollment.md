# Private PostgreSQL pair enrollment

The installed operator module exposes an offline, typed enrollment for an
explicitly authorized PostgreSQL primary and physical standby. It validates
operator declarations and binds them to an independently approved fingerprint.
Its scope ends at enrollment. Existing SQL connector, WAL relay, guard, Kit
and listener configuration retain their current address and admission rules.

## Enrollment record

The two independently provisioned hosts each have an operator-issued inventory
identifier. Each identifier is 32 lowercase hexadecimal digits. Operator
approval records the inventory assignment and the provenance of the authorized
backup, PostgreSQL instance and PKI keys. The enrollment contains the SHA-384
fingerprint of that evidence record, so the evidence itself can remain in
private custody. Two hosts must have distinct inventory IDs and distinct
canonical RFC 1918 IPv4 addresses. A private address and an inventory ID are
operator declarations and cannot attest to physical host independence.

The primary has one literal service port, a lowercase certificate DNS name
and pinned PostgreSQL system identifier and timeline. The standby source IP
is exact. The ephemeral source port is free. SQL client, physical client and
server CA pins are independently assigned SHA-384 fingerprints of DER
SubjectPublicKeyInfo. The enrolled physical login and client certificate
common name are explicit. They use the installed packer and guard spelling
rules. HBA keywords such as `all` and `replication` cannot be the role.
The current slice validates pin spelling and
separation. Runtime must prove certificate-chain and SPKI correspondence and
retain the guard’s separate SQL and physical roles, certificate names and
CA subject identities.
Generation approval and revocation remain separate operations.

The standby's floor authority has an operator-owned namespace, a dedicated
reader login and a named endpoint key. Passing two approved records to
`check_binding` detects reusing one namespace and endpoint key for a
different declaration. Any change to the existing enrollment, including
a change to the evidence digest, requires fresh enrollment under a different
key within that namespace. Obtain the namespace from the provisioned
authority. Pure comparison has no restart, transaction or concurrency
guarantee. The separately provisioned binding store enforces one binding
per key across processes within that authority. The floor authority
continues to require its own provisioned record and current reader.

## Fingerprint and API

`Framework_db_pq_operator.Private_pair.fingerprint` validates all inputs
before computing SHA-384. Its input is ASCII fields separated by one NUL,
without a trailing separator. The first field is the literal
`framework-postgres-private-pair-v1`. Append the following fields in this
fixed order. The line breaks below group field names for readability. Each
separator in the encoded bytes is one NUL.

```text
primary_host standby_host primary_address standby_address port
system_identifier timeline server_dns physical_role client_cn
server_ca_spki sql_client_ca_spki wal_client_ca_spki
authority floor_reader endpoint_key evidence
```

The port and timeline use canonical decimal. Host IDs and pins are lowercase.
The [installed consumer's test vector](../../test/pq_postgres/private_pair_probe.ml)
has the SHA-384 fingerprint
`3c50e33c5411eedd192c9a56d530dad3a6c45d1d65abc78a44ee4910c3bef4f7c84d7274a04d1e19b93e4c1b42de9941`. Approval compares the canonical fingerprint
against an independently conveyed trusted pin and returns an opaque enrollment.
A caller that computes and approves its own pin merely demonstrates local
structural validity. Approval is meaningful only with independent provenance.
Neither fingerprinting nor approval reads files, resolves names, binds sockets
or starts processes.

`primary_socket` compares both the declared literal address and port.
`standby_address` compares the declared literal source address. An installed
native and bytecode consumer executes wrong-address, wrong-port, trust-key,
evidence and reuse controls, and the compiler rejects promoting a raw
declaration to the opaque enrollment.

## Check an operator declaration offline

Run `framework-pq-deployment-probe --check-private-pair < pair.conf`.
Use one ASCII `name=value` line for each of the 17 fields listed above.
Add an `expected` line containing the lowercase SHA-384 pin obtained
from the independent approval record. Lines may appear in any order.
A final newline is required. The complete input is bounded to 8,192 bytes.
Missing, unknown or duplicate fields are rejected.

A match writes `{"schema_version":1,"operation":"check-private-pair","valid":true}`
to stdout and exits 0. A malformed declaration or a mismatched pin writes
`valid:false` to stderr and exits 2. Unreadable input produces
`error:"input_unavailable"` on stderr and exits 1. The result omits host
addresses, role names and approval material. Retrieve the
[output schema](../pq-postgres-private-pair-check-v1.schema.json) using
`framework-demo schema pq-postgres-private-pair-check-v1 --json`.

Automation can submit the same eighteen fields as a JSON object using
`framework-pq-deployment-probe --check-private-pair --json-input < pair.json`.
All values are strings, including the port, timeline and unsigned database
system identifier. The decoder accepts up to 8,192 input bytes and rejects
duplicates and undeclared fields. Obtain the structural contract offline with
`framework-demo schema pq-postgres-private-pair-input-v1 --json`.
The schema checks canonical private IPv4 addresses, DNS labels and decimal
ports from 1 through 65535. After decoding, the operator also checks the
timeline and system identifier bounds, role and trust separation, and the
independently approved fingerprint. Both input
formats return the same redacted decision. [JSON input schema](../pq-postgres-private-pair-input-v1.schema.json)

This check reads stdin and compares the declaration in memory. Establishing
the provenance of the supplied pin and provisioning a durable binding are
separate operator actions. No connection is opened.

## Provision the durable binding authority

Use a dedicated database on a private PostgreSQL Unix socket directory. The
bootstrap and server owner are trusted to maintain the schema, storage and
directory. Enable PostgreSQL `fsync` and synchronous commit. Provision an
ordinary dedicated `LOGIN` for the enrollment provisioner, and another
matching the declaration's `floor_reader` for read-only verification. Neither
login owns the database or schema, holds an administrative role attribute,
or belongs to other roles. Revoke PUBLIC access to the database and schema.
Apply the package's installed `share/framework-db-pq/private-pair/schema.sql`
as the owner, then grant only the required privileges. The example names
below refer to operator-created roles and a dedicated database.

```sql
GRANT CONNECT ON DATABASE pair_policy TO pair_provisioner, pair_reader;
GRANT USAGE ON SCHEMA public TO pair_provisioner, pair_reader;
GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid)
  ON public.fw_private_pair_binding TO pair_reader;
GRANT SELECT ON public.fw_private_pair_reader TO pair_reader;
GRANT INSERT(binding_key, fingerprint, reader_login)
  ON public.fw_private_pair_binding TO pair_provisioner;
GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid, provisioner_login, provisioner_oid)
  ON public.fw_private_pair_binding TO pair_provisioner;
GRANT SELECT ON public.fw_private_pair_provisioner TO pair_provisioner;
```

In the operator composition call `Binding_store.provisioner` with the
provisioner's local credentials and `establish` with the approved enrollment.
First enrollment inserts one fingerprint. A retry with the same approved
enrollment and role identities observes that binding. A conflicting
enrollment fails and leaves the current binding intact. The database uses its
unique key to serialize competing first enrollments. Row policies and
invoker-security views bind names to their PostgreSQL role OIDs. Memberships,
privileged attributes, schema creation, temporary object creation and
delegation rights refuse reader admission. The enrolled reader cannot mutate the table. The provisioner can
insert and examine its own existing bindings and cannot update or delete
them. Database owner changes to schema or storage remain a separate trusted
administrative act.

An `establish` result of `Conflict` means an existing binding occupies the
key and the provisioner could not confirm the same fingerprint. A missing
reader role or a rejected database operation returns `Unavailable`. Check
the configured roles and database state before authorizing another attempt.

`Commit_unknown` requires a fresh authorized read with
`Binding_store.reader` and `verify`. A match verifies current committed
state. The reader checks the server's recovery state on the same connection
in a read-only transaction. A physical standby returns `Unavailable`, even
if its copy contains the expected binding. An absent or unavailable result
establishes no successful write.
Resolve any authority or credential failure independently before authorizing
a fresh action. The operator library never retries an unknown commit.

Replacing the provisioner login does not transfer its enrollment receipts.
The original binding remains readable by its unchanged reader. Recreating
a reader with the same name and restoring grants does not recover the old
binding. Continuing under replacement identities requires explicit approval
and a fresh endpoint key. Use one authoritative store per namespace.
Disaster recovery and moving the authority require separate operator
verification of the authoritative backup and restored role and data identities.

The owned qualification covers concurrent same and different declarations, a
waiter behind a rolled-back tentative insert, restart persistence, role
replacement, read-role privilege drift, and both dispositions of an unknown
commit. It loses a real committed insert's wire acknowledgement and observes
the matching row. It also terminates an owned backend during a blocked commit,
observes the absent binding and verifies that the original command attempted
the insert once before issuing a fresh action. Run the staged native and
bytecode consumers with the installed schema through
`test/pq_postgres/check_operator_install.py --profile release --private-pair-binding`
using the repository's pinned switch and an owned PostgreSQL server bindir.

## Receiver admission checks

`Private_pair.Receiver_admission` composes one approved enrollment with a
single explicit `Binding_store.reader` and a reviewed candidate generation.
Provision the binding and WAL floor relations in the same private authority
database. The exact enrolled reader needs both read capabilities. Use the
existing [WAL floor schema and read grants](pq-postgres-wal-floor.md) in
addition to the enrollment grants above. Keep the floor writer and
enrollment provisioner separate from the receiver. The receiver derives its
floor tuple from the sealed cluster, timeline, physical role and endpoint
key. It accepts no other floor configuration or lookup tuple.

Keep the same prepared policy for the configured lifetime. It pins the
private Unix directory device and inode from that exact reader
configuration. Every checkpoint checks the directory immediately before
and after its read. Both records are read on one fresh PostgreSQL connection
in the same repeatable read-only snapshot, after confirming the server is a
primary. A standby holding a replayed copy cannot authorize admission. The
process preserves its greatest observed valid floor. A restored lower floor
within that lifetime refuses authorization. Restart and backup provenance
remain the operator's responsibility.

The first check starts one bounded monotonic attempt and observes both
records before a trusted caller can authorize a connection. The second
consumes that attempt once, compares the physical cluster and timeline
reported by the authenticated connection, and repeats the authority read
before the same deadline. The caller must obtain that identity from the
same owned transport and immediately apply the decision. Neither function
opens the primary transport, opens a generation bundle, releases client
credentials or enters CopyBoth. PostgreSQL can change after a snapshot
completes. The two checks do not reserve authority state or replace the
live stream supervisor.

The owned socket-only fixture verifies exact key derivation, a read-only
recovery copy refusal, both deadlines, one-shot consumption, identity
mismatch, live revocation, disappearance of grants, role OID replacement
and rollback of the observed floor. It also substitutes the authority
directory during an attempt using only disposable Unix endpoints. The
installed native and bytecode checks reject fabricated attempt values or
passing provisioning authority as the admission reader.

## Stage the installed receiver

A reviewed consumer of `framework-db-pq-wal.startup` can run
`stage_private_observed` with the prepared policy and an already accepted
private Unix socket. This is a one-connection staging operation. It uses the
normal observed receiver PID and checks the accepted kernel peer before the
native relay reads the bundle. Its bootstrap values for the authority
reader and target, candidate generation, system identity, physical login
and endpoint key must match the prepared enrollment policy.

The installed owner calls `before_connect` immediately before its fixed
launch grant. A short inherited pipe supplies the sealed primary IPv4 and
port, standby IPv4, server DNS name, physical client common name and server
and WAL client CA public-key fingerprints. The existing native relay reads
one purpose-bound bundle, verifies its approved digest, sequence and login,
checks its client certificate and private key, and compares the parsed
endpoint and trust material to the descriptor. A matching bundle returns
`Private_staging_disabled` before creating a TCP socket. A mismatch or
unavailable authority refuses the operation. The shared owner has a
post-identity checkpoint calling `after_identity` before any stream grant.
The staging relay never emits a physical identity report and cannot exercise
that checkpoint over private TCP.

The release qualification uses a real PG19 standby over an owned private
Unix socket, generated fixture certificates and an independent socket-only
PostgreSQL authority. It exercises the installed owner and native bundle
comparison, plus the existing v2 loopback replay. It performs no private
TCP connection. Run the installed server-guard checker with
`--profile release --jobs 1 --replay` and the approved
local toolchain arguments documented in the [server guard runbook](pq-postgres-sql-server-guard.md#owned-qualification).

## Qualify the explicit private session

The explicit version 4 primary guard consumes the same approved projection
as v3 and requires its single literal primary address and service port as the
configured listener. The actual accepted socket must have that destination,
the enrolled standby source address, and an exact certificate-only HBA
rule for the declared peer and role. A rule covering a broader subnet is
refused. The guard keeps the reviewed TLS profile and requires the loaded
server leaf to match the verified snapshot.

A reviewed binary can invoke `serve_private_observed` with the same typed
policy and accepted Unix descriptor as staging. The caller owns that local
listener and opts into one session at a time. The relay binds the enrolled
standby IPv4 before TCP and verifies its actual local address and the
authenticated destination. The owner checks the same authority before launch
and after authenticated `IDENTIFY_SYSTEM`, then continuously checks the combined
authority while streaming. Native deadlines also gate TCP and START_REPLICATION.
A denied live check stops and reaps the relay. Existing v1/v2 and staging v3
commands retain their original behavior. Kit retains private Unix SQL.
The private entry point offers no retries, fallback, rotation or reseed.

The owned Linux qualification uses two network namespaces on one Docker
Desktop host and shared disposable fixture storage. It checks a pinned
local Docker Unix endpoint, isolated IPv4 bridge, no default route or
published ports, and an exact locally cached image. PostgreSQL 19.0 on the
bridge refuses an HBA /24 control without reaching START_REPLICATION.
With /32 restored, the installed relay authenticates and replays a new
durable marker. Both combined authority reads precede START_REPLICATION.
A durable floor raise closes the running sender. With `--qualify-sql`, the
installed connector uses the separately pinned SQL client authority and role.
It holds a typed parameterized read session open across the WAL replay, then
reuses that session. When the probe requests an ungranted column, the primary
log must identify the SQL reader, its target table and SQLSTATE 42501
(insufficient privilege). A client
certificate carrying the SQL common name issued by the WAL authority fails
admission. Both sessions originate in the enrolled standby namespace.

The `--separate-storage` variant gives each namespace a distinct disposable
writable volume. It generates the server CA and leaf in the primary volume
and the WAL and SQL CAs, leaves and bundles in the standby volume. The
fixture checks the complete mount set and confirms opposite-role private
keys and bundles remain absent even for container root. The only source
mounts are the three reviewed fixture scripts. The only certificate files transferred are the
three public DER anchors. Both sides use the same explicitly approved
enrollment values and separately stage reviewed executables. Fixtures check
the primary's SQLSTATE 42501 under the authenticated SQL role.

The standby receives an explicit cold backup through a bounded local
operator pipe after a confirmed primary shutdown. The archive includes
regular PostgreSQL data and directories before private-guard provisioning.
The fixture rejects links, special files, unexpected paths, key files,
active SNI mappings and trailing data. It requires the exact PostgreSQL 19
version marker and a nonempty regular control file, compares an archive
digest at both ends and checks the restored control-file state and identity. The shared-volume variant remains
available as the earlier control. Neither variant demonstrates independent
physical hosts or independent operator custody.

To repeat this gate, supply a matching Linux PostgreSQL 19.0 and OpenSSL
3.5.10 toolchain, a staged Linux build of the operator and WAL packages
and a private Unix libpq dependency. Stage the reviewed fixture consumer
`private_relay_stage.ml` as `libexec/private-relay-bridge-probe` using the
staged `framework-db-pq-wal.startup` and `eio_main` packages. The
`test/pq_sql_server/private_bridge_fixture.py` command accepts the native
prefixes, installation stage, libpq prefix and local image digest. For
`--qualify-sql`, additionally build `test/pq_sql_server/probe.ml` against the
installed `framework-db-pq.operator` and `eio_main` packages and stage it as
`libexec/private-sql-bridge-probe`. The fixture checks guard build provenance
against the workspace. The installed owner verifies the native relay digest
before launching it. Run the transfer admission regression offline with
`python3 -B test/pq_sql_server/test_private_bridge_transfer.py`.

An independent run from integrated revision `6e7b4cb` passed with a fresh
primary, standby and authority. Thirty archived source files from the operator,
WAL startup, server guard and fixture consumer matched the integration checkout.
SHA-256 digests identify the tested Linux artifacts.

| Artifact | SHA-256 |
|---|---|
| Staged source archive | `3f7eb4e882244fb021d6dab2cc2fa5238103c93b08f4e833c3d7165686c6576b` |
| Installed native relay | `bf1adc045713344523e6c460c73bd94ef3fa0f5c0ead13e96ca3a9fe8d123e25` |
| External receiver probe | `7851b57d24290fae88372c00f1d7846fa170560005200d350605e63a97d4dc6d` |

## Admit read-only standby SQL from a separate application peer

The explicit version 5 standby guard has its own approved profile with a
literal standby IPv4 address and port, one exact application IPv4 peer,
PostgreSQL system identifier, server certificate name, dedicated reader role
and database, and two distinct server and application CA public-key pins.
Construct this profile with `Framework_db_pq_operator.Standby_reader`, then
independently approve its fingerprint. A v5 standby consumes the generated
snapshot as `fw-pq-standby-reader.conf`. The owner-only
`fw-pq-sql-policy.conf` contains `version=5`, `standby_reader_sha384` and
`enrollment_sha384` on separate lines in that order. The public DER anchors
are `fw-pq-server-anchor.der` and `fw-pq-client-anchor.der` under the
PostgreSQL data directory. Supply the private server key outside any
transferred backup. The application namespace retains its own client key
and a purpose-bound generation from
`framework-pq-pack-generation --purpose standby-reader`.

Configure the standby to listen on the exact enrolled address and port.
Use a literal `hostssl` HBA row with the approved database, dedicated login,
application `/32`, certificate authentication and
`clientname=DN map=fw_pq_standby`. Grant only the application's reviewed
read operations. The guard requires recovery and the enrolled system
identifier at admission, checks the actual local and remote socket and
selected HBA rule, and refuses replication startup, mismatched identities or
a privileged or member role. The primary's version 4 SQL/WAL profile has
independent credentials. Existing versions 1–4 keep their previous meanings.

The typed application reader accepts only `Query.Read` operations. It binds
the enrolled source address and checks the exact destination and certified
identities. The v5 guard records the verified system identifier in a
read-only internal setting for the admitted backend. Before each business
query, the client checks that setting against its independently approved
identifier on the same leased session. A missing setting, mismatched value
or ordinary custom setting refuses the read. Deploy the matching server guard
before using this reader. The check uses PostgreSQL's settings catalog under
the existing reader grants.

The reader uses a read-only transaction with recovery checks before and
after the query. Its trusted composition can pair the standby with a local
primary pool explicitly, without exposing a standby mutation connector or
falling back on refusal. A v5 server rejects fresh sessions after promotion.
The typed reader refuses on an already admitted connection after promotion
as well. PostgreSQL authentication does not terminate other raw connections
opened before promotion. Operators must retire those separately.

The `--qualify-standby` fixture adds a third independent application
namespace and private volume to the existing `--separate-storage` bridge.
It uses the installed `standby_reader_probe.ml` consumer, built against
`framework-db-pq.operator` and `eio_main` as
`libexec/private-standby-reader-probe` in the installation stage. The fixture
requires an authenticated parameterized read and an ungranted-column refusal,
then exercises a wrong bundle purpose, wrong login, broader HBA, replayed
role privilege drift and owned promotion. Run it with `--separate-storage
--qualify-standby` to exercise the same role independently of the optional
fence grants. The standalone fixture revokes public execution of
`pg_catalog.pg_control_system()` and `pg_catalog.pg_control_checkpoint()`
in the application database and checks the reader's effective privileges.

The same gate renews the client leaf under the existing CA and holds the
role, server and enrollment pins fixed. PostgreSQL supplies the two leaf
serials and backend PIDs, and logs the typed marker query on each backend.
After the old backend closes, the fixture observes a typed query active on
the renewed backend before requesting revocation. The read returns a
connection error, the backend closes, and reads and activation on the
retained reader refuse without additional application SQL or a new dial.
A restarted consumer receives the operator's retained floor explicitly,
rejects the two stale bundles before TCP, then uses an approved generation
above the floor. The fixture qualifies connector generation revocation.
Independent clients and CA-level certificate revocation have separate
operator controls. The bridge uses owned namespaces on one host.

An independent rerun on PostgreSQL 19.0 used the release installation built
from `fba03ce69b17f64bfd104dfc5d0fee0d1bcaf97d`. The installed fence
probe had SHA-256 `d9981445c46dd1950e10b7ac72e3104f56a755f4e07d507d06682d6c340811da`.
With all four fixture options enabled (`--separate-storage --qualify-sql
--qualify-standby --qualify-fence`), the same process committed on the
private primary socket, refused a received but unreplayed write on the v5
standby, then returned its value after replay. Both endpoint logs showed
zero business lookups during the refusal. A separate physical-pair gate
supplied two databases on the same cluster to test database OID mismatch.
[Repository fence fixture](../postgresql-read-fences.md#private-standby-network-fixture)

The installed `framework-pq-deployment-probe` from `0a22f0b` was
independently exercised with `--qualify-deploy-probe` at fixture revision
`73a51ce`. Its Linux executable had SHA-256
`5cb20051e6cc0ea12068893edadc07c833663c1bba605f094314c9510ba3f601`.
The private primary reader and v5 standby reader observed the same baseline
during paused replay and the same committed marker after catch-up. An
incorrect approval opened no database connection. A wrong primary identity
or a delegable fixture privilege was refused before standby admission.
Holding stdin open reached the CLI I/O deadline. A separate lock on the
primary fixture table produced a database timeout during an active query.
The fixture checked redacted output and cleanup before a fresh invocation.
[Deployment probe procedure](pq-postgres-deployment-probe.md)

An installed Linux arm64 PostgreSQL 19 run at `be23f2e5` added
`--qualify-tenant` to the separate-storage, SQL, standby and fence checks.
The tenant probe had SHA-256
`3963a145866a507b18a12d6d0fdef643adc2d8c4eb8af73d3e0ee44d36344560`.
A connected reader refused the next lookup after a column grant with
delegation replayed. The server logs recorded no business lookup during
refusal. Removing the grant option restored the read on that connection.
The standby role held column-level access and lacked permission to execute
`pg_control_system()`. [Tenant bridge procedure](../postgresql-read-fences.md) ·
[Live grant and replay checks](../../test/pq_sql_server/private_bridge_tenant.py)

Production qualification still needs independently provisioned hosts,
separate operator custody of endpoint and role approvals, site firewall
evidence and an explicit deployment run. Monitor the dedicated authority and
plan backup provenance, authenticated floor custody, credential rotation
and reseeding for the intended site.

The private bridge fixture also supports `--qualify-deploy-probe` together with
`--separate-storage --qualify-sql --qualify-standby --qualify-fence`. Stage the
release executable and both installed deployment fixture SQL files from the
same source revision. The app namespace invokes the installed command using
a dedicated read-only primary observation login over the read-only Unix socket
mount. The v5 reader continues to use its separate TLS credentials and route.

The gate checks the closed result on stdout or stderr and counts PostgreSQL
connection receipts and observation queries. It exercises refusal for a wrong
approval before either connection, a wrong primary role or database OID and a
temporary primary column grant before standby dial, and the 15-second active-I/O
cutoff within the 20-second CLI-wide deadline with the input pipe held open. A
separate locked primary query must reach PostgreSQL and time out there, release
its backend without opening a standby
connection, and permit a fresh successful invocation after the lock is
released. The gate observes the same committed marker's received and replayed
positions across pause and catch-up. Request values and database receipts are
excluded from probe results. The gate uses three internal network namespaces
with separate volumes on one Linux host.

## Retained v5 revocation floor

An operator can opt into `Standby_reader.with_retained_reader` using a
separately provisioned PostgreSQL authority on a private Unix socket.
Install `share/framework-db-pq/v5-reader-floor/schema.sql` in a dedicated
durable primary database. Use separate nonmember login roles for floor reads
and raises. Independently record the authority's system identifier and
database OID for `Standby_reader.Floor_store.authority`. The store checks
both against the live database and rechecks the private socket directory.
The v5 endpoint and trust approval remain independently reviewed. Its
enrollment SHA-384, available through `Standby_reader.stage_server`, is the
exact key for the authority row. Leaf renewal under that approval retains
the same floor.

For a fresh authority database named `v5_floor`, the package installs a
[provisioning script](../../lib/db_pq/v5_reader_floor/provision.sql) alongside
`schema.sql`. After applying the schema, connect to that database as its
trusted provisioning owner using `psql -X`. Set the psql variables
`enrollment_sha384` and `initial_floor` to the independently approved
fingerprint and inclusive cutoff. Run `share/framework-db-pq/v5-reader-floor/provision.sql`
from the installed prefix. The script checks the connected database and
creates the dedicated logins, enrollment row and grants in one transaction.
If either login already exists or an input fails validation, the transaction
rolls back. Use the installed SQL as the reference when reviewing a deployment
with different database or login names.

Keep the writer credential in operator custody. The application-side
operator needs only the floor-reader credential, separate from the
certificate identity and grants for the standby. The installed WAL floor
and its authorization remain separate. Preserve the retained floor when
rebinding a login OID, moving the authority, recovering from backup or
approving a replacement trust policy. Startup trusts the pinned authority's
recovered state. A restore to an earlier floor requires independent
continuity evidence before restarting readers.

`Floor_store.raise_to` confirms the actual writer principal and authority
inside the transaction. The floor can only increase and repeated lower
requests return the existing floor. After `Commit_unknown` or cancellation
during commit, use a fresh authorized reader. An observation at or above
the request confirms the retained state. Keep an unreadable or insufficient
observation unresolved and inspect the authority before taking another
operator action.

The reader observes the floor before it opens the scope, before helper
startup and after warmup. All standby routes share the same checks before
checkout, before query dispatch on the admitted generation, and after the
query before releasing its result. At most four floor observations run or
wait per reader. Each observation has a four-second database deadline.
A raised floor affects a scope at its next observation. A read that passed
admission may complete on PostgreSQL while that scope observes the raise.
The postcheck discards the provisional result if its generation is now
revoked or the authority check fails. A raise committed after the final
observation may take effect after that result. Discovery of a lower floor,
authority loss, or revocation cleanup failure closes the scope and requires
a fresh open. Use `Standby_reader.revoke` for an immediate local cutoff
when the operator owns that scope. The explicitly supplied floor entry
point remains available. CA and raw peer session withdrawal remain
separate operator controls.

Use `@test/v5_reader_floor/v5_reader_floor` for the owned authority gate.
Add `--qualify-retained-floor` to the existing standalone Linux bridge
arguments to exercise the installed v5 endpoint. That gate holds a real
read on the standby while the app namespace raises the floor or loses
its reader grant. PostgreSQL logs the completed query and transaction
before the consumer withholds the result and closes the backend.

The bridge also holds the renewed generation in a PostgreSQL 19 login
event trigger after the server has admitted the connection. The floor
writer commits a raise before login continues. The app refuses to publish
that generation, closes its backend, and issues no business query.

With `--qualify-fence --qualify-tenant` enabled as well, the app restarts
its owned floor authority and observes the retained floor before activating a
higher generation. An opaque tenant repository lookup reaches a standby
barrier in an additional restrictive fixture policy. The floor writer
raises the floor while the typed lookup is active. The standby logs
successful query completion and COMMIT, and the bound repository refuses
the provisional result and later reuse.
