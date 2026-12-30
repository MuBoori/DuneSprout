# Optional PostgreSQL 19 PQ SQL server guard

The `framework-db-pq-server` package installs an explicit operator build tool
and reviewed native sources. The default Kit continues to use private Unix
sockets. Installing the build tool or building the normal workspace needs
no PostgreSQL 19 server headers. The tool builds a server module only when
an operator supplies the PostgreSQL 19.0 server toolchain and its OpenSSL
3.5.10 shared-library prefix. The version 1 policy admits one certificate-authenticated
SQL identity on the selected PostgreSQL instance. An explicit version 2
policy admits one SQL identity and one physical sender on the same loopback
PostgreSQL primary. Version 3 can validate a private-pair policy during
staged startup and exits before listening. Version 4 is an explicit private
pair profile with exact local and peer socket bounds. Version 5 admits one
dedicated application reader on a recovering standby. [Private bridge qualification](pq-postgres-private-pair-enrollment.md#qualify-the-explicit-private-session) [Installed client operator](pq-postgres-operator-design-2026-12-05.md)

## Build and review

The operator builder runs with Python 3. Use the `pg_config` from the reviewed PostgreSQL 19.0 deployment and an
absolute, trusted compiler path. The output directory must already exist
with owner-only permissions.

```sh
framework-pq-build-server-guard \
  --pg-config "$PG19_BIN/pg_config" \
  --openssl-prefix "$PG19_SERVER_OPENSSL" \
  --output-directory /operator/private/guard
```

The fixed outputs contain the shared module and its provenance. The
provenance records PostgreSQL and OpenSSL versions, OS, architecture and
SHA-256 digests for the module, sources, compiler, installed PostgreSQL
binary and selected headers and OpenSSL libraries. It includes neither
toolchain paths nor credential material. Review those digests against
the deployment's trusted build inputs. The loader has PostgreSQL's
module-magic ABI check. Its initializer checks the exact runtime version,
the OpenSSL version and the shared-preload context before loading policy.
It relies on the operator to preserve the approved native executable and
library paths and their contents throughout deployment.

An existing output path is never replaced. Publish the module only after
both output files are present and the provenance matches the bytes. If
publication is interrupted, inspect the retained files and rebuild to a
fresh approved directory when needed.

## Provision one SQL profile

Keep the PostgreSQL data directory and its ancestors under the dedicated
server account and reviewed operators. Put the approved DER client
authority in `fw-pq-client-anchor.der` in the data directory. Provision
`fw-pq-sql-policy.conf` in that directory, with these exact field names and
order and a final newline.

```text
version=1
role=app_reader
database=app
client_cn=app-reader
client_anchor_sha384=<approved lowercase SHA-384 digest of the DER anchor>
```

Both inputs must be owner-owned regular files with a single link and no
group or other access. The initializer refuses missing, malformed or
over-limit files and mismatched anchor bytes. It snapshots the approved
policy and anchor at startup. A deliberate restart selects new policy.
Provision the server certificate, key and client trust with PostgreSQL's
native configuration and protect its private key separately.

Configure the absolute path of the reviewed module in
`shared_preload_libraries`. Set `ssl=on`, `ssl_sni=off`, both minimum and
maximum TLS versions to `TLSv1.3`, `ssl_groups='MLKEM768'` and
`ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'`. Configure the client CA file
for PostgreSQL and the matching certificate-only HBA and DN mapping.
For the example above, a loopback HBA selection is
`hostssl app app_reader 127.0.0.1/32 cert clientname=DN map=fw_pq`
and the corresponding identity map is `fw_pq CN=app-reader app_reader`.
Refuse other network rules and provision separately scoped private Unix
administration. Keep role grants limited to the intended application's work.

The guard checks the TLS settings, PQ server certificate profile, full
presented and verified ML-DSA-65 client paths and exact client authority.
Before admitting SQL it checks the selected HBA method and mapping,
certificate DN, database, role, negotiated profile and peer Finished.
On TCP, physical and logical replication modes are refused, as is a
SQL login carrying SUPERUSER, REPLICATION, CREATEDB, CREATEROLE or BYPASSRLS.
The guard checks these attributes on the login and any group reachable
through PostgreSQL SET-enabled memberships. It refuses any membership
administration grant in the login's membership graph. In combined profiles
it also refuses any path to the configured WAL role. Admission visits at most
32 distinct roles, including the login, and 128 matching membership rows.
After a cold restart, PostgreSQL can authenticate the first client before
the shared membership index descriptor is available. The guard scans the
shared catalog heap in that case and uses the index when its descriptor
is ready. The limits bound the reachable graph. A cold heap scan can read
unrelated catalog pages.
Multiple paths to a role count as one visit, and all grant rows count toward
the row limit. Exceeding either bound refuses the connection. Ordinary
reader groups are allowed. PostgreSQL controls inherited object rights, and
operators remain responsible for reviewing object ACLs, ownership and role
grants. These checks apply to new admissions. Retire established sessions
separately when changing role policy.

The installed PostgreSQL 19 fixture confirms a read available only from an
inherited group, refuses administrable intermediaries, and checks a role
reached through both SET-disabled and all-SET paths. It also verifies
admission at both graph limits and a fixed server refusal beyond each.
Across separate clean restarts, the fixture authenticates the SQL reader
and the physical WAL receiver as first clients. The reader fetches its
granted column and the receiver verifies the primary system identifier and
timeline before any administrative SQL session opens.

On the single-host Linux bridge, a separate application namespace made the
first connection to a cold, recovering PostgreSQL 19 standby. The fixture
checked the absence of the shared catalog cache and of earlier connection
receipts before starting the client. The installed v5 reader fetched its
authorized projection, and PostgreSQL returned SQLSTATE 42501 for the
ungranted projection. The same run then exercised replay, revocation and
promotion. The [standby fixture](../../test/pq_sql_server/private_standby_sql.py)
records these checks. Independent two-host qualification remains open.
The named SQL role cannot authenticate on a Unix socket.
Other private Unix roles still follow separately provisioned PostgreSQL
rules. The post-authentication hook refuses unauthorized admission even
if a mistaken HBA would otherwise accept it. Operators still own the HBA
configuration and should verify there are no other routes or authentication
challenges on the protected listener. The tested server preloads the guard as its only extension. Any additional native code loaded by PostgreSQL shares its authority and must preserve the TLS and authentication hooks.

## Combine SQL and physical WAL on loopback

Select policy version 2 explicitly. Supply the same SQL bindings and append
exactly these fields, in order, to the policy file.

```text
wal_role=fw_wal_receiver
wal_client_cn=framework-wal-receiver
wal_client_anchor_sha384=<approved lowercase SHA-384 digest of the separate WAL DER anchor>
```

Place that anchor in the data directory as
`fw-pq-wal-client-anchor.der`. The bound input is 1,024 bytes and the
final newline is required. Provision distinct login names, client DNs,
self-signed CA subject names and CA public keys. Reissuing an approved
CA certificate around the same key does not create a second authority.
Use independently provisioned private client keys for each identity. The
combined profile admits only a direct client leaf-to-root chain. It records
which pinned root authenticated the TLS client and carries that exact
identity into PostgreSQL's admission check.

Set `listen_addresses='127.0.0.1'` and supply both approved client roots to
PostgreSQL's `ssl_ca_file`. Use a singleton, unquoted HBA database and login
for each rule and separate, explicit DN mappings. On every new connection
the guard checks that PostgreSQL matched a numeric single-host rule for
the actual peer at `127.0.0.1`. Broadening the rule to a subnet or
`samehost` causes both SQL and WAL admission to fail after HBA reload.

```text
hostssl app app_reader 127.0.0.1/32 cert clientname=DN map=fw_pq_sql
hostssl replication fw_wal_receiver 127.0.0.1/32 cert clientname=DN map=fw_pq_wal
```

The SQL projection proceeds only under the SQL profile, for its registered
database and a nonsuperuser without REPLICATION. The guard also refuses
the SQL login if it belongs to the configured physical replication role,
directly or through another role. Unrelated application groups remain
available. The WAL profile requires
a dedicated login with REPLICATION and a physical sender session. On each
new WAL connection the guard checks the login's current PostgreSQL role
attributes and memberships. SUPERUSER, CREATEDB, CREATEROLE, BYPASSRLS
or membership in another role disqualifies the login. After changing a
grant, operators must separately handle sessions that already authenticated. Ordinary
SQL, logical replication and crossover between the two approved client
authorities are refused. Both protected logins are refused on Unix sockets.
Private administration uses a different separately provisioned login.
Version 1 retains its SQL-only admission and existing `fw_pq` map.

A PostgreSQL REPLICATION role has physical replication privileges beyond
the sequence of commands that the reviewed WAL relay emits. Server
authentication verifies the role and physical protocol mode. Keep the
replication credential private to its reviewed deployment owner. Client
bundle purpose separation, pinned physical identity and finite streaming
limits remain independent controls. [Installed WAL owner](pq-postgres-wal-installed-startup.md)

## Stage version 3 private-pair policy

Generate the v3 startup projection through
`Framework_db_pq_operator.Private_pair.Server_guard.project` from an approved
enrollment and a separately reviewed SQL role, database and certificate
common name. The result includes the bounded policy snapshot, its SHA-384
fingerprint and the enrollment's independently approved SHA-384 fingerprint.
The enrollment binds the host, endpoint, cluster and authority declarations.
The projection additionally binds the SQL profile. Review the complete
projection independently. Keep both approval pins under the trusted
operator's custody. [Private-pair enrollment](pq-postgres-private-pair-enrollment.md)

In a disposable PostgreSQL data directory, write the snapshot to
`fw-pq-private-pair.conf` and the following closed record to the existing
`fw-pq-sql-policy.conf`. Use regular, owner-only files with exactly one link.
The digest fields below stand for approved lowercase SHA-384 hex strings.

```text
version=3
private_pair_sha384=<approved projection fingerprint>
enrollment_sha384=<independently approved enrollment fingerprint>
```

Supply the three owner-only DER trust anchors as
`fw-pq-server-anchor.der`, `fw-pq-client-anchor.der` and
`fw-pq-wal-client-anchor.der`. Startup verifies the canonical private IPv4
tuple and exact configured service port, distinct literal SQL and WAL role
declarations and certificate names, PQ anchor types and SHA-384 public-key pins. It checks the
configured server certificate's PQ chain and literal DNS SAN against the
pinned server anchor. It opens one regular certificate file without following
a final symlink, checks that its owner is PostgreSQL's operating-system user
or root, and rejects group or other write permission. Public read permission
is allowed. It parses the resulting snapshot, limited to 256 KiB, as the PEM
leaf and optionally the exact pinned root. Additional certificates, unparsed trailing material and unconsumed bytes
inside a decoded PEM certificate are refused.
Live certificate possession, client negotiation, endpoint admission and a
fresh durable binding check remain separate work.

Successful validation ends with the fixed diagnostic
`FWPQ private-pair staged policy verified; listening disabled` and a failed
PostgreSQL startup. PostgreSQL 19 loads the shared-preload module before
opening its TCP or Unix listeners. Existing modes retain their address bounds.
The native predicate fixture exercises an exact IPv4 destination and port,
source and `/32` HBA address using in-memory socket records. Those records
exercise the predicate only. The staged PostgreSQL fixture uses a disposable
local process and verifies that both its Unix and loopback TCP sockets remain
absent after v3 startup. This is single-host staging evidence.

## Owned qualification

The fixture stages the package and the SQL connector independently, builds
the module with the installed tool, and preloads the staged artifact on
an owned loopback server. It checks the loaded path and guard records.
A valid credential reads the allowed column through the installed
connector and receives a permission refusal for the ungranted column. Refusals include invalid policy or TLS setup,
mismatched peer name, client authority or DN, and accidental plaintext
or Unix admission of the protected role. The same gate restarts the owned
primary with version 2. A held SQL session remains admitted while the
physical probe authenticates using an installed, purpose-bound generation
and proves the live system identifier and timeline with PostgreSQL's
`IDENTIFY_SYSTEM`. The native protocol controls verify SQL and logical
requests under the WAL certificate are actually refused by the server.
The gate crosses both trust authorities, tests CA public-key reuse and
confirms that withdrawing the physical role privilege leaves SQL available.

The optional replay gate stages the installed WAL owner and observer as
well. It cold-copies the disposable primary, starts the owner with a separate
private PostgreSQL floor authority, and connects the owned standby. With the
installed SQL session still held, the gate observes a single active TLS 1.3
physical sender and waits for the standby to both receive and replay the
primary's durable commit fence. It verifies the replayed row, queries through
the same SQL lease again, and checks that stopping the owner retires the sender
and removes the private listener socket. On a fresh receiver connection the
same gate exercises the installed private staging owner, including mismatched
bundles and an unavailable or revoked authority. The gate uses PostgreSQL
19.0 with durability enabled.

An independent installation from revision `263b857` passed the complete
`--replay` gate in dev and release on fresh loopback clusters. Each run
also checked direct and nested SQL membership in the WAL role, excess
physical login privileges, and successful admission after revocation.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/pq_sql_server/check_installed.py \
  --profile release --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL" --replay
```

Host ownership, independently approved credentials, HBA and mapping
provisioning, operating-system permissions, role and schema grants, and
safe deployment and rotation remain operator responsibilities. The guard
has no authority to modify those settings. The gate uses one host.
The independently staged bridge fixture qualifies non-loopback WAL in local
Linux network namespaces. Qualification on independent hosts remains open.
