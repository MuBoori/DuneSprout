# Read-after-write fences on a physical standby

Ordinary typed reads still default to `Postgres.Read_router.Fresh` on the
primary. `May_lag` explicitly permits stale reads on the standby. An
application that needs a standby read after a particular committed write
can use the optional fenced adapter. Its outcomes distinguish available data,
lag, refused lineage and read failure.

Trusted bootstrap supplies the existing router and a separate writer source.
Approve the exact system identifier and timeline using the deployment's
independently reviewed metadata. The system identifier is canonical positive
unsigned 64-bit decimal. A timeline is a positive unsigned 32-bit integer.
The operator must establish that the standby streams from the approved
primary and disable automatic reuse of that approval across promotion,
restore or topology change. Fences are process-local values scoped to one
approved adapter. Their WAL positions cannot be constructed by application
code or transferred between adapters.

## Database preparation

Use distinct writer, primary-reader and standby-reader roles with only their
application grants. Install `share/framework-db/read-fence-observer.sql` in the
approved application database on the primary so it replays on the standby.
The authorized operator provisions `framework_read_fence_observer` as a dedicated
`NOLOGIN INHERIT` role first. The script creates its own schema and installs a
fixed, no-argument security-definer function. It projects only the active
receiver timeline when the receiver reports both a matching stream start and
receive timeline. The owner has PostgreSQL statistics authority for that
operation. Business roles receive neither the owner role nor broad PostgreSQL
statistics authority.

Provisioning validates the owner and its memberships under bounded shared
catalog locks before granting statistics authority. It refuses incoming role
memberships and allows only the managed statistics membership on the observer.
On PostgreSQL 16 and later this grant inherits statistics access without
granting SET or ADMIN authority. An identical observer may serve another
approved database. The schema is created exclusively in each database.

Grant the writer and standby-reader roles `EXECUTE` on
`pg_catalog.pg_control_system()`. Also grant the standby reader `EXECUTE` on
`pg_catalog.pg_control_checkpoint()`, `USAGE` on `framework_read_fence` and
`EXECUTE` on `framework_read_fence.receiver_timeline()`. Review these grants
with the site's existing metadata privileges. Ordinary primary reads and
unfenced standby reads require no new grants.

## Write and read outcomes

`write_fenced` accepts a typed transaction callback. It verifies the approved
system and current insert timeline, and requires `fsync=on` and local or
stronger synchronous commit. It checks the settings again before commit and
keeps the original primary lease for the confirmed post-commit flush position.
It also seals the PostgreSQL database OID observed on that same writer lease.
Only logged data in the same transaction is covered. Use a transactional
operation receipt when writing changes that may need reconciliation.

- `Fenced (value, fence)` confirms the write and gives the caller a fence.
- `Committed_without_fence value` confirms the write even when the later
  observation or a returned writer-source cleanup error invalidates its fence.
  The caller can use the application's authorized fresh path to obtain data.
- `Error Commit_unknown` means the commit acknowledgement was uncertain.
  Observe the operation's existing durable receipt before considering any
  new write.

The callback's session view expires on return and any still pending operation
forces rollback. The observation after confirmed commit has the ordinary
bounded statement deadline. Exceptions, including Eio cancellation and
interrupts, propagate under the transaction and source lifetime. A cancelled
or interrupted caller should reconcile its operation receipt, including when
shutdown happens after commit and before an outcome reaches the caller.

The writer samples the cluster's flush position after commit. On an idle
standby the committed row can already be visible while replay still falls
short of that position. For example, the receiver can have the first page
of a later WAL record while recovery still needs the remainder. Fenced reads
return `Fence_lag` until replay reaches the sampled position.

`find_after`, `find_opt_after` and `collect_after` open one read-only
`READ COMMITTED` transaction on the selected standby. They verify recovery,
system identity, the writer database OID, checkpoint timeline and active
receiver timeline, then compare
the unsigned replay position with the write fence. The business statement
takes a new snapshot in that same transaction after the replay observation.
Recovery is checked again before returning rows. A lagging, unrelated,
unobservable or already promoted endpoint executes no business query. No
automatic wait, retry or fallback occurs. Loss of recovery during a read
discards the result. The read mode proves a lower bound on replay of the
approved write. Later authorization changes or later data writes can still
be ahead of that bound. Continue to use existing tenant authorization and
choose primary reads when they depend on a later revocation.

Physical WAL replay is cluster-wide. A different database on the same standby
cannot satisfy a fence by replaying far enough, even if it contains the same
table and row key. PostgreSQL preserves a database OID across a rename. The
same approval accepts the renamed database once replay has applied the
rename and the operator has updated the source to connect to its new name.

## Repository transactions

For repositories that accept `?work:Postgres.Unit_of_work.t`, bind fences
to their existing manager with `Unit_of_work.approve_fences`. Bootstrap
uses the same pool to construct the manager and each participating
repository. The fenced manager supplies that exact pool for the verified
write lease. The application callback receives only the ordinary opaque
unit of work, so it can compose several existing repository calls before
the one confirmed commit.

The demo exposes this through `Notes_repository.with_fences`,
`run_fenced` and `find_after`. For example, once bootstrap has supplied
the fenced capability and the notes repository, an application can write
a note with its existing typed input:

```ocaml
let committed = Notes_repository.run_fenced fenced (fun work ->
  Notes_repository.create ~work notes create_input)
```

When `committed` contains `Fenced (note, fence)`, pass that fence and
`Notes_repository.id note` to `Notes_repository.find_after fenced`.
`Fence_lag` and `Fence_refused` are explicit read results. The repository
keeps its existing note type and binds the reader's parameters through the
same typed lookup.

A repository with a dedicated tenant login can join the same writer transaction
through `Postgres.Work.with_tenant binding work`. The tenant notes repository
exposes this as `Tenant_notes.in_work notes work`. Calls on the returned
repository lock and verify the active tenant binding on the writer's existing
session. The row lock lasts through the outer commit or rollback. The scoped
access expires after each call, and retaining the repository cannot extend
the lifetime of the unit of work. A failed authorization or wrong pool vetoes
the outer transaction even if the caller handles the error.

The tenant fixture exercises a real fsync-enabled primary with forced row
security. It obtains a write fence, verifies isolation from a second tenant
login, and observes a competing revocation waiting on the binding row after
the joined repository call returns. Standby reads have their own authorization
and replay checks. [Tenant fixture](../test/tenant/test_tenant.py)

Each enlisted repository must use the exact writer pool object. A second
pool with the same configuration is a different binding. A rejected
join or a joined callback failure vetoes the fenced transaction even if
the application handles the error locally. Cancellation closes the unit
through the ordinary rollback path. A retained unit expires before the
commit or post-commit observation and cannot admit another operation.
The ordinary unfenced unit-of-work entry point retains its existing
semantics.

The socket fixture uses a real physical primary and standby with separate
readers and an independently observed writer. It checks lag after receive
while replay is paused, catch-up, promotion, insufficient commit durability,
wrong writer metadata, rollback, declined post-commit observation, source
cleanup error, and a lost commit acknowledgement. Only the caught-up route
runs the fenced business read. Unsafe pre-existing observer roles are refused
without a grant or schema. The fixture passed on private Unix sockets in
PostgreSQL 15.20 and 19.0. The release-installed native and bytecode
consumers passed on PostgreSQL 19.0 and refused fabricated fence and routed
mutation types at compile time.

The database subcase checks that each fenced read variant refuses a same-cluster
database with a decoy row, before running its business query. It also checks
successful reads across a same-OID database rename.

The repository subcase applies the shipped notes migration. It rolls back
cancelled and invalidly joined writes, creates and updates one note on the
same unit and checks that neither endpoint runs the notes lookup during
lag. The standby returns the committed note after replay resumes.

## Dedicated tenant standby lookups

Trusted bootstrap independently binds a tenant writer on the private primary
socket and a `Postgres.Tenant_standby` reader on a private standby socket.
Pin the reader's actual PostgreSQL role OID, login, intended tenant and
protected layout. The roles and pools must be distinct. The writer and
reader declarations must name the same tenant and layout. Approve the pair
for the verified system identifier and timeline using the existing observer
grants. The read role receives SELECT on its protected relation and tenant
binding columns. The scoped check verifies forced row security, restrictive
policy metadata and the active binding, and refuses mutation privileges on
the protected relation and tenant authority tables. The reviewed migration
owner is responsible for the predicate and check expressions installed in
the policy. The typed lookup also supplies its own tenant predicate.

The dedicated standby role needs nondelegable SELECT grants. The scoped
lookup refuses effective table or column SELECT grant options and,
on PostgreSQL 17 and later, MAINTAIN on the protected relation or either
tenant authority table. This includes privileges available through role
membership. These checks run at dedicated tenant lookup admission.
Ordinary application connections continue to use the runtime's general
server and login checks.

The demo exposes `Tenant_notes.Standby.bind`, `approve`, `run_fenced` and
`find_after`. Fence creation checks and locks the writer binding in the
confirmed write transaction. The reader takes an opaque fence and note ID.
Its registered lookup builds equality on the approved tenant and identity
columns and supplies the tenant internally. The fence belongs to that pair.
Access to a raw SQL session and arbitrary read descriptors remains outside
this interface.

A read checks replay inside a read-only transaction on the approved standby.
A zero-row SELECT on the declared identity column locks the relation through
the end of that transaction while preserving column-level grants. The reader
checks the active binding and restrictive policy before the lookup. The
lookup statement rechecks the binding and policy in the same snapshot as
the row lookup, so authorization refusal is distinct from an absent row.

A revocation replayed before that statement's snapshot returns
`Read_failed Unsafe_role`. An earlier fence can still observe authorization
valid in its statement snapshot. A new fence taken after revocation refuses
while replay is behind it. Recovery or lineage changes detected by the final
check discard the provisional read. Promotion can occur after the final
check. A lagging or unavailable endpoint returns an error without fallback.

The installed `framework-kit.tenant_notes` example creates a note through
the enlisted writer and reads its ID from the standby. When replay lags,
it retains the ID and fence for a later read. A confirmed write survives a
subsequent read failure. The example is installed under
`share/framework-kit/examples/tenant/read_after_write.ml`.
[Typed application example](../examples/tenant/read_after_write.ml)

The physical fixture tests the opaque reader alongside direct SELECT
controls under the forced row policy. It exercises lag, caught-up reads,
wrong role or tenant and role OID, excess privileges, changed policy,
replayed reader revocation, writer rollback and a lost write acknowledgement.
The interface is qualified on private Unix sockets. The installed fence
gate builds the exact tenant notes repository and shipped migration sources
against staged database and migration packages, then runs the owned cluster
scenario in native and bytecode. The network fixture below uses the generic
fenced router.
[Dedicated tenant standby fixture](../test/replica/tenant_fence_scenario.py)

## Private standby network fixture

The owned Linux bridge fixture provisions an explicit v5 standby reader and
a separate application namespace. The writer stays a dedicated primary
PostgreSQL Unix-socket role. An additional disposable volume exports only
its socket directory and lock file to the application namespace as a
read-only mount. Each namespace retains a separate private data and key
volume. The fixture checks every effective local HBA rule. Physical
replication and unrelated logins are refused on the exported socket. The
primary admin requires SCRAM, and its access file stays in the primary
private volume. The writer has a literal peer mapping and can insert the
logged fixture row, return its ID and obtain approved system metadata.
It cannot select the committed body.

One installed application process uses the local writer pool and its
`Standby_reader` to compose a router and fenced unit of work. It commits a
typed insert while standby replay is paused and retains the exact opaque
fence in memory. A separate authorized observer confirms that the standby
has received through a primary flush sample taken after the confirmed
write. Replay stays paused at its original position. The same token returns
`Fence_lag` and neither database logs a business lookup. After replay
resumes and reaches that sample, the same token returns the committed body
through the standby and only the standby logs the lookup. No token or
primary admin credential is handed between the supervised processes.

Use the owned [private bridge fixture](verification/pq-postgres-private-pair-enrollment.md#qualify-the-explicit-private-session)
with `--separate-storage --qualify-standby --qualify-fence`. Also compile
`test/pq_sql_server/standby_fence_probe.ml` against the staged
`framework-db-pq.operator` and `eio_main` packages and install the test probe
as `libexec/private-standby-fence-probe` in the fixture stage. This exercises
one host with distinct namespaces and private volumes. It does not establish
a cross-host Unix-writer transport or independent host deployment.

### Tenant repository over the enrolled v5 standby

Trusted composition obtains a reader with
`Framework_db_pq_operator.Standby_reader.bind_tenant standby ~login_oid ~tenant_id layout`.
Supply the independently reviewed role OID and the repository's declared
layout. The connector supplies its enrolled login, database and system
identifier. Pair that reader with the separate writer binding through the
repository's existing `Standby.approve` function. Application code uses
`Standby.run_fenced` and `Standby.find_after` without receiving a transport
source, connection, or writable standby capability.

Grant the v5 reader only the projected business columns, the tenant binding
columns required by the installed boundary, and execution of
`pg_catalog.pg_control_checkpoint()` and the fixed
`framework_read_fence.receiver_timeline()` projection. It also needs usage on
their schemas. The v5 reader gets the authenticated system identifier from
the internal setting on its leased backend and does not need execution of
`pg_catalog.pg_control_system()`. The separate writer keeps its existing
fence and tenant-write grants. Apply the same migration-owner and forced RLS
policy review as for private-socket tenant routing.

A read still requires the same database OID, checkpoint and live receiver
timeline, adequate replay, and the matching active tenant login and OID.
A revoked generation cannot admit another operation. After a lease returns,
the connector discards its result if that generation was revoked during the
operation. A read can still race a revocation after that final check. Reload
or migration changes to tenant bindings are visible at the existing lookup's
standby snapshot boundary after replay. There is no primary fallback.

To retain revocation across application restarts, the operator can open
the reader with `Standby_reader.with_retained_reader`. Its private authority
stores the highest **revoked** generation for the approved enrollment.
For example, after generation 9 served with a retained cutoff of 4, a
restarted reader can still activate an approved generation 7. To withdraw
generation 7 and all its predecessors across restarts, the operator must
raise the cutoff to at least 7 and confirm it on the authority. Restoring
the authority from backup requires independent evidence that the recovered
cutoff includes all prior revocations. [Provision and reconcile the reader authority](verification/pq-postgres-private-pair-enrollment.md#retained-v5-revocation-floor)

To qualify the installed composition, compile the repository sources
`examples/tenant/tenant_notes.mli` and `tenant_notes.ml` with
`test/pq_sql_server/tenant_standby_probe.ml` against the staged
`framework-db-pq.operator` and `eio_main` packages. Place the native fixture
as `libexec/private-tenant-standby-probe`, then add `--qualify-tenant` to the
owned Linux bridge command above. This adds a forced-RLS foreign-row control,
lag and catch-up, live role OID and binding refusal, system approval mismatch,
and revoked generation after removing standby system-catalog execution.
On an active v5 connection, granting a column with delegation caused the
next tenant lookup to refuse as soon as the grant replayed. The logs showed
zero business lookups during refusal. Revoking the grant option restored
the read while preserving ordinary column access. The
bridge uses separate namespaces and volumes on one host. Independent host
provisioning and operational qualification remain open.
