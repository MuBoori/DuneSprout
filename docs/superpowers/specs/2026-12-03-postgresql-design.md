# PostgreSQL repositories and migrations

Continuation authorized by the user on 2026-12-03. This implements the next subsystem of the existing architecture and security contract. The user requires typed, parameterized queries, real database tests, and a Laravel-like workflow. Routine implementation choices below are engineering decisions within that scope.

## Approach

Use a restricted typed query builder over pinned Caqti/Eio and PostgreSQL, with compiled schema migrations. Compared with accepting SQL strings in repositories, the builder excludes interpolation and arbitrary SQL entirely. Compared with a complete ORM, it delivers useful typed CRUD and explicit repositories without prematurely implementing relations or reflection. The existing design's reviewed static SQL escape hatch remains future work; this milestone needs none in application code.

Create `framework-db` and `framework-migrate` packages, installed by `framework-kit`. Keep the existing clean development branch and checkout. Native implementation with one final independent code review follows the established workflow; no additional planning approval is required for the user's explicit continuation request.

## Queries and repositories

Opaque identifiers accept lowercase ASCII letters, digits and underscores, starting with a letter/underscore, at most 63 bytes. Tables are schema-qualified. Typed scalar descriptors cover integer, int64, text, boolean and nullable scalars. Composed row/parameter descriptors and typed parameter positions produce query values with parameter, row and multiplicity types. Predicates and assignments require compatible column/value types. Selects require a bounded limit; updates/deletes require an explicit predicate. Identifiers and operators become SQL syntax; supplied data only travels through bound parameters. No public raw SQL constructor exists.

The initial builder supports select/find, insert returning, update with affected-row count and delete, conjunction, equality, ordering and limit. Update returning is deferred to avoid unbounded mutation results. A notes repository demonstrates immutable model records, distinct validated create/update inputs, explicit writable fields, find/list/create/update/delete, and transaction composition. It is intentionally a public demonstration dataset, not an authentication or tenant model. No database mutation HTTP endpoint is exposed before sessions/CSRF exist.

Services receive `Postgres.Unit_of_work.manager` and use its narrowly allowed `run` API with an opaque `t`; only reviewed repositories can join the context through the adapter. Repository operations accept that context to compose atomic work across repositories. It exposes no query/connection operation to services. Closed contexts fail on later use.

Bounded text scalars default to 4096 bytes, configurable from 1 to 65536. Input codecs reject excess bytes. Generated schema columns enforce the byte bound. SELECT/RETURNING use a bounded text prefix of max+1 characters and a rejecting decoder so oversized existing data fails instead of silently truncating, while PostgreSQL does not transmit an arbitrary-size field. Query construction bounds rows to 1000 and conservatively bounds selected wire data to 1 MiB, accounting for UTF-8 width. Initial schema is `public`, with every identifier qualified; alternate schemas are deferred.

Database executors remain restricted to reviewed repositories/bootstrap/adapters. Application policy checks reject direct Caqti/Postgresql and framework database/migration module access. Repository interfaces expose operations rather than connections/query executors. An explicit trust inventory records bootstrap, repository, migration and framework adapter paths and reasons. Complete effect/provenance enforcement remains a release gate; no claim of a language sandbox is made.

## Connections and transactions

Pool defaults: 4 connections, 16 waiting callers, 2-second checkout and statement bounds, 1-second lock timeout, 5-second connect timeout. Configure these at bootstrap with validated positive bounds. Use a finite prepared-statement cache. The qualified vendored Caqti driver disables replay/reconnect, closes on cancellation and uses nonblocking I/O; its patch and native trust exceptions are documented alongside its source. Connection URIs must be PostgreSQL; Unix sockets are supported. The later user-required post-quantum/no-RSA amendment disables TCP until negotiated cryptographic profiles can be enforced; ordinary verify-full TLS is insufficient. Never print URIs, SQL parameters or database error messages.

Application connections reject superuser/role-management/replication/bypass-RLS, schema/database creation authority, access to the internal migration schema, and effective ownership of tables/views/sequences in public (including inherited owner-role privileges). Migration connections use a separate configuration variable and dedicated session. Future grants, SET ROLE relationships and other deployment role-graph changes still require least-privilege review; the typed query interface cannot issue SET ROLE or DDL.

Borrowed sessions are opaque, invalid after callback return, and confined to their domain. Concurrent operations on the same session fail closed. Transactions pin one session; nested transactions are rejected. Success commits; callback error, query error, exception or cancellation rolls back with bounded protected cleanup. Any uncertain connection is discarded. Failed commit acknowledgement returns a distinct unknown-outcome error and is never retried automatically. A swallowed query error cannot cause a transaction to report success.

## Migrations and developer experience

Migrations are ordered compiled definitions: version/name, typed schema actions for up and optional down, and SHA-256 over a deterministic representation of both directions. Initial schema operations cover create/drop table, add column and create/drop index, with typed columns, primary keys, identity IDs, nullability and unique constraints. Actions cannot submit raw SQL or transaction-control statements. Nontransactional DDL is unsupported and must not be simulated as transactional.

Use `framework_internal.framework_migrations` to record version, checksum, batch and applied time. The schema and ledger are exclusively owned by the migration role; grants to other roles are rejected. Status and preview never create the schema or table. A dedicated session holds one PostgreSQL advisory lock for the entire status/apply/rollback run. Reject duplicate/out-of-order definitions, unknown applied migrations, out-of-order history and checksum drift before applying anything. Apply each migration and its ledger record atomically. Roll back the latest batch by default, optionally a bounded number of latest migrations; preflight every selected down definition before changing anything. Batches may partially complete across migrations; each migration remains atomic and resumable. Empty up/down action lists are rejected.

Laravel-like CLI commands: `migrate`, `migrate:status`, `migrate:rollback --step N`, `make:migration NAME`, and a repository demonstration command. `--pretend` displays intended operations without DDL. Production changes require an explicit `--force` with environment context; rollback is only against the configured migration database. No `fresh/reset` shortcut is provided. The generator exclusively creates a timestamped OCaml skeleton and explains the explicit compiled-manifest registration step; no dynamic code loading or source rewriting occurs.

## AI-agent workflow

The user additionally requires an AI-native architecture. This milestone implements a stable versioned JSON CLI envelope, safe migration previews and an agent guide covering typed repositories, immutable migrations, policy checks and disposable-database tests. Generation never executes or registers code implicitly. Agents receive no privileged bypass; migration credentials remain separate, production changes still require explicit `--force`, and diagnostics exclude credentials and row values. Broader discovery/MCP/provider capabilities follow the full-stack architecture and are not claimed here.

## Verification

Use a disposable PostgreSQL cluster on a private Unix socket, with TCP disabled, a dedicated test directory, and separate migration/application roles. Never use an ambient database URL for automated tests. Cleanup the owned cluster on success, failure and interruption. Tests must fail clearly when PostgreSQL binaries are absent, rather than silently skip integration coverage.

Real-database tests cover CRUD and hostile bound values, missing rows, constraint errors/redaction, least-privilege denial, commit/rollback/exception/cancellation, expired/concurrent sessions, admission limits and pool recovery, migration idempotency/batches/status/rollback, checksum drift, missing history, irreversible rollback, transactional DDL failure and competing migration runners. Negative compilation tests cover parameter/column mismatch and opaque query construction; policy fixtures cover database import/re-export bypass attempts. Run the full development and release suites, optimized build, CLI tests and a fresh independent review. Update the parity inventory and security evidence without claiming full ORM/Laravel parity.
