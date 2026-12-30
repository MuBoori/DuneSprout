# Durable physical WAL revocation floor

The owned PostgreSQL fixture provisions a database separate from application
state over a private Unix socket. Its only application-specific data is the
inclusive nonnegative revocation floor, the canonical physical cluster ID,
timeline and replication role, a stable operator-chosen endpoint key, and the
two local access role names and recorded role OIDs. No transport bundles, paths, digests, private
keys, certificates, or credentials are stored. An endpoint key belongs to one
reviewed binding and remains stable across generations of its credentials.
Changing the cluster, timeline, physical role, or key requires separate
provisioning. A missing row refuses admission.

The floor reader requires the authority's primary. Each read checks
PostgreSQL recovery state in the same read-only transaction as the floor
lookup. A physical standby cannot authorize a generation, even if it has
replayed the provisioning transaction. The operator remains responsible for
selecting the authoritative primary when restoring or moving the database.

The trusted database owner provisions each binding using
[`schema.sql`](../../test/wal_floor/schema.sql) and the view provisioning transaction below. Give the receiver's floor
reader login database CONNECT, public schema USAGE, and SELECT on the
identity and floor columns. Only a separate operator writer login receives
UPDATE on the floor column, alongside the same SELECT grants. Row-level
security confines each login to its provisioned bindings and requires both its login
name and its current PostgreSQL role OID. Dropping and recreating a same-name
login does not transfer the binding even if its column grants are restored.
Only the provisioning owner can deliberately rebind the replacement login,
retaining the existing floor. It does not grant
application roles access. The writer cannot provision, update the binding or
access roles, delete rows, or decrease the floor. Database owners remain
trusted for schema, grants and persistence. The disposable cluster uses
fixture-local authentication within an owner-only socket directory. A site
must provision its own reviewed local authentication and protect the socket,
credentials and durable database from unreviewed processes.

The separately installed `Framework_db_pq_operator.Wal_receiver.Floor_store`
defines a typed key from the approved cluster, timeline, role and endpoint key.
It has distinct reader and writer scopes, each configured for its expected
login on the private authority database. Use `approve` to restore the floor
and obtain a policy for that exact key and generation. Use `check_current`
before every admission attempt. It freshly reads the original binding and
refuses missing or unavailable data, a decreasing floor, or a floor at or
above the approved generation. Authenticate the bundle and verify the live
physical identity independently before CopyBoth. A floor is not a session lease. A later
revocation affects a fresh observation and requires independent live session
termination if an already-authorized receiver must stop.

Every approval reads through the security-invoker view `public.fw_wal_floor_reader`. Grant the reader SELECT on this view and the underlying key, floor, reader and reader_oid columns. The view checks the PostgreSQL session identity against the provisioned reader name and OID and refuses sessions with effective table or column write grants. The writer confirms the result through a separate security-invoker view that checks its login name and role OID, including for lower or equal requests.

### Upgrading an existing floor database

The optional `framework-db-pq` package installs the SQL files in `share/framework-db-pq/wal-floor/` beneath its installation prefix. Before deploying the new receiver, start psql in that directory and connect as provisioning owner to the dedicated floor database. Run the following in one transaction. Use the reviewed reader and writer logins for their respective grants. The same transaction also completes view provisioning for a new store.

```sql
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = pg_catalog, pg_temp;
\i reader-view.sql
\i writer-view.sql
GRANT SELECT(reader, reader_oid) ON public.fw_wal_floor TO fw_floor_reader;
GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
GRANT SELECT(writer, writer_oid) ON public.fw_wal_floor TO fw_floor_writer;
GRANT SELECT ON public.fw_wal_floor_writer TO fw_floor_writer;
COMMIT;
```

If the reader view has already been provisioned, run only the writer-view inclusion and its two grants in the owner transaction. A missing writer view rolls back a tentative raise. Verify a fresh typed read returns the previously recorded floor for each binding. This additive upgrade preserves stored floors and role OIDs. Until the view and grants exist, the upgraded receiver refuses approval.

The writer runs a typed exact-key update guarded by `floor < requested`
inside a transaction, then checks the observed row. PostgreSQL serializes
competing raises on the same row, and the trigger independently refuses
rollback even for the writer's direct SQL UPDATE grant. A lower or equal
request reports the current floor. It performs no lowering write.

After a lost COMMIT acknowledgement, inspect the exact binding through a
fresh authorized read. A current floor at or above the requested floor
establishes the required revocation state, which could also have been reached
by another operator. A lower, missing, or unavailable observation does not
establish the intended state. Any further raise is a fresh authorized action.
Two real transactions verify the distinction. A deferred constraint rejects one raise at commit and a fresh reader sees the previous floor. A separate raise commits while its acknowledgement is withheld, and a new reader sees the higher floor.

Run the owned fixture from the pinned local switch. PostgreSQL opens an
owner-only socket with `fsync` and synchronous commit enabled.

```sh
opam exec --root .opam-root --switch . -- \
  dune build --profile release @test/wal_floor/wal_floor
```

To qualify a consumer built independently against the staged operator package,
run the installed checker with the owned PostgreSQL binary directory.

```sh
PG_BINDIR="$PG19_BIN" opam exec --root .opam-root --switch . -- \
  python3 -B test/pq_postgres/check_operator_install.py --profile release --floor-store
```

The fixture starts a fresh typed consumer process for every read and raise.
It confirms six concurrent writers are waiting at PostgreSQL before letting
them proceed, then reads their maximum from a new process. It also holds an approval open in a separate process, raises its floor with
the writer, and requires the later check on the original approval to refuse.
It tests cross-binding and application denial, same-name role recreation and explicit
rebind, unavailable and missing data, and
a real committed raise with the server's COMMIT acknowledgement withheld.
The fixture qualifies the local durable authority. Deployment wiring and
operating the receiver across hosts remain separate.
