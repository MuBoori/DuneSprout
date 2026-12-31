# Disposable PostgreSQL restore and worker replay

This local rehearsal covers part of the [production roadmap](../release-plan.md).
It uses a freshly generated authenticated app and synthetic data. It does
not accept a database URL, backup file or credentials from an operator.
Use the project switch and matching PostgreSQL binaries, including
`pg_dump` and `pg_restore`. Run from the repository root after building
the grant helper. The [CI workflow](../../.github/workflows/ci.yml) runs
each profile as a separate Linux step after its full build and suite.

```sh
opam exec --root .opam-root --switch . -- dune build -j 1 bin/framework_grant.exe
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_private.py --profile dev
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_private.py --profile release
```

Each run installs the selected profile, generates an application and
registers the same typed job used by the installed starter tests. Three
successive clusters use fsync, private Unix sockets and distinct migration,
account, setup, producer and worker roles. The app installation is shared.
Each cluster starts empty.

## Backup and replay

The [restore test](../../test/job_scaffold/check_restore.py) uses the first
two clusters. Run it alone with the same profile flag to diagnose a failure.

1. Apply the registered migrations and grants, create two synthetic
   accounts and private notes, then complete one job.
2. Dispatch a second operation. Hold the effect table lock until PostgreSQL
   confirms that the worker is waiting to insert. Kill only the worker
   child. Require a claimed job, one effect and one receipt.
3. Sign in and save an edit form. Open a second, anonymous session.
   Confirm that the offline procedure rejects a populated session table.
   Dump as the migration role into a private temporary directory with
   `--exclude-table-data=public.fw_sessions`. Sign out after the snapshot,
   check that the old cookie is denied, then stop the first cluster.
4. Restore into an empty database in one transaction under fresh roles.
   Check the applied migration manifest and compare ordered row digests
   for all seven tracked relations. Check that the producer cannot write
   receipts or effects and the worker cannot insert jobs or read notes.
5. Reconcile the empty session table as described below. Require HTTP 403
   for the old private read, saved edit and anonymous login form. Sign in
   again, read the original note and sign out. Require zero sessions,
   a zero physical count and unchanged durable rows. The test transfers
   synthetic credentials and cookie pairs between clusters in memory.
6. Verify the first receipt. Poll for work until the second lease expires.
   Require exactly one matching receipt and effect for each operation.
   Re-submit the completed operation with its original key, require a
   successful terminal status and prove no tracked rows changed.

Keep the summary, profile, PostgreSQL version and exact Git commit together.
Expected restored counts are two accounts, two notes, two jobs, two native
items, one receipt, one effect and four migration rows. Final receipt and
effect counts are both two. The reported interval begins immediately before
restore and includes lease expiry and replay. It excludes provisioning and
backup creation. The dump digest checks accidental changes inside this
private fixture. It provides no independent authentication of a backup.

## Offline session reconciliation

A complete database snapshot can restore an authenticated session that
the owner revoked after backup. The preprovisioned starter drill keeps
the session table definition, sequence and grants but excludes its rows.
The gate still contains the old count. Never start the app or worker in
this intermediate state.

The [offline SQL](../../config/postgresql/restore-empty-sessions.sql)
applies only to the reviewed starter schema and role layout in this drill.
Use a fresh isolated target, a trusted archive, a private socket and the
non-superuser migration owner. Keep other clients disconnected and revoke
database CONNECT from PUBLIC and all other non-superuser logins before
restoration. The drill deliberately leaves one unused role enabled to
test refusal, then removes its access. Run the script in a fresh
`psql -X -v ON_ERROR_STOP=1` session after verifying the restored manifest.
It locks the session tables and refuses unexpected gate settings or any
session rows. It resets only the physical count. Check the clock floor,
sequence and quota gates against the backup before granting runtime access.
On error keep the target isolated and investigate. Do not clear a live table.

The drill covers neither physical backups nor applications with extra
session dependencies such as flash or recovery tokens. Require a separate
review for those layouts. Before any real reopening, reconcile account
disables, credential changes, role revocations and client trust changes
since the backup against independently retained records. An empty session
table alone cannot establish that restored credentials remain authorized.

## Private submission through sign-out

The [third cluster](../../test/job_scaffold/check_private.py) runs an isolated
test application on a loopback port. Its [migration](../../test/job_scaffold/private/m20261231020000_add_note_review.ml)
adds a nullable, unique job ID to each note. The default starter is unchanged.
The [page](../../test/job_scaffold/private/owner_notes_browser.ml) offers
one submission per draft. The [repository](../../test/job_scaffold/private/note_review.ml)
checks the same rule on a fresh owner-scoped row inside the recipient transaction.

1. Sign in as two preprovisioned users. Deny the anonymous credentials after
   login. Create a draft, then reject another owner's submission, an invalid
   CSRF token and an extra owner field. Check the draft and job counts.
2. Withhold the producer's update privilege on the new column. Require
   the failed write to leave no job, item, effect or receipt. Grant that
   single column and race two submissions of the same form. Require one
   redirect and one denial. Match the winning edit to its job.
3. Require a pending receipt, no offered update and denials for both a
   stale revision and a repeated action using the current revision. Kill
   the worker while its effect is blocked. Check the same conditions again.
4. Restart a worker and wait for lease recovery. Require one effect and
   one matching receipt, an empty subsequent poll and one visible receipt
   for the owner. The other user must see neither the body nor its status
   at any stage. Replay the signed-out session on a read and a write.
   Require both to fail and the durable counts to stay unchanged.

This exercise uses development cookies, an HTTP test client and synthetic
records. It does not expose private routes on the PQ listener. Repeat it
with the controlled client and authenticated handoff on approved staging.

## Remaining evidence

Run on the candidate Linux host under approved recovery objectives. Rehearse
the actual backup custody and key rotation process, measure data loss and
end-to-end recovery time, test restoration of real deployment grants and
verify cross-account isolation through the qualified ingress. Review
forward repair for irreversible migrations. A known completed operation
in this test does not authorize retry of an uncertain commit. For
`commit_unknown`, reconcile current ledger or operation status with
authorized reads before considering a new action.
