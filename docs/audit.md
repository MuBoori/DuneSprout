# Operator audit

The optional `framework-audit` package records privileged operator commands as
an append-only, signed and chained trail in PostgreSQL. This page describes the
library, its store, the audited `framework-demo` write commands, and the
audited write commands of generated applications and the opt-in scheduler
example. This is not a claim of Laravel parity or production readiness.

## Entries and the signed message

`Framework_audit` (pure) builds an entry from typed fields only: an
application name, a version, a compiled command name (`^[a-z][a-z0-9_:-]*$`, at
most 64 bytes), an effect kind (`database_write`, `workspace_write`, and in
message v2 also `database_read` or `external_effect`), an environment, an event and a canonical 32-hex trace. An `Intent` precedes any
effect. An `Outcome` carries `succeeded`, `failed <code>`, `fatal`,
`interrupted <sigint|sigterm>` or `refused <code>` and an exit status of 0–255.
Codes are envelope error codes (`^[a-z_]+$`, at most 64 bytes). There is no
field for argv, environment values, URLs, paths, messages or exception text.

The store adds the position (1–1,048,576), the database time read before
signing (epoch milliseconds), the PostgreSQL login, the key ID and the previous
entry's signature. The signed message v1 is the line `framework.audit.v1`
followed by one `name=value` line per field in fixed order, joined by a single
newline with no trailing newline. Absent values are `-`. The previous
signature is unpadded base64url, or `genesis` at position 1:

```text
framework.audit.v1
position=1
time_ms=1733529600000
application=framework-demo
version=0.1.0~dev
operation=migrate
effect_kind=database_write
environment=production
phase=intent
outcome=-
code=-
exit_status=-
trace=0123456789abcdef0123456789abcdef
login=framework_audit_writer
key_id=audit-v1-vector
previous=genesis
```

`Framework_audit.decode` accepts only the exact bytes `message` produces. It
refuses extra, missing, reordered, renamed or non-canonical fields, embedded
newlines and over-length values. Signatures use the provider's ML-DSA-65 under
the dedicated `framework.audit.v1` purpose. There is no algorithm selector and
no RSA. Signing is randomized. The frozen vector in
`test/audit/audit_v1_vector.txt` uses the documented non-secret seed
`0x00..0x1f`; its messages must stay byte-identical and its committed
signatures must keep verifying.

Message v2 (`framework.audit.v2`, audit store v2) has the same lines plus
`grant` and `grant_key` after `key_id`: the 32-hex grant ID and the operator
key ID of the grant the invocation consumed, or `-` for both. A grant is
attached only with `Framework_audit.granted` from a verified grant. The
frozen v2 vector is `test/audit/audit_v2_vector.txt` (same non-secret seed).
A chain may hold v1 entries followed by v2 entries; a v1 entry after a v2
entry is `version_order`. Every new entry is v2.

Each signature covers the previous entry's signature, so `verify_chain` reports
the first bad position for a modified field, a deleted, inserted or reordered
entry and an entry under another key ID. The time is the database time read
before signing and checked again when the entry is written. It is not the
commit time.

## Store

`Framework_audit_postgres` is a privileged module. Ordinary application code
cannot name it (the policy checker refuses it as a restricted unit).

### Installing the store

The audit store has its own manifest and its own ledger,
`framework_internal.framework_audit_migrations`, separate from the
application's migrations. It is installed once, by `audit:install`, before the
first audited write. Its migrations, in order:

1. The framework migration `create_operator_audit`
   (`database/migrations/m20261207010000_create_operator_audit.ml`) creates
   `fw_audit_entry` and `fw_audit_head`.
2. The installation's own reviewed migration seeds the head with
   `Framework_audit_postgres.provision ~capacity`, 1–1,048,576 entries (the
   demo's `provision_demo_audit` uses 4096). The capacity is fixed afterwards.
3. The framework migration `add_audit_key_pin`
   (`database/migrations/m20261207111020_add_audit_key_pin.ml`) adds the head's
   `key_fingerprint` column. A head past position 0 must carry a pin. The
   writer cannot update it.

The installation compiles this manifest together with the reviewed version and
checksum of each migration (`App_migrations.operator_audit` and
`operator_audit_pins` in the demo). `Migrator.Audit_store.install` refuses a
compiled manifest that differs from its pins (`audit_store_pin_mismatch`)
before it connects. Under the migration lock and in one transaction it then
does the following:

- It refuses an existing audit ledger or audit table (`audit_store_exists`).
- It creates the ledger, applies the migrations and records each by version
  and checksum.
- It applies exactly the grants of
  [`config/postgresql/audit-grants.sql`](../config/postgresql/audit-grants.sql)
  (`Postgres.Audit_adapter.grant_store`).
- It sets the head's key pin, the operator key pin, the installation and its
  environment (`Framework_audit_postgres.seal`, see [Audit store
  v2](#audit-store-v2)).

Any failure rolls the whole installation back. Applying these migrations
through the application's `migrate` is not a supported path. Neither is
applying them under a development or test environment against a production
database.

Before installing, create two dedicated login roles, `framework_audit_writer`
and `framework_audit_reader`, that are members of no role, with `CONNECT` on
the database.

The key pin is the lowercase SHA-384 (96 hex digits) of the bytes
`framework.audit.v1.key\0` followed by the raw ML-DSA-65 public key
(`Framework_audit.key_pin`). It is a fingerprint for pinning, not a signature.
`append` takes a pinned signer (`Framework_audit.pinned_signer`): the public
key derived with the private key from the seed, plus its pin. It verifies each
new signature with that public key before writing. An unpinned signer, an
unset head pin, or a pin that differs from the signer's is `Key_mismatch`. That
check runs first on the short read and again under the head lock, before
anything is written. A seed that passes every custody check but belongs to
another key therefore writes nothing. Without the pin, its entries would be
appended and could never verify.

The writer can insert entries and update only `position`, `last_signature` and
`last_time_ms` of the single head row. It cannot read, change or delete
entries, truncate, run DDL or touch another table. The reader has `SELECT` on
both tables. Each store transaction first checks that its login is the
expected one and holds exactly these privileges. The operation is refused
with `Unsafe_role` if the login has any of the following:

- an extra table or column privilege on the audit tables, or any grant option;
- any privilege on a table, view or sequence in another schema outside
  `pg_catalog`, `information_schema`, `pg_toast*` and `pg_temp_*`;
- membership in any role, including predefined roles such as
  `pg_execute_server_program`;
- `EXECUTE` on a `SECURITY DEFINER` function outside `pg_catalog` and
  `information_schema`;
- `CREATE` on, or ownership of, any schema outside `pg_catalog`,
  `information_schema` and the `pg_toast*` and `pg_temp_*` schemas.
  Ownership is checked on its own because an owner that revoked its own
  `CREATE` can grant it back;
- ownership of a large object, any large-object privilege granted to the
  login or to `PUBLIC`, or `lo_compat_privileges` set to `on`;
- `USAGE` on a foreign-data wrapper or a foreign server.

Privileges the login holds in other databases of the same cluster are not
checked. PostgreSQL also lets any login create new large objects; no grant
controls that.

This list is partial: it names only the audit-specific refusals. Before it,
the generic runtime role check that every framework login passes refuses a
session whose `SESSION_USER` differs from `CURRENT_USER`, superuser,
`CREATEDB`, `CREATEROLE`, `REPLICATION` and `BYPASSRLS`, `CREATE` on the
`public` schema or the database, `USAGE` or `CREATE` on the
`framework_internal` schema, and ownership of a relation in `public`. The
store's own check repeats the role-attribute and database `CREATE` terms and
also requires the login to be able to log in, so they hold when the writer
role is checked by name from a migration transaction (the repair below),
where the runtime role check does not apply.

The check also refuses a login that can read a relation through a `PUBLIC`
grant. Some extensions grant `SELECT` to `PUBLIC` on their own objects in a
non-system schema, for example `pg_stat_statements` views and the PostGIS
`spatial_ref_sys` table. In a database with such an extension both audit
logins are refused. This is a deployment constraint: install such extensions
in another database, or revoke the `PUBLIC` grant. The check is not loosened
for them.

The privilege functions count only privileges the login inherits. A
`NOINHERIT` login, or on PostgreSQL 16 and later a membership granted
`WITH INHERIT FALSE`, can still reach a member role's privileges with
`SET ROLE`. The store therefore refuses every membership rather than relying
on inheritance. The `INHERIT FALSE` form exists only on PostgreSQL 16 and
later; the owned-cluster test exercises it there and skips it, with a note, on
older servers. The `NOINHERIT`, predefined-role, other-schema and
`SECURITY DEFINER` cases run on every version. A function that the
installation needs and that runs as its owner must not be executable by
`PUBLIC` or by the audit logins. The bindings `writer_binding`
(`FRAMEWORK_AUDIT_WRITER_DATABASE_URL`) and `reader_binding`
(`FRAMEWORK_AUDIT_READER_DATABASE_URL`) require a private local Unix socket.
Database TCP still fails closed.

`append writer signer draft` reads the head, its pin, the database time and
the login in a short transaction. It signs outside the checkout, then locks the
head in a second transaction. There it rechecks the pin, the login, the
expected position and previous signature, and that the signed time is at least the head's last time
and not later than the database time. It updates the head by compare-and-set
and inserts the entry. A conflict rereads and re-signs, with at most three
attempts in all, then returns `Busy`. `Full` adds no row. `Commit_unknown` is
returned once and never retried. Reconcile it by reading the entry at that
position or with `verify`. A definite failure such as `Busy`, `Full` or
`Unavailable` committed nothing.

`read reader ~after` returns at most 256 entries after a position, together
with the head, from one repeatable-read snapshot. `verify` walks the chain page
by page. Each page's transaction ends before its signatures are checked. Each
entry must name the writer login (`wrong_login`), and signed times must not
decrease along the chain (`time_order`). It also checks that the head's
position, last signature and last time match the last verified entry
(`head_mismatch`), and it refuses an entry after the head in the same
snapshot.

## Audit store v2

Audit store v2 is the framework migration `add_operator_grants`
(`database/migrations/m20261208120000_add_operator_grants.ml`), pinned as the
fourth audit-store migration in the demo, generated starters
(`database/audit/`) and `framework-scheduler`. It is irreversible. It adds:

- to `fw_audit_head`: `installation` (the 32-hex trace of the position-1
  installation entry), `installation_environment` and
  `operator_key_fingerprint` (`Framework_grant.key_pin` of the operator public
  key). All three are set together or none is (a v1 store until
  `audit:upgrade`). The writer has no `UPDATE` on them.
- to `fw_audit_entry`: `message_version` (existing rows are 1), `grant` and
  `grant_key`, both set or both absent, and absent in a v1 entry; and the four
  v2 effect kinds.
- `fw_operator_grant_use (grant, ordinal 1–1440, position)`: one row per
  consumed grant use, unique on `(grant, ordinal)` and on `position`, with a
  foreign key to the entry. The writer has `INSERT` and `SELECT ("grant",
  position)` only, and on the entry table `INSERT` and
  `SELECT (position, phase, trace, message_version, "grant")` only; the
  reader has `SELECT`. Neither can update or delete a use. A store installed
  or upgraded by a binary before the entry `grant` column privilege was
  added lacks it, and its writer is refused at checkout (`Unsafe_role`, so
  audited commands fail closed) until `audit:upgrade --force` repairs it
  (below) or the operator applies the reviewed
  `config/postgresql/audit-grants.sql` again as the table owner.

The exact-privilege check covers the new table and columns. A store that has
the entry table but not the use table is a v1 store: every append on it is
`Grant_unavailable` before any other check, so a new binary writes nothing to
it. It can still be read and verified. While the head entry of an upgraded
store is still v1 (its `audit:upgrade` entry is not recorded), every append
other than that entry is also `Grant_unavailable`.

An append checks, on the short read and again under the head lock, that the
head carries its operator pin and installation, that the draft's environment
is the installation environment (`Grant_mismatch` otherwise) and, past
position 0, that position 1's trace is the installation. With a grant
(`consume`: its uses, window, operator key pin and installation) it also
checks that the grant was verified with the pinned operator key
(`Grant_unavailable`), names this installation (a bootstrap grant only at
position 0; `Grant_mismatch`), that database time is inside its window
(`Grant_expired`) and counts its recorded uses under the head lock
(`Grant_exhausted`). The entry and its use row are inserted in the same
transaction, so a use is recorded exactly when its entry commits; two racing
consumers of a single-use grant produce one entry and one use row. Under
`Commit_unknown` both are visible or both are absent; nothing is retried.

The outcome of a granted invocation carries the same grant without
consuming another use (`Carry`): under the head lock the store requires a
use row of that grant whose position holds an `intent` of the same trace
that records the same grant in its own signed `grant` column, and that no
later outcome of that trace already carries it (one outcome per granted
intent). It inserts no use row (`Grant_mismatch` otherwise, also for a
`Carry` on an intent). A use row that a holder of the writer credential
inserts by itself, without its entry, is a residual: it can exhaust a grant
early (the locked recount refuses it), and it cannot make an outcome carry a
grant its intent did not record. `audit:verify` cross-checks the unsigned
use rows with the signed entries: every granted intent has exactly one use
row with its grant at its position, every use row is at an entry that
consumed that grant (a granted intent, or an outcome without an intent of
its trace, such as the installation and upgrade entries), ordinals count 1,
2, ... per grant in position order, and every outcome carries the grant of
the newest intent of its trace (or none), with at most one outcome per
granted intent and no use row of its own. Any difference is
`audit_grant_use_mismatch` (`audit-output-v4`), so a forged use row is
detected even though no signature covers it.

### `audit:install` and `audit:upgrade`

`audit:install --force` in production now requires `--grant FILE`, a
bootstrap grant: class `migration`, operation `audit:install`,
`installation=-`, the invocation's exact arguments, signed by the operator
key in `FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE` (`grant_required`, `grant_invalid`,
`grant_mismatch`, `grant_expired` otherwise, all before any effect). The
operator public key is required in every environment because the install
pins it, and an operator key equal to the audit key is
`operator_key_reused`. The installing transaction first checks database time
(`clock_timestamp()`) against the grant's window (`grant_expired`, and the
whole install rolls back), then records both pins, the installation (this
invocation's trace) and its environment; the position-1 installation entry
is appended next, with the bootstrap grant's use in the same transaction. In development and test no grant is needed, and `--grant`
is `grant_invalid`.

`audit:upgrade --force --grant FILE` upgrades a v1 store. The grant is a
`migration` grant for `audit:upgrade` naming the existing installation (the
trace of the v1 position-1 entry); the store must exist
(`audit_store_missing`) and its chain must verify. A wrong installation is
`grant_mismatch` with no effect, and so is a wrong environment in production
(`audit_unavailable` in development and test). The pending pinned
migrations must be exactly `add_operator_grants` (`audit_store_unsupported`)
and the head must pin the configured audit key (`audit_upgrade_failed`).
Under the migration lock and in one transaction, which first checks
database time against the grant's window (`grant_expired`, no effect), it
applies that migration, the fixed grants and the head's installation,
environment and operator pin; then it appends a signed v2 `audit:upgrade`
outcome entry with the grant's use. If the entry append fails after the
upgrade commits, the result is `audit_upgrade_incomplete` ("may not have
been recorded" when the commit acknowledgement is lost). Until the entry is
recorded the store admits no other entry and no production read. A rerun
with a fresh grant appends only that entry (`status: "resumed"`, the
migrations of the latest batch); once it is recorded a rerun is
`audit_store_current`.

On a current store (nothing pending, upgrade entry recorded) whose writer
login fails the exact privilege check, for example one installed or
upgraded before the writer needed `SELECT ("grant")` on the entry table,
`audit:upgrade --force` with the same kind of `migration` grant repairs it
instead, as an ordinary granted write (spec Decision 10, steps 9–10). First
it appends a signed v2 `audit:upgrade` intent that consumes the grant's use,
on a writer transaction that requires only that the writer hold nothing
beyond the exact privilege set. The only privileges the writer may lack for
a repair are `SELECT (phase, trace, "grant")` on `fw_audit_entry` and
`SELECT (position)` on `fw_operator_grant_use`. The intent's own statements
need every other writer privilege: `INSERT` and `SELECT (position,
message_version)` on `fw_audit_entry`, `SELECT` and `UPDATE (position,
last_signature, last_time_ms)` on `fw_audit_head`, and `INSERT` and
`SELECT ("grant")` on `fw_operator_grant_use`. Any of those missing is
`audit_unavailable`, and a writer without `USAGE` on `public` is
`unsafe_database_role`, each with nothing consumed; that store needs the
writer grants of `audit-grants.sql` applied again by hand on the migration
login. Database time
outside the grant's window is `grant_expired`, a spent grant
`grant_exhausted`, a writer with an excess privilege `unsafe_database_role`,
each with no effect, nothing consumed and no privilege changed. Only then,
under the migration lock in one transaction that checks that the head
already pins the configured audit and operator keys and the installation
(`audit_upgrade_failed` otherwise) and that the writer role still holds
nothing beyond the exact set before and after (`unsafe_database_role`, rolled
back), it applies the fixed grants of `audit-grants.sql` again on the
migration login. Then it appends the `audit:upgrade` outcome carrying the
grant (`status: "repaired"`, listing the recorded store migrations, none of
them applied). Grants are only added, never revoked. Applied grants are
always preceded by their recorded intent: if the grants fail, the intent
stays without an outcome and the store stays closed (the writer still fails
the exact check), so a rerun with a fresh grant repairs it; if the outcome
append fails after the grants commit the result is `audit_upgrade_incomplete`
("may not have been recorded" on a lost acknowledgement), the store admits
work again and a rerun is `audit_store_current`, with the repair recorded by
its intent. `repaired` is part of the unpublished `audit-output-v4`.

`audit:verify` then verifies the whole v1-then-v2 chain and prints
`installation`. On a v2 head it also checks that the head's installation,
environment and operator pin are set together and that the installation and
environment equal the trace and environment of the position-1 install entry
(`audit_installation_mismatch` otherwise). The operator pin is only
checked for presence and form; no entry signs it. Output is
`audit-output-v4` (v3 plus `audit_grant_use_mismatch`); the notes commands
publish `notes-output-v3` with `grant_unavailable` and `grant_mismatch`, and
`framework-scheduler` publishes `schedule-operator-output-v4`, which serves
`audit-output-v4` (v3 stays served and frozen).

In production, the gate maps a v1 store (or a head without its operator pin)
to `grant_unavailable` and an environment that differs from the installation
environment to `grant_mismatch`, both with no effect. In development and test
both are `audit_unavailable`. The read gate refuses production reads and
`--pretend` previews on such a store with `grant_unavailable` before any
effect (`audit_unavailable` in development and test when an audit setting is
present), using the `db-*-v3` and `ops-status-output-v2` contracts;
`audit:verify` is exempt. In production the read gate
(`Framework_audit_command.gate_read`) also refuses a read with
`grant_unavailable` before any effect when the writer binding is missing or
invalid or the store cannot be checked; in development and test the read
still runs then. Generated applications and `framework-scheduler` now call it
only for development and test reads.

`framework-demo` enforces operator grants on every production database
command ([grants.md](grants.md#the-demo-production-gate)): without
`--grant` it is `grant_required`, and a granted read, preview, write or
migration records its intent and outcome with the grant
(`Framework_audit_command.granted`; `database_read` for reads). A granted
command without a configured audit store is `audit_unavailable`, as a
granted write is. `audit:verify` in production needs a `read` grant bound
to the head's installation and appends nothing; on a store without an
installation it stays exempt (Amendment 2). Without `--grant` it reads the
head on the reader login before deciding `grant_required`, so that read
happens even when the command is then refused. Generated applications and
`framework-scheduler` enforce the same grants on every production database
command ([grants.md](grants.md#generated-applications-and-the-scheduler)).
The agent-dev-03 acceptance evidence and remaining gaps are in the
[verification record](verification/agent-dev-03-2026-12-09.md).

## Audited demo commands

Every `framework-demo` command declared `database_write` is registered through
`Cli_command.make_write`, except `audit:install` (below), and the demo command
group refuses a write command registered any other way. `make_write` takes a
fixed selector (`Forced`, `Previewed`, `Local_only`, `Migration` or
`Migration_previewed`), not a scope: the registry owns each write's `--force`
and `--pretend`, builds the audit scope from them and `FRAMEWORK_ENV`, and
passes the same parsed values to the body. `Cli_command` exports no scope or
environment to build one from booleans, and `framework-scheduler` uses the
same registry.

Every command declared `database_read` is registered through
`Cli_command.make_read` (selector `Plain_read`, or `Local_read` for the queue
and event reads) as a thunk behind the same gate, so nothing of a read's
effect runs while Cmdliner parses it. A gated group refuses a
`database_read` or `database_write` command registered any other way with
`invalid_command_registry` (exit 2); `framework-scheduler` and the generated
starters share this rule (`Framework_audit_command.ungated_effect_permitted`).
That shared rule admits `listener` among the ungated effects, so on its own
it would let a listener be registered through the plain `command`
constructor. The shipped executables rely on it only where the registry
already refuses an unregistered listener: a group built with `~granted` (the
demo and the scheduler) refuses a `listener` command not built by
`Cli_command.make_listener`, and generated starters refuse a `listener`
effect registered with `command` (a listener must come from
`Registry.listener`), so the listener's production refusal is always the
registry's. A group built with the older `~gate` alone does not add that
check; no shipped executable registers a listener in one.
The type admits a thunk but cannot prove that building it has no effect:
Cmdliner evaluates the term that builds the thunk while it parses, so a
staged term such as `Term.(const (fun json -> let r = list json in fun () -> r) $ json)`
runs `list` before any gate. Building the thunk must have no effect; this is
reviewed source, not a type-level guarantee.
The gate receives a read, and a `--pretend` dry run, as a read-class
invocation, which it runs unaudited unless the audit store does not admit
work yet (Audit store v2, above) or, in production, the store cannot be
checked. No operator grant is checked yet.

Whether one invocation is audited is decided from its parsed arguments and
`FRAMEWORK_ENV` before any effect:

- A production mutation that may proceed is audited: `migrate --force`,
  `migrate:rollback --force`, `migrate:bootstrap --force`,
  `migrate:index --force`, `migrate:index-recover --force` and the forced
  `notes:create`, `notes:update` and `notes:delete`. An unset
  `FRAMEWORK_ENV` is production.
- In development and test every mutation of these commands, and the queue and
  event writes (`queue:submit`, `queue:work`, `queue:prune`, `queue:retry`,
  `queue:forget-retry`, `event:publish`), is audited when the audit is
  configured. Production refuses the queue and event writes and reads
  (`queue:status`, `queue:failed`, `queue:retry-status`, `event:status`)
  with `production_guard`: they are registered with the `Local_only` and
  `Local_read` selectors, so the registry refuses them before the body runs,
  unaudited, with the same envelope and message as the body's own guard. An
  invalid `FRAMEWORK_ENV` is refused there too, with the body's
  `invalid_environment` envelope ("Invalid framework environment", exit 2).
- Not audited: dry runs (`--pretend`), a production write refused without
  `--force` (`production_guard`), reads, offline commands and the `make:*`
  generators. An invalid `FRAMEWORK_ENV` is refused with
  `invalid_environment` before any effect.

An audited invocation appends an `intent` entry before the command body runs.
If that fails, the command prints `audit_unavailable` ("Operator audit
unavailable; the command was not run", exit 4) and has no effect. In
production this applies whether the audit is unconfigured, full, its writer
login unusable or the seed file unreadable. In development and test the audit
is used once any of `FRAMEWORK_AUDIT_WRITER_DATABASE_URL` or
`FRAMEWORK_AUDIT_KEY_FILE` is set, and then fails closed the same way; with
neither set, development and test write no entries and run.

After the body, the outcome entry records one of these:

- `succeeded` for exit 0;
- `interrupted` with `sigint` or `sigterm` when the body itself returns 130 or
  143;
- `fatal` (exit 125) for an escaped exception, which is then re-raised to the
  fatal boundary;
- otherwise `failed` with the command's last envelope error code (for example
  `invalid_id`), never its message.

`interrupted` is recorded only for a body that installs its own signal handlers
and returns 130 or 143, as `queue:work` and the test fixture do. `migrate`,
the other migration commands, the `notes:*` writes, `outbound:check` and
`process:check` install no handlers. A
SIGINT or SIGTERM during them ends the process with the default disposition,
so the `intent` stays without an outcome, and
[`ops:status`](postgresql.md#operator-status) counts it as unresolved. A granted
production `ops:status` counts its own intent too (its snapshot runs after the
intent), so `unresolved_intents` of 1 in its own output is normal; alert on
values above the number of runs in flight. An interrupted `outbound:check`
keeps its grant use consumed, may have sent a request and can leave its
private helper snapshot in the work directory
([outbound commands](discovery.md#outbound-commands)). An interrupted
`process:check` keeps its use consumed too, and a program may have run
([process commands](discovery.md#process-commands)). If the outcome append fails, or raises any unexpected
exception, stderr gets `audit_incomplete: Audit outcome not recorded`. The
command keeps its own exit status, or its original exception, and the `intent`
stays without an outcome. Every exception that the console classifier
(`Framework_console_eio.is_shutdown`) treats as shutdown or fatal is re-raised
after the diagnostic: `Sys.Break`, cancellation, `Out_of_memory` and
`Stack_overflow`, also inside `Eio.Exn.Multiple` or `Fun.Finally_raised`. A `commit_unknown` append
is never retried. Every entry of one invocation carries the same trace, the
invocation reference that a fatal diagnostic prints. The demo uses the fixed
key ID `framework-audit-1` and the application name and version of the linked
executable.

Settings:

| Setting | Use |
| --- | --- |
| `FRAMEWORK_AUDIT_WRITER_DATABASE_URL` | Private-socket URL of the `framework_audit_writer` login, for appends. |
| `FRAMEWORK_AUDIT_KEY_FILE` | Canonical absolute path of the 32-byte signing seed: mode 0600, owned by the operator, one link, in an owned directory with no group or world bits, reached without symbolic links. |
| `FRAMEWORK_AUDIT_READER_DATABASE_URL` | Private-socket URL of the `framework_audit_reader` login, for `audit:verify`. |
| `FRAMEWORK_AUDIT_PUBLIC_KEY_FILE` | The public key text printed by `audit:key-init` (unpadded base64url, optionally one trailing newline, at most 8192 bytes) in a regular file with one link, owned by the operator and not writable by group or others, in a directory owned by the operator or root and not writable by group or others, reached without symbolic links. The file is read through the inode that was checked. |
| `FRAMEWORK_MIGRATION_DATABASE_URL` | The migration owner's private-socket URL, for `audit:install`. |

`audit:key-init --json` (`workspace_write`) exclusively creates the seed file
named by `FRAMEWORK_AUDIT_KEY_FILE` with mode 0600. It refuses a relative or
non-canonical path, a directory that is a symbolic link or has group or world
bits, and an existing file or link at the path (`audit_key_exists`). It prints
only the status, the key ID and the public key; save the public key in the
file named by `FRAMEWORK_AUDIT_PUBLIC_KEY_FILE`. `audit:verify --json
[--expect-head N]` (`database_read`, no `--force`) verifies the whole chain
with the reader login. It reports the verified count and the head, or fails
with a nonzero exit and `audit_<reason>` (for example `audit_bad_signature`,
message `Audit chain invalid at position P`) or `audit_truncated` when the head
is below the operator-retained `N`. All three audit commands use the
[audit output schema v2](audit-output-v2.schema.json), which adds
`audit_install_missing` and the resumed installation. Version 1
([audit-output-v1](audit-output-v1.schema.json)) stays published unchanged for
older binaries.

`audit:install --force --json` (`database_write`) installs the
[store](#installing-the-store) once. It is the one database write that is not
audited, because the audit cannot record anything before its store exists. A
fresh or existing production database is set up in this order:

1. Create the two audit logins and the seed with `audit:key-init`.
2. Run `audit:install --force`.
3. Run `migrate --force`, which is now audited. Before the install, a
   production `migrate --force` is refused with `audit_unavailable`.

The same order upgrades an existing database that already has the application
schema: the application ledger is not touched, and the audit store has its own
ledger. The command takes the migration URL, both audit URLs and the seed
file, and does the following:

- It requires `--force` in production (`production_guard`) and refuses an
  invalid `FRAMEWORK_ENV`.
- It refuses missing or invalid settings, audit URLs that name another
  database than the migration URL, and an unusable seed
  (`invalid_configuration`).
- Before anything is written, it applies the existing unsafe-role checks to
  the writer and reader logins (`unsafe_database_role`). These are the generic
  runtime role check when each login connects, then the audit identity,
  membership, function and schema checks, and no privilege on any other
  relation.
- It refuses an installed store (`audit_store_exists`), even when the
  command uses another key.
- It refuses a compiled manifest that differs from its pins
  (`audit_store_pin_mismatch`).

It then runs the single installing transaction (migrations, ledger, grants and
the pin of the seed's public key). After that commit, it checks the reader's
exact privileges and, as its first act on the store, appends a signed install
entry with the writer. That entry is position 1: operation `audit:install`,
phase `outcome`, `succeeded`, exit 0, the invocation trace and the pinned key.
There is no intent entry, because nothing could record one before the store
existed. The install entry, together with the audit-store ledger rows and the
head pin, is the evidence that the command leaves. It prints the status, the
key pin, the installed migrations and the head.

Position 1 is reserved for the install entry. `append` refuses any other
draft while the head is at position 0 (`Not_installed`) and refuses a draft
named `audit:install` past position 0 (`Already_installed`); both write
nothing. An audited write is therefore refused with `audit_unavailable`
until the install entry exists, including one that runs between the
installing commit and the install entry. `audit:verify` fails with
`audit_install_missing` when a correctly signed position 1 is not the install
entry, and also when the store exists with its head still at position 0 (an
incomplete installation), so an incomplete store never verifies as an empty
valid chain.

If the reader check or the install entry fails after the commit, the command
reports `audit_install_incomplete` (exit 4). The store, its grants and its pin
then exist with the head at position 0, and audited writes stay refused. Rerun
`audit:install --force` to resume: when every pinned audit-store migration is
recorded in the audit ledger and the head is still at position 0, it applies
nothing and appends only the install entry, with the key pinned in the head.
It then prints `status: resumed`, the recorded migrations and the head. A
rerun with another key, or against a store past position 0, is refused with
`audit_store_exists` and writes nothing. If a resume completes the store
while the first installation is still running, so that the first
installation's own install entry is refused as `Already_installed`, the first
command verifies the whole chain with its key. When the chain verifies (its
position 1 is the signed install entry under the pinned key), it reports
`status: installed`, because its own transaction installed the store; the
head it prints is the verified head. Otherwise it reports
`audit_install_incomplete`. This interleaving has no deterministic test: the
command has no hook between its installing commit and its install entry, and
none was added for testing. A `commit_unknown` from the
installing transaction is reported once and is never retried. Reconcile it
with `audit:verify` and the audit-store ledger before any further action.

`migrate:bootstrap` is unusable in production. Before `audit:install` it is
an audited write and is refused with `audit_unavailable`. After it, the audit
store's tables and ledger are in the target, and the bootstrap emptiness check
refuses it with `snapshot_target_not_empty`. The emptiness check is not
loosened for the audit store. Production installations apply their schema
with `migrate --force`. Development and test without audit configuration can
still bootstrap an empty database.

## Generated applications and the scheduler example

The gate, the fatal boundary, seed custody and `audit:install` are the
privileged `framework-audit.command` library (`Framework_audit_command`),
shared by the demo, every generated application and `framework-scheduler`.
Ordinary code is refused by policy (`restricted-module`).

A generated application registers every `database_write` command through its
`write` builder: `notes:add`, `notes:update`, `notes:delete`, `migrate`,
`migrate:rollback`, `migrate:bootstrap`, the online index writes when
selected, and the local-only `account:setup`, `registration:deliver-once` and
`recovery:deliver-once` of the authenticated starters. Each body runs after
Cmdliner parses its arguments, so a usage error (exit 124) comes first. The
registry type is private: only `command` (never gated), `listener`, `read`
and `write` (always gated) and the fixed audit store entries construct it, so a record literal
or a `with gated = true` copy in application code does not compile. This is
a type-level check on ordinary code, not a boundary against the reviewed
bootstrap itself: `bootstrap/main.ml` is privileged source that the policy
does not restrict, and an `Obj.magic` cast or a shadowing `command` type
defined there can still register an ungated write as gated. Review that file
as privileged source. The audit scope is not a value that application code
can name. `write` takes a plain selector: `` `Forced `` (a mutation,
production permitted by `--force` and a `write` grant), `` `Migration `` (a
migration, production permitted by `--force` and a `migration` grant),
`` `Migration_previewed `` (a migration unless `--pretend`, which is a preview
needing a `read` grant in production) and, in the authenticated starters,
`` `Local refusal ``. The registry owns the `--force`, `--pretend` and
`--grant` arguments, builds the scope and the grant class inside `write` from
the selector, those terms and `FRAMEWORK_ENV`, and passes the same parsed
`force` and `pretend` to the body. `command` takes no `--pretend` variant.
A constant term such as `Term.const (false, false)` does not compile, and
neither does a scope evaluated with `Cmd.eval_value` over a chosen argv and
passed to `write` as `Term.const` (logging-03 residual L1, closed): no scope
term exists to evaluate. A starter's selector type lists only the selectors
its own writes use: the notes writes use `` `Forced `` (public starters only),
the migration commands `` `Migration_previewed ``, the online index writes
`` `Migration `` and `` `Migration_previewed ``, and only the authenticated
starters have `` `Local ``. A `` `Local `` selector
adds no flag and refuses production in the registry, before the body runs and
unaudited, by printing its refusal line on stderr with exit 2, with or
without a grant; copied onto
another write it cannot run that write in production. Which selector a write
uses is reviewed source, and the body must honour the `force` and `pretend`
it receives: a body under `` `Forced `` that ignores the production guard, or
one under `` `Migration_previewed `` that writes during `--pretend`, runs
where its scope says no write happens (in production a `--pretend` preview
is admitted with a `read` grant). The selector check, like the private
registry type, binds ordinary code only: `bootstrap/main.ml` stays
privileged, unrestricted source. Every `database_read` command is
registered with `read`, which takes only a `(unit -> int) Term.t` thunk and
runs it after parsing through the registry's read gate; an already
evaluated read term does not compile. The term that builds the thunk is
still evaluated during parsing, so it must have no effect (reviewed
source): a staged term that runs the read before returning its thunk is
not detected. At startup the executable refuses with
`invalid_command_registry` (exit 2, "Ungated database command") a command
that is not gated and whose declared effect is anything other than
`offline_read` or `workspace_write` (so `database_read`, `database_write`,
`database_write_*` and a `listener` registered with `command` instead of
`listener`). A `--pretend` dry run is a
read-class invocation. The declared effect kind is reviewed source and is
not checked at run time: a write registered with `command` and declared
`offline_read` runs ungated.
`audit:install` is the one unaudited write.

Every `read`, `write` and `listener` first resolves `FRAMEWORK_ENV`. An
invalid value is refused before any other validation and any effect, with or
without a grant: the JSON commands report `invalid_environment` (exit 2), and
the text-only `account:setup`, `*:deliver-once` and `serve` print `Invalid
configuration setting FRAMEWORK_ENV.` on stderr and exit 2. The gate then
follows the demo's (spec Decision 10, [operator grants](grants.md)): a
`--grant` in development or test is `grant_invalid`; in production a read, a
`--pretend` preview or a mutation that `--force` lets proceed needs a
verified grant of its class, bound to its exact argv and the installation,
consumed with its audit intent (`grant_required` and the other grant codes
otherwise, with no effect); a production write without `--force` runs its
body's `production_guard` and does not read the grant. Development and test
without `FRAMEWORK_AUDIT_WRITER_DATABASE_URL` and `FRAMEWORK_AUDIT_KEY_FILE`
run unaudited, and any one of them makes the audit mandatory for a mutation.
Guarded refusals and generators are not audited; production reads and
previews record `database_read` entries. `serve` is registered with
`listener` and stays refused in production with or without a grant
(`Production listener disabled.`, exit 3). The local-only
commands are registered with a `` `Local `` selector that refuses production,
unaudited and with no effect (`Invalid local account setup input`, `Invalid
local registration configuration.` or `Invalid local recovery
configuration.`, exit 2); their bodies refuse production again. They are
audited only in development and test.

The generated application adds `audit:key-init` (`workspace_write`),
`audit:verify` (`database_read`, with the demo's read grant rule),
`audit:install` and `audit:upgrade` (`database_write`), lists them in
`inspect --json` with those effects, and embeds `audit-output-v2` through
`audit-output-v4`, `notes-output-v1` through `notes-output-v4` and
`db-*-v1` through `db-*-v4` (v4 adds the grant codes). The audit store has its own pinned manifest in
`database/audit/` (library `app_audit_store`), separate from `App_migrations`
and from the application ledger: `create_operator_audit`,
`provision_operator_audit` (a fixed capacity of 65,536 entries, about 32,000
audited invocations) and `add_audit_key_pin`. `audit:install --force` refuses
a compiled manifest that differs from its pins. `config/audit-grants.sql` is
the reviewed grant file. The fatal line carries the invocation reference, as
in the demo.

`framework-scheduler` gates `schedule:run`, `migrate`, `queue:work-once` and
`schedule:status` the same way (with the demo's registry and granted gate),
adds the audit commands, installs the same pinned store
and ships `audit-grants.sql` beside `grants.sql`. `schedule:run` and
`queue:work-once` are registered unattended: a `write` grant issued with
`grant:issue --unattended` admits up to 1440 runs within 24 hours (one cron
day at one run per minute), and the 1441st is `grant_exhausted`. Each run
appends under the audit head lock with a bounded compare-and-set retry
(three attempts): concurrent workers on one store may see
`audit_unavailable` (exit 4) when a run loses all three, with no use
consumed and nothing run, so retrying it is safe. `schedule:run` refuses an
invalid `FRAMEWORK_ENV` with `invalid_environment` before it resolves the
schedule, so an unknown schedule or a stale `--expect-checksum` does not mask
it. Its output contract is
`schedule-operator-output-v4` (the operator grant codes; v2 added
`audit_unavailable`, the audit commands in `inspect` and `manifest_version`
2, v3 `audit:upgrade`). The executable still serves v1 through v3 and
installs every document.

Install a generated application's store as in [Installing the
store](#installing-the-store), with the migration login in
`FRAMEWORK_MIGRATION_DATABASE_URL` (the scheduler uses
`FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL`).

## Limitations

- Whoever controls the signing seed on the operator host can forge entries.
  The chain is evidence against later database or backup tampering, not
  against a compromised operator host. Key custody (a 0600 seed file in this
  milestone), rotation and external anchoring of the head remain open.
- The seed's owner and mode checks mean something only on a filesystem that
  enforces ownership. Keep audit and operator seeds on such a filesystem,
  never on a removable or ownership-disabled volume (macOS "Ignore ownership
  on this volume", `noowners`, FAT/exFAT), where every file reports the
  invoking user as owner and the checks pass while any local user can read or
  replace the seed. Detecting this needs a `statfs` native binding that does
  not exist yet (a recorded residual).
- A table owner can delete the newest entries and rewrite the head to match.
  `verify` detects this only against an operator-retained head position
  (`audit:verify --expect-head N`).
- The database enforces length bounds, closed labels and numeric ranges. It
  does not check the formats of the identifier, trace, key and signature
  columns. The codec checks them on append and on verification, so a
  malformed row is reported as `malformed` at its position.
- One active key ID per installation. Each entry stores its key ID, and
  `verify` reports an entry under another key as `wrong_key`.
- Under concurrent appends a caller can receive `Busy`, a definite
  non-commit, and may append again.
- The checkout check is a hygiene guard against accidental or excess
  grants. It is not containment: it runs once per transaction against the
  catalog, and a role that can change grants (the owner or a superuser) can
  change them again between checks.
- Triggers, rules and row-level security policies that the table owner
  installs on the audit tables run with the owner's trust, not the login's.
  This includes a `SECURITY DEFINER` trigger function whose `EXECUTE` was
  revoked from `PUBLIC`, which the function check above does not see. The
  store does not inspect them. Review the audit tables' triggers, rules and
  policies as part of the owner's migrations.
- The audit logins keep the default `PUBLIC` `TEMP` privilege on the
  database, so a session can create its own objects in its `pg_temp_*`
  schema. Those schemas are exempt from the check. Such objects are private
  to the session and disappear with it. Revoke `TEMP` from `PUBLIC` on the
  database if the installation does not need it.
- The audit store is installed once. `audit:upgrade` applies only the
  pinned v2 migration to a v1 store. Changing its capacity or either pinned
  key (rotation) has no command yet.
- A grant's use is recorded with the entry that consumed it. An install or
  upgrade whose entry append fails after the store commit leaves the grant
  unused but the store installed or upgraded (`audit_install_incomplete`,
  `audit_upgrade_incomplete`); an upgrade is then resumed with a fresh
  grant.
- `migrate:bootstrap` cannot run in production: it is refused with
  `audit_unavailable` before the store is installed and with
  `snapshot_target_not_empty` after it. Use `audit:install --force` and then
  `migrate --force`.
- Privileges in other databases of the cluster are not checked, and new
  large objects need no grant.
- Archival, export and non-socket deployment remain open.
