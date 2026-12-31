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
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_restore.py --profile dev
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_restore.py --profile release
```

Each run installs the selected profile, generates an application and
registers the same typed job used by the installed starter tests.
The test harness creates two successive clusters with fsync enabled
and private Unix sockets. Each cluster has distinct migration, account,
setup, producer and worker roles.

1. Apply the registered migrations and grants, create two synthetic
   accounts and private notes, then complete one job.
2. Dispatch a second operation. Hold the effect table lock until PostgreSQL
   confirms that the worker is waiting to insert. Kill only the worker
   child. Require a claimed job, one effect and one receipt.
3. Dump as the migration role into a private temporary directory. Stop the
   first cluster. Create a fresh role set and restore the dump into an
   empty database in one transaction.
4. Check the applied migration manifest and compare ordered row digests
   for all seven tracked relations. Check that the producer cannot write
   receipts or effects and the worker cannot insert jobs or read notes.
5. Verify the first receipt. Poll for work until the second lease expires.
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

## Remaining evidence

Run on the candidate Linux host under approved recovery objectives. Rehearse
the actual backup custody and key rotation process, measure data loss and
end-to-end recovery time, test restoration of real deployment grants and
verify cross-account isolation through the qualified ingress. Review
forward repair for irreversible migrations. A known completed operation
in this test does not authorize retry of an uncertain commit. For
`commit_unknown`, reconcile current ledger or operation status with
authorized reads before considering a new action.
