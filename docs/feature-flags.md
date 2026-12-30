# Scoped feature flags

Use the optional `framework-flags` package for presentation or application behavior
selected by an explicit global, tenant or tenant-user scope. Authenticate the
request and authorize the intended data and action independently. Derive the
scope from that trusted application context.

A normal module links `framework-flags` and calls `Framework_flags.resolve` with
an injected reader and typed declaration. A boolean declaration returns a
boolean. A variant declaration returns the application type supplied by its
codec. The installed example uses the same application function with both stores.
[Application function](../examples/feature_flags/feature_page.ml) ·
[PostgreSQL composition](../examples/feature_flags/deployment.ml)

Reviewed composition registers up to 64 declarations with distinct slots and
name/version pairs. A name or variant label is 1–32 lowercase ASCII bytes,
begins with a letter and continues with letters, digits, underscores, periods
or hyphens. Versions range from 1 to 65,535. An enum has 1–16 distinct labels
and values. Supply immutable application values and stable equality. The code
meaning of a persisted label belongs to its declaration version.

Use `Flag_postgres.reader` with an explicitly provisioned runtime pool.
`Flag_memory.create` is an explicit process-local testing alternative with
its own isolated state. Backend errors propagate to the caller. For optional
UI behavior, the application can deliberately choose `Framework_flags.default`
when its fallback policy permits it. A returned default provides no evidence
that a database transaction committed. The Laravel reference describes its
relational and in-memory stores. [Laravel Pennant](https://laravel.com/php/docs/13.x/pennant)

## Assignment and scope

`Framework_flags.id` accepts exactly 32 lowercase hexadecimal characters.
Supply non-sensitive surrogate identifiers for tenants, users, operators and
operations. Keep credentials, tokens and personally identifying values out of
these identifiers. A user scope incorporates both tenant and user ID. Tenant,
user and global scopes are independent keys. No inherited global override is
applied to narrower scopes.

For a given declaration and scope, resolution reads a stored override first,
then the stored assignment. First use without either value persists the default
or rollout variant. Rollout thresholds are integer basis points from 0 to 10,000.
The v1 bucket is the first 48 bits of SHA-256 of the ASCII string
`framework-flags-rollout-v1|` followed by the address, interpreted big-endian
modulo 10,000. The rollout value applies below the threshold. Addresses are
`name:version:g`, `name:version:t:tenant`, or `name:version:u:tenant:user`.
Restarting the service or database, or resetting an override preserves the assignment. Each
PostgreSQL resolution checks the primary and has no process-local result cache.

## Installing the PostgreSQL store

1. Register a forward migration with `Flag_postgres.schema catalog`. Review
   its preview before applying it with the migration credential. Provision
   further declarations in later migrations using `Flag_postgres.provision`.
2. Provision dedicated ordinary logins `framework_flag_reader` and
   `framework_flag_operator` with database CONNECT and private Unix-socket
   access. Exclude inherited write privileges, table ownership and elevated
   roles. As migration owner apply the installed `share/framework-flags/grants.sql`.
   The package opens pools only through the application's explicit composition.
3. The declaration pin covers the slot, logical name and version, value kind,
   sorted labels, default and rollout policy. The database also enforces uniqueness
   of a 60-bit digest of the name/version pair. A digest collision refuses
   provisioning. Pin mismatch refuses resolution and edits. Give a changed
   definition a fresh version and unused slot and deploy its migration first.

The resolver login reads definitions, overrides and assignments and can insert
a first assignment. The operator login can change overrides, remove assignments
and append audit receipts. Both lock a single fixed gate. Each work unit
explicitly uses Read Committed and checks the expected login on that same
backend. Treat direct database credentials as trusted service credentials.
The application facade exposes only the scoped resolution call. The compiler
policy restricts declaration, issuance, mutation and backend modules.

## Audited operations and recovery

Use `Flag_bootstrap.inspect operator flag scope` to read the assignment,
override and current global operator revision. For an authorized change,
supply that revision, the authenticated operator's surrogate ID and a fresh
operation ID to `Flag_bootstrap.change`.

- `Set value` inserts or replaces the exact scope's override.
- `Reset` removes that override. A stored assignment becomes visible again.
- `Purge` removes that scope's override and assignment. The next resolution
  computes the assignment under the pinned declaration.

A committed mutation returns a receipt with the operation and actor IDs, target,
action, prior assignment and override, revision and database wall time in epoch
milliseconds. Revisions establish order. Inspect a receipt by operation ID with
`audit`, or walk the indexed audit by revision with `audit_at`. Both require
the operator capability. A stale revision or reuse of an operation ID for a
different intent returns `Conflict`. Concurrent edits to independent scopes
can also conflict because the operator revision is global.

There is room for 4,096 assignment rows and 4,096 override rows. At capacity,
new rows return `Full`. Existing values stay readable. An authorized scoped
reset or purge frees the corresponding space. Each audit epoch accepts 256
mutations plus one reserved rollover receipt. At `Audit_full`, inspect the
revision, then call `advance_epoch` with a fresh operation ID and that revision.
Earlier receipts stay immutable and readable across rollovers. Retained audit
disk use grows with explicitly opened epochs. Provision storage and backups
accordingly. Reaching the signed 64-bit revision ceiling requires a reviewed
storage migration.

A mutation and its receipt commit together. On `Commit_unknown`, inspect
`audit operator original_operation` through a fresh healthy connection and
compare actor, target, action and revision before deciding what to do. On an
uncertain first resolution, the operator can inspect the exact scope without
initializing it. Resolve database failures explicitly. Never switch a live
service to memory or automatically retry an uncertain mutation.

Use `dune build @test/flags/runtest` and
`python3 -B test/flags/check_installed.py --profile release` through the pinned
switch with owned PostgreSQL server binaries. The gates cover independent
first use, restart, rollout, cross-process visibility, permission denial,
atomic rollback, real lost acknowledgements, capacity recovery and retained
audit. Application-specific rollout metrics, production backup procedures and
web administration remain deployment responsibilities.

The database compatibility suite passed on disposable PostgreSQL 15.20, 16.16,
17.12, 18.7 and 19.0 servers with fsync enabled for the flag tests. Each run
checked concurrent first assignment, process restart, database restart, audit
rollback, a lost commit acknowledgement, and reader/operator grants. The
15.20, 16.16 and 19.0 runs used release binaries. The 17.12 and 18.7 runs
used development binaries. [Compatibility runner](../test/qualify_postgres.py) ·
[Flag assertions](../test/flags/test_postgres.py)

## Compiled declaration inspection

Generate an application with `framework-new NAME --feature-flags`. Its
`bootstrap/app_flags.ml` starts with `catalog = None`. Set it to
`Some (Flag_bootstrap.catalog declarations)` using the same catalog as your
application bootstrap. Register public, non-sensitive declaration names and
variant labels. Build and run `inspect --json`, then request
`schema inspect-output-v26 --json` from that executable. A rejected catalog
produces `invalid_flag_catalog` from inspect.

A registered catalog publishes one to 64 flags, ordered by name and ascending
version. Each entry has its storage slot, stable declaration pin, kind,
declared default, and an optional rollout with basis points and an alternate
value. Boolean values use JSON booleans. Variants use their sorted, declared
labels. The typed catalog enforces unique slots and name/version pairs and
membership of each variant default and rollout value. All declarations accept
the global, tenant and tenant-user scope forms.

The inventory describes the compiled release. Reading it needs no database,
reader, operator, or authenticated scope. Runtime assignments, actor identities
and audit records stay in their store. An application bootstrap can also call
`Flag_discovery.inspect ~baseline catalog` from `framework-flags.discovery`.
Use its returned version when projecting jobs and append its returned fields
to the manifest. The ordinary starter keeps its existing linkage and manifest.
[Inspect v26](inspect-output-v26.schema.json)
