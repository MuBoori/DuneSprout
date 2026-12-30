# PostgreSQL server compatibility

The release executables from the source at `9b66a11` used the project’s pinned libpq 15.20 on macOS. Each run used the selected server installation’s initdb, pg_ctl, PostgreSQL server and command-line clients. The harness queried the running primary's `server_version_num` before every gate and refused a deliberate version mismatch. All connections used local Unix sockets.

| Server | Verified gates | Official source archive SHA-256 |
|---|---:|---|
| 15.20 | 8/8 | `30e65cbbb771a39b553ed2df7e65622e65647aed55dbc19bd0fe853ff0a08442` |
| 16.16 | 8/8 | `9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a` |
| 17.12 | 8/8 | `9cf136a703d8ee2f83465c43be4e9e8e7930c82b0bfba13be7e2537be769ac55` |
| 18.7 | 8/8 | `441dfae4280cae3e0425e5f876f80559fb0731c140f1aae22b3e5a54d0411bfd` |
| 19.0 | 8/8 | `a89fd70efbad6a08c7dbed8d4872e3af30170d9e5ca9dc7906523be95b4e692d` |

The first 18.7 run reached the one-second lock timeout in the competing migrations case on a shared host. An isolated rerun passed all eight gates with the same binaries and timeouts. At `8a1e33b`, all five servers also passed ten native endpoint cases, including the private socket directory permission check on cold and pooled connections.

The eight gates run 9 native endpoint cases, 5 legacy decoding cases, 48 transaction and adapter cases, 18 migration cases, 4 repository cases, 3 CLI cases, the concurrent retry workflow and the two-server physical replication workflow. The retry workflow checks deadlocks, lock timeouts and independent reconciliation after loss of a commit acknowledgment. The replication workflow enables fsync and checks replay lag, recovery, promotion and read-only transactions. Per-server qualification covers these database paths. Other framework subsystems and remote transports have independent acceptance criteria.

The release migration executable built from the rename implementation in `715078c` passed all 19 migration cases against each of the five listed servers. The new case verifies stored data after a table and column rename, reverses both actions, and confirms that a column-name collision rolls back a preceding table rename and leaves the ledger intact.

At `ae53aaa`, the release executable passed all 20 migration cases on each listed server. The added case installs a named foreign key over existing orphan data, rolls it back, reinstalls it, verifies enforcement for new writes, repairs historical data and validates the constraint. The immediate-validation path refused the same orphan data during installation. Comparing the release demo’s compiled manifest against the pre-change executable confirmed that all eight registered migration descriptors and checksums were identical.

At `9094609`, the extended staged foreign-key case passed on all five servers with a separate runtime login holding an open write transaction. Installation reached the configured lock timeout without recording the migration. Validation later succeeded while a valid child insert remained uncommitted, and the writer committed. A separate CLI test on each server produced `commit_unknown` both for a rollback rejected at commit and for a successful rollback whose confirmation was withheld. A fresh ledger read, schema inspection and rollback preview distinguished those outcomes. [CLI recovery fixture](../../test/migration_recovery/test_recovery.py)

The version-guarded rollback update passed 21 migration cases and the CLI recovery fixture on each listed server. These tests checked an empty ledger, a stale version, a descriptor with a different checksum, preview, uncertain commit recovery and two competing rollback processes. Exactly one competing process rolled back its expected migration. The other returned `rollback_target_changed` and the earlier migration remained applied.

To reproduce with a compatible server installation, follow the [database guide](../postgresql.md#testing-a-postgresql-server-version) and use the [qualification runner](../../test/qualify_postgres.py). Versions and archive digests come from the PostgreSQL project. [Supported releases](https://www.postgresql.org/support/versioning/), [PostgreSQL source archive](https://ftp.postgresql.org/pub/source/).

On December 5, all ten native endpoint cases and four default database CLI cases passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. These cases cover private socket configuration, permission changes between checkouts, new connections, and paths supplied to the notes and migration commands.

The 22-case migration suite including typed column removal passed on all five versions. With a dependent view present, PostgreSQL refused the removal, the view still returned its stored value, and the migration stayed pending. After dropping the view in the disposable fixture, the same migration removed the column and retained the row ID. The first 18.7 run timed out in the separate rename case. The unchanged suite passed on a fresh cluster.

The 23-case migration suite passed on all five versions with the rolling nullability changes. A single runtime connection executed parameterized old and new writes through expansion and backfill, then read required values after contraction. A separate obsolete client received a conflict. Tightening timed out while an uncommitted application write held the table lock, and rollback restored the old writer on the original connection.

All 24 migration cases passed on each listed version with named composite unique constraints. Existing duplicate pairs prevented installation and left the ledger pending. The fixture verified both NULL policies, reuse of a value across distinct composite keys, and removal of the constraint on rollback.

The 25-case suite passed on all five versions after adding typed compound foreign keys. A staged constraint rejected a mismatched child on insertion, detected historical mismatches during validation, and validated after backfill. A parent delete was refused with the name of the declared constraint. The fixture accepts both PostgreSQL diagnostics for this restriction, `foreign_key_violation` and `restrict_violation`.

The account catalog fixture checks both parent deletion and primary-key update against
an existing session reference. PostgreSQL 15.20, 16.16 and 17.12 return SQLSTATE
`23503` for both operations. PostgreSQL 18.7 and 19.0 return `23001`. All five
return `23503` when inserting a session whose account is missing. The fixture reads
the original linked account and session IDs after each refusal. The typed PostgreSQL
adapter maps both integrity diagnostics to `Conflict`.

The compatibility runner also exercises the installed observer provisioning SQL.
Revision `2592037` passed this regression on PostgreSQL 15.20, 16.16, 17.12,
18.7 and 19.0. It provisions against the actual control catalog and then
checks signed catalog values at the 64-bit boundaries against the expected
unsigned physical replication identifiers.

At `2f6e57e`, release binaries passed all nine gates in
`test/qualify_postgres.py` on PostgreSQL 16.16, 17.12 and 18.7. Each run
provisioned disposable clusters on private Unix sockets. The physical-pair
gate checked that a confirmed write could be read on the standby after
replay, refused a read during replay lag and refused the promoted endpoint.
The writer fixture also exercised an uncertain commit acknowledgement.

A separate PostgreSQL 19.0 run installed the release packages into a fresh
prefix and compiled native and bytecode consumers against that installation.
Both passed the physical-pair gate. The installed interface also rejected a
fabricated fence and a mutation passed to a fenced read.
The same release installation gate passed independently at `3f11696` on
PostgreSQL 15.20, including both compiler modes and both type refusals.
[Read-after-write API and operational assumptions](../postgresql-read-fences.md)

The merged database-bound fence at `fba03ce` passed release discovery, the
release build and the physical-pair gate on PostgreSQL 19.0, followed by all
nine compatibility gates on 16.16, 17.12 and 18.7. The physical test used
two databases on the same cluster with a matching key. All three fenced
read APIs refused the other database before running a business query. A
rename retaining the original database OID preserved the fence. The Notes
repository also returned its committed row after standby replay resumed.

On December 6, the guarded BIGINT rollback case passed on PostgreSQL 15.20,
16.16, 17.12, 18.7 and 19.0 in development and release builds. After each
refused rollback, a write as the application role still received the original
column default. An open application read transaction forced rollback to time
out and retained its original results. The migration ledger kept both entries
until the reader closed and a fresh rollback succeeded. These checks used
separate disposable clusters for each version and profile.

## Ten-gate run on PostgreSQL 15.20, December 6

`test/qualify_postgres.py` now runs 10 gates, each on fresh disposable
clusters reached through private Unix sockets:

1. native endpoint selection (`test_native_endpoint`, 11 cases)
2. legacy scalar decoding (`test_legacy_scalars`, 5 cases)
3. PostgreSQL transactions and adapter (`test_postgres`, 71 cases)
4. migrations (`test_migrations`, 35 cases)
5. repositories (`test_repository`, 5 cases)
6. database CLI (`test_database_cli.py`, 15 cases)
7. receiver identifier conversion (`pq_postgres/test_observer_identifier.py`)
8. opt-in transaction retries (`transaction_retry/test_retry.py`)
9. feature flags, with fsync (`flags/test_postgres.py`)
10. physical replication and read fences, with fsync (`replica/test_routing.py`,
    including the repository and tenant fence fixtures)

At `1e11979`, binaries built without `--profile release` (`_build/default`) with the
pinned libpq 15.20 passed all 10 gates on the project-local PostgreSQL 15.20
installation. The command was
`opam exec --root .opam-root --switch . -- python3 -B test/qualify_postgres.py --version 15.20 --bindir .postgres/install/bin`
with `NO_COLOR=1`. It exited with status 0 and printed
"PostgreSQL 15.20 passed all database compatibility gates." The harness checked
the server version before each gate. The complete output, which contains no
credentials, is in the run log (historical material omitted).

PostgreSQL 15.20 is the only version with a recorded run of all 10 gates. No
16.16, 17.12, 18.7 or 19.0 binaries were installed on this host for the run.
The earlier eight-gate results (table above, `9b66a11`) and nine-gate results
(`2f6e57e`, `fba03ce`) on those versions are historical. They do not cover the
feature-flags gate or later changes to the other gates. This run was not a
release-profile run, and it says nothing about remote or TCP deployment.
`postgres-02` and `postgres-04` still require two independently provisioned
hosts.
