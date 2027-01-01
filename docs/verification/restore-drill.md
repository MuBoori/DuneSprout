# Disposable PostgreSQL restore and worker replay

This local rehearsal covers part of the [production roadmap](../release-plan.md).
It uses a freshly generated authenticated app and synthetic data. It does
not accept a database URL, backup file or credentials from an operator.
Use the project switch and matching PostgreSQL binaries, including
`pg_dump`, `pg_restore`, `pg_basebackup`, `pg_verifybackup` and
`pg_waldump`. Run from the repository root after building
the grant helper. The [CI workflow](../../.github/workflows/ci.yml) runs
each profile as a separate Linux step after its full build and suite.

```sh
opam exec --root .opam-root --switch . -- dune build -j 1 bin/framework_grant.exe
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_private.py --profile dev
opam exec --root .opam-root --switch . -- python3 -B test/job_scaffold/check_private.py --profile release
```

Each run installs the selected profile, generates an application and
registers the same typed job used by the installed starter tests. Six
successive clusters use fsync, private Unix sockets and distinct migration,
account, setup, producer and worker roles. The app installation is shared.
Each starts empty. The fourth also starts two temporary copies in sequence.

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
   check that the old cookie is denied, then disable the second account.
   Retain the current account checkpoint outside the dump before shutdown.
4. Restore into an empty database in one transaction under fresh roles.
   Check the applied migration manifest and compare ordered row digests
   for all seven tracked relations.
5. Reconcile the empty session table. Apply the reviewed disable and
   verify the account checkpoint and grants before allowing application
   connections. Require HTTP 403 for the old private read, saved edit,
   anonymous login form and disabled login. The unchanged owner must still
   sign in, read the original note and sign out. Require zero sessions, a
   zero physical count and no further change to the reconciled rows.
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

## Restored account state

The two-account fixture verifies both passwords before backup. After the
dump it disables the second account and advances its generation. The test
keeps the latest account fingerprints in memory over a private channel
separate from the dump. Restoring the dump alone must fail the check.

The following procedure is limited to the reviewed preprovisioned starter.
Use fresh migration-owner connections with `psql -X -v ON_ERROR_STOP=1`.
Keep raw account data, checkpoint rows and any operator decisions private.

1. With account writers stopped on the source, begin a transaction and
   run the [checkpoint definition](../../config/postgresql/restore-account-checkpoint.sql).
   Retain the ordered `id, fingerprint` rows from `pg_temp.account_checkpoint`
   in protected storage independent of the backup. Close the transaction
   and connection. The fingerprint covers identity, email key, verifier,
   active status, generation and credential revision.
2. Before reopening an isolated target, authenticate the latest checkpoint
   and confirm its deployment, schema and freshness independently. Begin
   a new transaction and run the same definition. Load the retained rows
   as data into `pg_temp.retained_accounts`. Never derive the expected rows
   from the restored database. Stop if the checkpoint is missing or stale.
3. Reconcile changes only from reviewed operator decisions. The fixture
   repeats one known disable for the original identity and generation.
   It never infers a password, account activation or repair from a digest.
   Make the [grant checks](#restored-role-isolation) and the
   [account comparison](../../config/postgresql/verify-restored-accounts.sql)
   in the same transaction as the proposed runtime CONNECT grants. Commit
   only after both pass. On any error roll back and keep clients offline.

Nine rejection cases cover the uncorrected dump, missing, extra and duplicate
checkpoint rows, reactivation, and a change to the generation, credential
revision, email key or verifier. The disabled password must receive the
ordinary forbidden response without a retry hint. The same anonymous
session can then sign in as the unchanged owner.

An outdated dump and an equally outdated checkpoint can agree. The local
test does not prove custody, freshness after a host loss or reconciliation
of a real password reset. Staging still needs an independently retained
record of all authorized changes through the recovery point.

## Restored role isolation

The [access check](../../test/job_scaffold/restore_access.sql) covers this
starter and its synthetic effects table. The migration owner grants database
CONNECT to the account, notes and worker roles in a transaction. Before
commit the check compares ownership and grants against a separate list of
expected permissions. It checks the database, both schemas, every table,
sequence and column in `public` and `framework_internal`, including the
migration ledger. The setup role retains its provisioned rights but cannot
connect. The harness removes the unused app role's schema access.

The drill introduces 31 changes individually. Each must fail with the
expected SQLSTATE and leave runtime access closed.

| Cases | Required refusal |
| --- | --- |
| 3 role changes | `P5101` for membership or elevated role flags |
| 15 ownership or grant changes | `P5102` for missing, extra or delegable rights, including grants on the ledger, its checksum column or its sequence |
| 12 object or default privilege changes | `P5104` for an altered inventory, a routine, row policy, trigger, rewrite rule or customized default grants |
| 1 maintenance connection | `55006` when another session arrives after offline session reconciliation |

Table-wide SELECT grants also apply to future columns. The check compares
ordered column names and relation kinds against the four-migration starter
even when its grants match. This dedicated fixture expects no global default
privilege overrides or overrides in either schema. Review restrictive
customizations too. The check does not validate every type, constraint,
index, function body or object in other schemas.

Keep external admission closed throughout recovery. The final session
check observes one point in time and cannot prevent a later connection.
Start the listener only after the transaction succeeds.

This policy applies to the four-migration fixture. The separate workflow
below adds a fifth migration and different permissions. For staging, review
the actual role and object inventory, including routines, default privileges,
host authentication rules and administrative access. The fixture does
not certify an arbitrary database or untrusted archive.

## Private submission through sign-out

The [third cluster](../../test/job_scaffold/check_private.py) runs an isolated
test application on a loopback port. Its [migration](../../test/job_scaffold/private/m20261231020000_add_note_review.ml)
adds a nullable, unique job ID to each note. The default starter is unchanged.
The [page](../../test/job_scaffold/private/owner_notes_browser.ml) offers
one submission per draft. The [repository](../../test/job_scaffold/private/note_review.ml)
checks the same rule on a fresh owner-scoped row inside the recipient transaction.

1. Sign in as two preprovisioned users. Deny the anonymous credentials after
   login. Create a 160-byte draft. Reject 161-byte creation and edits,
   another owner's submission, an invalid CSRF token and an extra owner
   field. Check the draft and job counts.
2. Withhold the producer's update privilege on the new column. Require
   the failed write to leave no job, item, effect or receipt. Grant that
   single column and race two full-size submissions of the same form, one
   ASCII and one multibyte. Require one
   redirect and one denial. Match the winning edit to its job.
3. Require a pending receipt, no offered update and denials for both a
   stale revision and a repeated action using the current revision. Kill
   the worker while its effect is blocked. Check the same conditions again.
4. Restart a worker and wait for lease recovery. Require one effect and
   one matching receipt, an empty subsequent poll and one visible receipt
   for the owner. Group submitted notes by receipt status so the label never
   takes bytes away from the note. The other user must see neither the body nor its status
   at any stage. Replay the signed-out session on a read and a write.
   Require both to fail and the durable counts to stay unchanged.

This exercise uses development cookies, an HTTP test client and synthetic
records. It does not expose private routes on the PQ listener. Repeat it
with the controlled client and authenticated handoff on approved staging.

## Acknowledged writes after the base backup

The fourth cluster runs the [private submission](../../test/job_scaffold/check_private.py)
with a [physical backup](../../test/job_scaffold/physical_backup.py). It
checks a failure that comparing a dump with its own contents cannot catch.
A valid backup can lose an edit that the owner saw succeed and revive a
session the owner signed out of later.

1. Save a draft with one active session. Stop the app and take a base backup
   on the private socket. Verify it with `pg_verifybackup`.
2. Restart the app, submit the saved form and require HTTP 303. Run the
   worker, observe the receipt and sign out. Keep the migration manifest
   and seven ordered row digests in memory separately from the backup.
   Require the whole interval to fit in one subsequent write-ahead log
   (WAL) segment. Force a segment switch, copy the closed file and compare
   digests before replay.
3. Verify a fresh copy of the base image and start it on its own private
   socket. Only the fixture administrator and migration role can connect.
   The copy still contains the draft and active session. Deny application
   access both against the current checkpoint and against the old row
   digests, which match this copy but leave a stale session.
4. Verify a second copy, add the closed segment to its `pg_wal` directory
   and let PostgreSQL recover before checking the data. Reject a mismatched
   checkpoint even with zero sessions. Allow the account, notes and worker
   roles only after the acknowledged rows and session state agree.
5. Require the worker to find no work, the old cookie and saved POST to
   receive 403 and a fresh owner login to show the accepted edit and one
   receipt. Check the other account cannot see them. After sign-out compare
   the durable rows again.

This test uses only synthetic data on one machine. The copies contain
credentials and session rows and are discarded with the fixture. The
single closed segment omits failures during archival, partial tails and
multi-segment timelines. Independent backup authentication, custody,
retention, continuous WAL collection and measured recovery objectives
remain staging requirements. Never reopen a deployment using these test
authentication rules.

## When confirmation is lost

An HTTP 503 after submitting a private note does not tell the owner
whether PostgreSQL committed the change. Do not resend the POST. Read
the note again with an authorized session. If the current state cannot
be verified, stop and investigate.

The [fifth cluster](../../test/job_scaffold/check_private.py) exercises
both outcomes on the same draft. Each request uses the installed app,
the existing form validation and the transaction that links a note to
its durable job.

1. A deferred test constraint rejects the first update at commit. A
   sequence records exactly one attempt even after rollback. The owner
   still sees an editable draft at revision one. The worker finds no job.
   Only after verifying this state does the test remove the fault and
   submit a different edit from the freshly read form.
2. The [confirmation fixture](../../test/account_commit_gate.py) runs on
   the disposable cluster's private socket. Both app roles use the same
   endpoint. A row lock delays the update until the test can identify the
   waiting producer. After PostgreSQL confirms commit, an independent
   connection checks revision two and the linked job before the fixture
   drops the acknowledgement.
3. Both responses must be generic 503s with no cookie changes, redirect
   or retry hint. After the second response, the owner reads a pending
   receipt without an edit action. A second account sees neither the note
   nor its status.

### Worker crash after the receipt commits

The fifth cluster also covers a second failure window. The worker commits
the effect and receipt together, then settles the job in another transaction.
The confirmation fixture forwards the claim result and holds the next commit
confirmation. Before killing its own worker child, the test checks the linked
effect and receipt through an independent connection. The job must still be
leased on attempt one.

The owner must see one ready receipt even while the lease remains outstanding.
The second account must still see no note or receipt. After lease expiry a
replacement worker must finish on attempt two. The next poll must be empty.
A fixture sequence advances on every attempted effect insert, including
inserts that roll back. Its value must stay at one. The test checks both
accounts again and signs them out.

The drill verifies durable state and the visible HTTP result. It cannot
prove how a deployed client handles lost responses or how an external
service deduplicates work. Repeat the recovery steps on approved staging.

## Changing one submission rule

The sixth cluster runs two builds of the same installed test application.
Both use the same accounts, sessions, PostgreSQL rows and worker. Both
must pass `@verify`. The second build changes one predicate in
[`Rule.actions`](../../test/job_scaffold/private/note_review.ml) and
refreshes the generated policy pin. It requires a revision above one
before a draft can be submitted. This test-only condition distinguishes a
change in policy from a stale form or a change of owner.

1. Set a private draft to the largest signed 64-bit revision. Verify the
   owner can read it and no submit form appears. A direct POST must return
   403 and leave the draft, jobs and receipts unchanged.
2. Create another draft and save its revision-one form on the first build.
   Stop and reap the first listener. The isolated cluster must show zero
   account and owner-note runtime connections before the edited build
   starts. On that build both drafts remain visible without submit buttons.
   Send the saved form with its original session and CSRF token. Require
   403, unchanged rows, zero jobs and an empty worker poll.
3. Advance the second fixture row to the last incrementable revision.
   Only that row offers a form. Accept its submission, reject a replay
   and require one job, effect and receipt. The two final revisions match,
   but only the submitted note has a receipt. Verify the other account
   sees neither the notes nor their status.

The original session and CSRF token remain valid on the edited build.
The unchanged request is denied by the revised rule. This exercises a
single-host restart. Staging must separately confirm that routing and
process supervision cannot bring the retired writer back into service.

## Migration recovery decisions

These decisions cover the four migrations in the restored starter and the
additional migration in the private submission fixture. Verify the actual
versions and checksums in the compiled manifest. A deployment can choose a
later unused job storage version before first applying it.

| Version and definition | Risk on reversal | Recovery for a populated database |
| --- | --- | --- |
| [20261204010000 · create_account_login](../../database/migrations/m20261204010000_create_account_login.ml) | The down migration drops accounts, sessions and quotas. | Keep the authentication schema. Restore only compatible application code. Repair schema drift in a subsequent reviewed migration, then verify grants, sign-in, quotas and revocation. |
| [20261204035959 · add_recipient_session_lock](../../database/migrations/m20261204035959_add_recipient_session_lock.ml) | No down migration. | Retain the nullable `recipient_lock` column and its ledger entry. Stop incompatible session writers. Add a corrective migration if the definition needs to change and recheck concurrent sign-in and logout before resuming. |
| [20261205020000 · create_owner_notes](../../database/migrations/m20261205020000_create_owner_notes.ml) | The down migration drops private notes. | Keep the rows, owner reference and revision. Recheck ownership, competing edits and the other account's denial after repair. |
| [20261205020001 · create_native_jobs](../../bin/app_auth_template.ml) | No down migration. Losing job or receipt history can repeat completed work. | Stop producers. Reconcile pending leases and receipts with a compatible worker. Preserve the registered job versions while work remains. Set `retain_storage = true` in the generated manifest before retiring the last job. Verify the same storage version and checksum remain in the compiled manifest. |
| [20261231020000 · add_note_review](../../test/job_scaffold/private/m20261231020000_add_note_review.ml) | Dropping `review_job_id` loses the link between the accepted edit and its receipt. | Keep the link and disable submissions until each accepted edit is reconciled. Require one matching receipt and no duplicate effect after replay. |

Before a change, save the reviewed manifest and a verified recovery point.
If a migration result is uncertain, stop writes and follow the
[ledger reconciliation procedure](../postgresql.md) on a fresh connection.
Compare the observed prefix, checksums and schema with the saved evidence.
If they disagree, keep the target isolated for review. Never rewrite a
ledger row or edit an applied migration to force a match.

For a forward repair, generate a new migration, review the typed changes,
register it explicitly and build the manifest. Pin the next version and
checksum in a preview on a restored copy. Repeat the affected checks
above, including the [overlap test](../postgresql.md#rolling-release-qualification)
where two application versions must coexist. Obtain separate authorization
for any live change. If recovery requires an earlier snapshot, reconcile
later account revocations and external effects independently before replay.

## Remaining evidence

Run on the candidate Linux host under approved recovery objectives. Rehearse
the actual backup custody and key rotation process, measure data loss and
end-to-end recovery time, test restoration of real deployment grants and
verify cross-account isolation through the qualified ingress. Rehearse
the migration decisions above with the exact deployed manifest. A known completed operation
in this test does not authorize retry of an uncertain commit. For
`commit_unknown`, reconcile current ledger or operation status with
authorized reads before considering a new action.
