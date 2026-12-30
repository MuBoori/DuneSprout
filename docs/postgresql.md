# PostgreSQL repositories and migrations

This milestone provides PostgreSQL CRUD, scoped transactions, compiled schema migrations and Laravel-style console commands. The account migration and credential repository support local preprovisioning and the opt-in account listener. The separately installed fixture example provides bounded factories and repeatable seed composition. The notes dataset is explicitly public demonstration data. [Account runbook](accounts.md)

Tenant-bound application tables use a dedicated private login, forced row-level security and a primary transaction for each repository operation. [Tenant deployment and qualification](tenant-postgresql.md)

## Account-private relationships

After the accounts migration, declare private tables in parent-first order.
For example, with `Framework_db` open, use the following migration actions.

```ocaml
let folders = Query.table "folders"
let files = Query.table "files"
let up =
  let module O = Schema.Owner_scoped in
  O.create folders [Schema.column "name" (Sql_type.text ())] @
  O.create ~belongs_to:["folder_id", folders] files
    [Schema.column "label" (Sql_type.text ())]
let down = Some [Schema.drop_table files; Schema.drop_table folders]
```

Each table gets an identity primary key, a required `owner_id` referencing
`fw_accounts(id)` and a unique pair `(owner_id, id)`. The child gets a required
`folder_id` and a composite foreign key from `(owner_id, folder_id)` to
`folders(owner_id, id)`. PostgreSQL rejects cross-owner assignments and
restricts updates and deletes of referenced keys. Use `~optional` for links
that may be absent. An absent link leaves the owner required.

Only declared links receive this protection. Use the authenticated recipient
for every query and write, never an owner supplied by a form. For existing
tables use a new migration with `Schema.Unique` and `Schema.Foreign_key`
after checking existing data. Applied migration definitions stay unchanged.

### Typed queries for private tables

Use the same table declarations to build parameterized queries once.
With `Framework_db` open and the example above, the owner is always the
first bound value. Derive it from the live recipient grant.

```ocaml
module O = Schema.Owner_scoped
let folder_id = Query.column files "folder_id" Sql_type.int64
let label = Query.column files "label" (Sql_type.text ())
let count = O.count files
let rows = O.select files (Query.pair (Query.field folder_id) (Query.field label)) ~limit:16
let lookup = O.find files (Query.field label)
let add = O.insert_pair folder_id label
let rename = O.compare_and_set label
```

For a custom mutation, name the parameters once in their binding order.
The builder creates the codec and typed placeholders together. The names
are OCaml variables. They never enter the SQL text.

```ocaml
let rename_by_id =
  let n = Sql_type.int64 and text = Sql_type.text () in
  let owner = Query.column files "owner_id" n and id = Query.column files "id" n in
  Query.Params.(build (n @: n @: last text)) @@ fun params owner_id file_id value ->
    Query.update files ~params [Query.set label value]
      ~where:(Query.and_ (Query.equal owner owner_id) (Query.equal id file_id))
```

Bind `(owner,(id,value))` in that order. The assignment uses the third
parameter even though it appears first in SQL. For stale-write protection
include the expected revision in the predicate, as in
[owner notes](../examples/owner_notes/owner_notes.ml). Parameter types
cannot distinguish two identifiers that are both `int64`.

Inside `Postgres.Work.with_access`, use the following bindings.

| Query | Work operation | Parameters | Successful result |
| --- | --- | --- | --- |
| count | find | owner | int64 count |
| rows | collect | owner | (id, (folder_id, label)) list in ascending ID order |
| lookup | find_opt | (owner, id) | optional label |
| add | find | (owner, (folder_id, label)) | generated ID |
| rename | exec | ((owner, id), (expected, replacement)) | affected row count |

Use `O.insert column` for one value. A conditional update checks the old
value in the same statement, including NULL. Require one affected row.
Zero can mean a stale value or an inaccessible or missing row. Propagate
the error to roll back other changes in the transaction. These builders
supply owner predicates and bindings. Authorization remains with the caller.

## Live column inspection

For a single table or column, use `Postgres.Catalog.has_table session table` or `Postgres.Catalog.has_column session table column` with names constructed by `Identifier.make`. Each call binds its inputs and checks effective grants in one statement. An ordinary or partitioned public table is visible if the runtime role has schema USAGE and can select at least one column. An absent or inaccessible object returns `Ok false`. The single-column check also works on tables beyond the 256-column metadata listing limit. For a set of columns, `Postgres.Catalog.has_columns session table names` checks up to 1,600 supplied names in a single statement. All distinct requested columns must be selectable. An empty list checks table visibility. Subsequent database operations perform their own privilege checks.

Run `framework-demo db:show --json` to list up to 32 public tables accessible through the runtime role. If `next_after` contains a name, pass it to `db:show --after NAME --json` to read the next page. Each page uses current grants and bytewise name ordering. Concurrent renames and grant changes can affect subsequent pages. Results include tables with framework-compatible identifiers, schema USAGE and at least one selectable column. [Table list and diagnostics schema](db-show-v4.schema.json) `schema --operation` names the v4 contracts for `db:show`, `db:table`, `db:columns`, `db:indexes` and `db:has-index`; their v1–v3 documents stay published but are frozen. In production these reads need a `read` operator grant (`--grant FILE`, see [grants](grants.md)) and record an audited intent and outcome.

Run `framework-demo db:table notes --json` with the approved runtime connection in `FRAMEWORK_DATABASE_URL`. The typed entry point is `Postgres.Catalog.columns session (Identifier.make "notes")`. Both inspect ordinary and partitioned tables in the public schema. The query binds the requested identifier and checks schema usage and SELECT privilege for each column in one PostgreSQL statement.

Columns appear in declaration order. The result contains the column name, PostgreSQL type namespace and internal type name, and the column’s own NOT NULL flag. Domain constraints can impose additional restrictions. An absent table and a table with no selectable columns produce the same `not_found` diagnostic. More than 256 visible columns produces an error. Table defaults, comments, row counts, and row values are outside this metadata contract. [Result and diagnostics schema](db-table-v4.schema.json) · [Live CLI and grant tests](../test/test_database_cli.py)

The runtime presence checks passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0 with grant revocation on the same session. The fixture also checked a column at position 257 on a table that exceeded the listing limit. [Catalog presence regression](../test/test_postgres.ml)

The catalog CLI suite passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. Independent review added a 63-byte addressability guard before pagination and checked inherited SELECT grants, role membership revocation, quoted Unicode column names and domain-backed columns on 15.20 and 19.0. A visible column can expose its declared type name even when the runtime role lacks USAGE on the type's schema. [Effective-privilege tests](../test/test_database_cli.py)

Use `db:columns TABLE --json` for wide tables. It returns up to 64 currently selectable columns in bytewise name order. Supply the returned `next_after` unchanged as `--after COLUMN` to resume. A null cursor ends the listing. Every page rechecks schema and column grants, so grant changes and concurrent DDL can affect later pages. An absent or invisible table yields an empty page. Quoted column names including Unicode can serve as cursors. The typed API is `Postgres.Catalog.columns_page`. [Column page and diagnostics schema](db-columns-v4.schema.json)

The command passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. The fixture visits 302 columns, removes a 63-byte Unicode cursor column between calls, and checks an exact 64-column final page after a grant change. The independently installed starter verified the compiled result schema and current-role projection on PostgreSQL 15.20. [Database command tests](../test/test_database_cli.py) · [Installed application tests](../test/application_skeleton/test_generator.py)

## Live index presence

Use `db:indexes TABLE --json` to list up to 64 usable indexes visible to the runtime role. Each entry gives its name and PostgreSQL unique and primary flags. Pass the returned `next_after` as `--after INDEX` to continue in bytewise name order. The cursor accepts nonempty PostgreSQL names up to 63 UTF-8 bytes, including quoted and Unicode names. Each page checks current grants on the schema and every key and included column. Expression and partial indexes require table-wide SELECT. Missing and inaccessible tables both return empty pages. [Index page and diagnostics contract](db-indexes-v4.schema.json)

Run `framework-demo db:has-index TABLE INDEX --json` with the approved
runtime connection in `FRAMEWORK_DATABASE_URL`. Both arguments are
single lowercase identifiers. Invalid arguments are rejected before
configuration is read or a connection is opened. A successful response
contains only `data.present`, a boolean. Read its contract offline with
`schema --operation db:has-index --json`. [Result and diagnostics schema](db-has-index-v4.schema.json)

Use `Postgres.Catalog.has_index session table index` with both names built
by `Identifier.make`. The runtime-only check binds each identifier and
compares the names bytewise. It returns whether the named index belongs to
the specified ordinary or partitioned public table and is valid, ready and
live on the current connection.

The role must have schema `USAGE`. A simple index requires `SELECT` on all
its key and `INCLUDE` columns. An expression or partial index requires
table-level `SELECT`. An absent, inaccessible, unusable or unrelated object
returns `Ok false`. The API returns only the boolean, with no catalog names,
definition or SQL. It checks current grants on each call. [Real catalog fixture](../test/catalog_indexes/fixture.ml)

The API and demo command passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. The command fixture verifies that granting and revoking access to an included column changes the answer, and checks both answers against the compiled JSON schema. The independently installed default starter exercised the same workflow on PostgreSQL 15.20. [CLI fixture](../test/test_database_cli.py) · [Generated application fixture](../test/application_skeleton/test_generator.py)

## Named connections

Declare connection bindings in trusted bootstrap code. Each declaration associates a public name with one configuration setting and a typed runtime or migration configuration. The queue CLI declares separate producer, worker and maintenance bindings. The event CLI shares the producer declaration. Each command resolves only its selected setting and the private-socket binding checks its expected PostgreSQL login.

```ocaml
module Connections = Framework_db.Connection_binding

let producer =
  Connections.local_runtime ~name:"queue_producer"
    ~setting:"FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL" ~user:"framework_producer"

let producer_config () = Connections.resolve ~read:Sys.getenv_opt producer
```

For applications with several connections, build a catalog from the bindings available to that bootstrap scope. Duplicate names fail configuration. `Connections.names` returns sorted names without reading settings or opening connections. `Connections.find` returns an option, so the caller must handle an unknown name. Runtime and migration catalogs have distinct OCaml types. Within a runtime catalog, the trusted caller determines which named logins it may select. Pass a configured repository or scoped operation to application code.

## Grouped filters and optional fields

For an atomic multi-row insert, declare the columns once and supply a list of typed rows. This example binds one text value and one Boolean per row.

```ocaml
let text = Sql_type.text ~max_bytes:256 () in
let body_type = Sql_type.scalar text in
let batch = Query.insert_batch notes
    ~params:(Sql_type.pair body_type (Sql_type.scalar Sql_type.bool))
    [Query.set body (Query.left (Query.param text));
     Query.set active (Query.right body_type (Query.param Sql_type.bool))] in
Postgres.insert_batch session batch ["first", true; "second", false]
```

The result is the inserted row count. A nonempty list uses one parameterized INSERT with at most 64 bound positions across all rows. A uniqueness violation or a trigger suppressing a row rolls back the batch. An empty list returns zero. `Postgres.Work.insert_batch` joins an existing unit of work. Both tenant adapters supply the tenant parameter from their verified access, and shared-account insertion requires a change grant.

Use `Query.field_as column ~alias:"display_name"` to label a projected value. The alias follows the same identifier rules as table and column names. OCaml rows keep their declared type and position. Order and group terms still reference the underlying columns even if a result label matches the name of a sort key.

Compose `Query.and_` and `Query.or_` to group predicates explicitly. For example, `Query.and_ active (Query.or_ (Query.is_null nickname) by_name)` requires an active row in both branches. The name comparison uses its ordinary typed bound parameter. `Query.is_null` and `Query.is_not_null` accept optional columns and consume no parameter positions. All branches share the query's table, parameter validation and 64-leaf limit. [Database fixture](../test/test_postgres.ml)

Use `Query.count_column table ~params ~column ~distinct ~where` to count matching non-NULL values. With `~distinct:true`, PostgreSQL counts each distinct value once using the column's database equality rules. An empty match returns zero. The same operation is available through `Query.Read` for a routed reader.

Use `Query.extreme table ~params ~column ~which:Minimum ~where` for the smallest matching value and `Maximum` for the largest. For a nullable column, use `Query.extreme_optional`. Both return one optional scalar. An empty match or an all-NULL match returns `None`. PostgreSQL orders the stored values using the column’s type and collation before the framework bounds the selected value for decoding. The corresponding `Query.Read` statements work with authorized tenant readers and primary/standby routing.


Use ``Query.compare_columns low `Le high`` to compare two declared columns in the same row. Both columns must have the same scalar descriptor. A SQL NULL on either side excludes the row from a simple comparison filter, including equality.

Use `Query.Text.matches source ~mode:Prefix term` or `~mode:Substring` to search for a bound literal. Wrap the declared column with `Query.Text.required` or `optional`. Percent, underscore and backslash match themselves. Matching is case-sensitive, and an empty term matches every non-null value.

For a Laravel-style wildcard query, build a whole-string pattern with
`Query.Text.like`. Only `Any_char` and `Any_string` introduce wildcards.
A `Literal` binds the supplied text and escapes wildcard and escape
characters. For example, this predicate matches a literal name anywhere
in the column, even when the name contains a percent sign.

```ocaml
let name = Query.Text.required (Query.column users "name" name_type)
let search = Sql_type.text ~max_bytes:256 ()
let matches = Query.Text.(like name [Any_string; Literal (Query.param search); Any_string])
```

Matching defaults to PostgreSQL's case-insensitive ILIKE under the C collation.
Pass `~case_sensitive:true` for LIKE. Use `Query.not_` or `Query.or_` to
compose the result. A nullable column retains SQL three-valued logic. Each
pattern accepts up to 16 parts and 4,096 declared literal bytes in total.
[Laravel string matching](https://laravel.com/php/docs/13.x/queries#additional-where-clauses) ·
[PostgreSQL pattern semantics](https://www.postgresql.org/docs/current/functions-matching.html)

Use `Query.between_columns value ~lower ~upper` for inclusive bounds stored
in the same row. All three columns must belong to the same declared table and
share a scalar descriptor. Compose with `Query.not_` to select values outside
the bounds. Each comparison follows SQL three-valued logic. For example, a
value below a known lower bound is outside the range even if the upper bound
is NULL.

Use `Query.not_equal column bound` for the complement of typed equality. For an optional column, a bound `None` selects rows with a present value. A present bound selects rows containing another value or SQL NULL.

Use `Query.compare_value column Lt bound` for a strict upper bound. The supported operators are `Lt`, `Le`, `Gt` and `Ge`. Use `Query.between column ~lower ~upper` for an inclusive interval. Both endpoints are bound parameters checked against the column descriptor. Reversed bounds give an empty interval. A comparison with SQL NULL produces an unknown predicate under PostgreSQL's ordinary three-valued logic.


## Processing rows in bounded chunks

A repository can pass its existing keyset read to `Query.Keyset.iter_chunks`. The following example reads up to eight pages using one session. The declared layout controls row count and projection size per page. The framework delivers one nonempty page at a time and releases its reference to earlier pages.

```ocaml
Query.Keyset.iter_chunks ?after ~max_pages:8
  ~fetch:(fun cursor -> Postgres.page ?after:cursor session layout filter)
  ~f:(fun rows -> Result.map (fun () -> `Continue) (process rows)) ()
```

The callback can return ``Ok `Stop`` after consuming a page. A successful call returns the next typed cursor when more rows exist. Resume with the same authorized reader, layout and filter. The callback's error stops further fetching. For atomic database effects or a single read snapshot, enclose the walk in the appropriate transaction and propagate its result. The walker keeps no durable checkpoint. [Real database fixture](../test/keyset/fixture.ml)

## Filtered counts and existence checks

Use `Query.count table ~params ~where` with `Postgres.find` for the exact number of visible matches as an OCaml `int64`. Use `Query.exists` when a repository only needs a boolean. PostgreSQL can stop an existence check at the first match. Both statements bind every filter parameter and return one scalar even for an empty table. An exact count may scan all matching entries and remains subject to the configured statement timeout.

The read-only forms `Query.Read.count` and `Query.Read.exists` work with `Postgres.Read_router.find`. Reads default to the primary. Selecting `May_lag` uses the verified standby and can return an older answer. In an authenticated shared-tenant repository, use `Postgres.Shared_tenant.find` inside the verified read or change callback. The access capability supplies the tenant parameter and checks the declared table. [Physical replication fixture](../test/replica/routing_fixture.ml), [authenticated fixture](../test/shared_tenant/member_fixture.ml)

Use `Query.sum` and `Query.avg` for integer columns. Select `Int`, `Int32`,
or `Int64` with `Query.Integer.required` or `Query.Integer.optional`. These
constructors check the declared codec. Keep the physical PostgreSQL column
types aligned with that declaration through reviewed migrations. The source
and the bound filter must use the same declared table. Each query
returns one optional `Query.Decimal.t` through `Postgres.find`. Both ignore
NULL inputs and return `None` for an empty or all-NULL match. A present zero
is a decimal value. `Query.Decimal.to_string` returns at most 64 ASCII bytes
in fixed-point notation, with trailing fractional zeroes removed. An
oversized result fails decoding.

Sums use PostgreSQL `numeric` accumulation and preserve integers beyond the
`int64` range. Averages use PostgreSQL numeric division with integer inputs
represented at scale 20. PostgreSQL rounds the quotient at its selected scale
of at least 20 fractional places before trimming. An average such as `2 / 3`
therefore returns `0.66666666666666666667`. Use `Query.Read.sum` and
`Query.Read.avg` with the same primary, standby or authorized shared-tenant
read entry points. [PostgreSQL aggregates](https://www.postgresql.org/docs/19/functions-aggregate.html) · [PostgreSQL numeric types](https://www.postgresql.org/docs/19/datatype-numeric.html)

Use `Query.group_count` to count rows per key, or `Query.Read.group_count` with a read router or verified tenant reader. For example, `~by:(Query.pair (Query.field status) (Query.field category))` returns rows shaped as `((status, category), count)`. PostgreSQL applies the bound filter first, groups the visible rows, and orders the keys ascending with NULLs last. An empty match yields an empty list. The declared limit of 1–1,000 bounds returned groups. PostgreSQL may still scan all matching inputs to compute the counts. [Query interface](../lib/db/query.mli), [tenant fixture](../test/shared_tenant/member_fixture.ml)

To filter the groups themselves, use `Query.group_count_having` or `Query.Read.group_count_having`. Supply a count comparison and an `int64` threshold parameter from the same parameter tuple as the row predicate. PostgreSQL applies `WHERE` to input rows, `HAVING count(*)` to groups, then orders and limits the result. For example, a threshold of two with the greater-than-or-equal comparison returns keys appearing at least twice among the visible matching rows.


## Reading from a physical standby

Trusted bootstrap can construct `Postgres.Read_router.create ~primary ~standby` from separate runtime pools. Configure database roles with SELECT access to precisely the tables or columns each reader needs. Supply a primary and its own physical standby. The router checks PostgreSQL recovery status for every operation. Establishing that the two servers belong to the same cluster remains the deployment operator’s responsibility.

Use a `Query.Read.find` or `Query.Read.select` statement. The default read goes to the primary so a new read can observe an acknowledged write. Pass `~consistency:May_lag` to permit a stale result on the standby. Each selection executes in a read-only transaction. When the selected endpoint is unavailable, or its recovery status disagrees with its assigned role, the operation returns an error. A lost acknowledgment discards the provisional read result and returns a database error. Pool checkout, credential, and private socket checks still apply.

For a standby read that depends on a particular confirmed write, trusted bootstrap can opt in to the [physical replay fence adapter](postgresql-read-fences.md). Typed fenced reads refuse lag and mismatched physical lineage.

```ocaml
let latest router item_id =
  Postgres.Read_router.find_opt router lookup item_id

let replicated router item_id =
  Postgres.Read_router.find_opt ~consistency:May_lag router lookup item_id
```

## Testing a PostgreSQL server version

Build the framework with its pinned client dependencies. To test a different server, supply its binary directory and exact release number to the compatibility runner. The runner checks the running server version before each gate and creates a fresh private cluster for each one.

```sh
opam exec --root .opam-root --switch . -- dune build @all
opam exec --root .opam-root --switch . -- python3 test/qualify_postgres.py \
  --version 16.16 --bindir /path/to/postgresql-16.16/bin
```

The runner has 10 gates: native endpoint selection, legacy scalar decoding, PostgreSQL transactions, migrations, repositories, CLI operations, receiver identifier conversion, opt-in retries, feature flags and physical replication. The flags and replication gates use fsync. The replication gate uses two servers and exercises read-after-write fences during replay lag, catch-up and promotion. Only PostgreSQL 15.20 has a recorded run of all 10 gates, using a build made without `--profile release`. Earlier runs passed eight gates on 15.20, 16.16, 17.12, 18.7 and 19.0, and nine gates on 16.16, 17.12 and 18.7. They predate the feature-flags gate and do not cover it. The server compatibility record lists the exact revisions and gates qualified for each version. [Server compatibility record](verification/postgres-server-versions-2026-12-04.md)

To check the release installation, set `PG_BINDIR` to the selected server's binary directory and run the command below. It installs into a temporary prefix, compiles native and bytecode consumers and runs each on a disposable primary and standby. It also checks that the installed types reject a fabricated fence and a mutation used as a fenced read.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/replica/check_fence_install.py --profile release
```

## Database setup

Install a supported PostgreSQL release with current security patches, including `initdb`, `pg_ctl`, `psql`, `pg_config` and libpq development files. The local qualification uses PostgreSQL 15.20 and libpq 15.20, currently built without conventional TLS as part of the [native crypto qualification](verification/native-crypto-2026-12-04.md). A project-local patched build is in `.postgres/install`; the system installation was not changed. Test discovery checks `PG_BINDIR`, then this project-local directory, then `pg_config --bindir`. On macOS, a keg-only package may require `PKG_CONFIG_PATH` pointing to its `lib/pkgconfig` before installing/rebuilding the opam `postgresql` package.

Provision a fresh application database with separate login roles. A DBA can execute the following statements individually (database creation cannot run inside a transaction). Configure SCRAM credentials and private socket access through the deployment's secret-management process; no password belongs in source control.

```sql
CREATE ROLE framework_migrator LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE framework_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE framework_account LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE framework_account_setup LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE DATABASE framework_demo WITH OWNER framework_migrator TEMPLATE template0
  ENCODING 'UTF8' LOCALE_PROVIDER libc LC_COLLATE 'C' LC_CTYPE 'C';
```

Connect to `framework_demo` as its owner/DBA and apply:

```sql
REVOKE ALL ON DATABASE framework_demo FROM PUBLIC;
GRANT CONNECT ON DATABASE framework_demo TO framework_app, framework_account, framework_account_setup;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO framework_migrator;
GRANT USAGE ON SCHEMA public TO framework_app, framework_account, framework_account_setup;
```

For an existing notes installation, stop the old app for maintenance. Connect to the database that will receive Auth and check its effective encoding and locale before applying the migration.

```sql
SELECT pg_encoding_to_char(encoding) AS encoding, datlocprovider AS locale_provider,
       datcollate, datctype
FROM pg_catalog.pg_database
WHERE datname = current_database();
```

Require `UTF8`, `c` (libc), `C` and `C`, in that order. The text keys and indexes use the database's deterministic bytewise C ordering. If any value differs, complete a reviewed provisioning transition before applying Auth.

Remove the legacy default grants before any of the new tables are created. Run the revocations below and review global and schema-specific defaults, inherited privileges and PUBLIC for every role.

```sql
ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public
  REVOKE SELECT, INSERT, UPDATE, DELETE ON TABLES FROM framework_app;
ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public
  REVOKE USAGE, SELECT ON SEQUENCES FROM framework_app;
```

Apply the compiled migrations using the migration role. As owner or DBA, grant rights on the specific installed objects. Repeat the grants for any objects recreated by rollback and reapply. Existing notes grants are independent of the Auth tables.

```sql
GRANT SELECT, INSERT, UPDATE, DELETE ON public.notes TO framework_app;
GRANT USAGE, SELECT ON SEQUENCE public.notes_id_seq TO framework_app;

GRANT SELECT, UPDATE (lock_slot) ON public.fw_accounts TO framework_account;
GRANT SELECT, INSERT, DELETE, UPDATE (observed_ms, idle_end_ms, revision)
  ON public.fw_sessions TO framework_account;
GRANT USAGE ON SEQUENCE public.fw_sessions_id_seq TO framework_account;
GRANT SELECT, UPDATE (physical, floor_ms)
  ON public.fw_session_gate, public.fw_form_gate, public.fw_login_gate TO framework_account;
GRANT SELECT, INSERT, DELETE, UPDATE (attempts, expires)
  ON public.fw_form_buckets, public.fw_login_buckets TO framework_account;

GRANT SELECT, INSERT ON public.fw_accounts TO framework_account_setup;
GRANT USAGE ON SEQUENCE public.fw_accounts_id_seq TO framework_account_setup;
```

The Auth runtime's `UPDATE (lock_slot)` grant permits a locked account read. Setup inserts an active account with generation and credential revision 1 and an inert lock slot 0. Credential updates and revocation need distinct reviewed authorization. Check effective rights on every table, column and sequence, including grant options, ownership, elevated attributes, inherited memberships and PUBLIC. PostgreSQL's `has_table_privilege`, `has_column_privilege`, `has_sequence_privilege` and `has_schema_privilege` include effective grants. Run the catalog and independently connected role checks in `@test/account_schema` for an owned installation example.

The migration role exclusively owns `framework_internal` and its ledger; the migrator creates these on the first apply. Do not grant other roles access to them. Global default grants that give other roles ledger privileges are rejected. Status and preview do not create metadata. Runtime connection initialization and every pool checkout reject excess privileges and effective ownership of public tables, views and sequences. Ledger schema, table, column and identity-sequence grants must remain exclusive to its owner. The history table and identity sequence require logged storage. The migrator checks that the history table is standalone and rejects row security, rewrite rules and triggers, including foreign-key triggers. Applying and rolling back migrations verify each ledger write in the same transaction as its schema change. A new history position must be greater than every earlier position. Gaps from rolled-back transactions are allowed. Operators must also review role memberships, future grants and native-library configuration.

Set `FRAMEWORK_DATABASE_URL` for the runtime role and `FRAMEWORK_MIGRATION_DATABASE_URL` for the migration role. All PostgreSQL configuration constructors, including those used by the default Kit, check socket directories when configuring and connecting. Supply an absolute path with no empty, dot or parent segments. The directory must belong to the effective OS user and exclude group and other access. Before upgrading a deployment that uses a shared directory, move its PostgreSQL socket to a private directory and update both URLs. Operators must control all ancestors, mounts and filesystem ACLs. The pool checks the final directory again before lending a connection. A permission change does not revoke a connection already in use. The notes repository retains the login selected in its runtime URI. Unix socket example format:

```text
postgresql:///?host=/absolute/socket/directory&dbname=framework_demo&user=framework_app
```

Runtime startup and every pooled checkout check both effective privileges and
roles the login can assume. PostgreSQL 15 checks membership for role
assumption. PostgreSQL 16 and later use the membership's SET path. The guard
also rejects membership administration authority in the login's role graph.
Control of an intermediary role can let a login change its downstream reach.
A startup setting that changes the current role away from the session login
also fails admission.
Plain inherited read grants remain usable. The checked privileges cover
administrative role flags, CREATE on the database or public schema, access to
the internal framework schema, and ownership of public relations. Object ACLs
and grants outside this set still require deployment review. Migration
connections use their separately configured owner role. Reconcile changes to
role grants before further checkouts. Open runtime leases are not revoked by
the checkout check alone.

The default Kit and its URI constructors accept private Unix sockets. They reject TCP, duplicate parameters and arbitrary libpq options. The private driver pins the endpoint and startup credentials, disables ambient password-file lookup and rejects service configuration. Keep socket ancestors under operator control and omit connection URLs from diagnostics.

Tested TCP refusal: the runtime, local runtime, migration and local migration constructors (`test/test_postgres.ml`, "configuration refuses every TCP form", run without a server) return `Invalid_config` for an IPv4, IPv6 or `localhost` host given as authority (also with a user, as in `postgresql://u@[::1]/db`) or `host=` parameter, the same TCP hosts with `sslmode=verify-full` or `sslmode=disable`, a percent-encoded IPv4 host, `hostaddr` alone or beside a socket (including empty), a socket/TCP host list in either order (also with an encoded comma), an authority host beside a socket parameter, a TCP host with `port=`, uppercase `HOST`/mixed-case `HostAddr` and `service` beside a socket, a host with a leading space, a missing or empty host (also with `PGHOST`/`PGHOSTADDR` set to a TCP address), the `postgres:` scheme alias and keyword/value conninfo strings. A missing host is refused rather than left to libpq defaults. Accepted controls use the same private directory with and without `port=`, and with `sslmode=disable` or `sslmode=verify-full`, so a TLS setting never decides the outcome. The private driver independently returns `Connect_rejected` before calling libpq for the TCP, list, `hostaddr`, case-variant, `service` and missing-host forms (`test/test_native_endpoint.ml`). For the canonical query form with `host=127.0.0.1` or `host=localhost` (with `sslmode=disable` and `sslmode=verify-full`), a loopback listener on the named port receives no connection, which shows libpq never ran; `sslmode=verify-full` beside a socket host reaches libpq, fails on the absent socket and opens no TCP either. The existing native tests cover ambient `PGHOSTADDR`, `PGPORT`, `PGOPTIONS` and `PGSERVICE`. A source-grep heuristic in `test/test_policy.py` looks for TCP connects under `lib/`. It is a regression tripwire, not a proof: code that spells a connect or a path in a way the patterns do not know can evade it. It reports any file that connects a TCP socket except the inventoried transport helper (`lib/db_pq/native/driver_helper.c`), physical WAL relay (`lib/db_pq/native/wal_relay.c`) and test-only HTTP loopback client (`lib/testing/http/framework_test_http.ml`). A connect primitive counts next to an inet form; forms that are TCP by default count on their own (`with_tcp_connect`, `SYS_connect`, `create_connection`, `/dev/tcp`, `Cohttp_eio.Client`, `HTTPConnection`, `urlopen`, a family-less `socket.socket()`, and `psql`, `nc` or `curl` run from a script). It scans C, C++, Objective-C and assembly sources, OCaml, Python and shell sources, extensionless `#!` scripts and hidden directories. Outside `lib/db_pq/native`, only the helper and relay digest rules and the shared certificate-profile header may name its files, in relative, `%{project_root}`, `%{workspace_root}`, absolute or include-path form; a glob over `lib/db_pq` or the whole directory is a finding. Only `lib/db_pq` and the PQ HTTP helper's own build name a `Helper_digest` module. An allowlisted owner that no longer connects or names its target is reported as stale. Its own planted violations must be detected. These guards pass without any change to `Postgres.Config` or the driver; they do not qualify TCP. Known gaps of the heuristic: client or module names built at run time (string concatenation, `Sys.getenv`, `$CMD`); `Dynlink`, ctypes or `Obj.magic` reaching `connect`; functor applications and first-class modules wrapping `Unix` or `Eio.Net`; Python `__import__`, `importlib` or `getattr` on `socket`; precompiled objects or `foreign_archives`; code generated by a ppx or a dune rule from non-scanned inputs; tools run through `%{exe:…}` that are not scanned; and languages and file names outside its list. Database TCP stays fail-closed in the driver regardless.

### Container-hosts qualification (opt-in)

The postgres-02 and postgres-04 rows run on disposable Linux containers inside one local colima VM: they share its kernel, engine and disk and are not independent machines. Nothing here relaxes the TCP refusal above. The check is opt-in and never part of `runtest`, so the ordinary and release gates need no container engine. Run it through the pinned switch, once per profile, after the native volume and that profile's stage are built from the current revision ([Linux container stage](development.md#linux-container-stage)):

```sh
FRAMEWORK_CONTAINER_HOSTS=required \
  opam exec --root .opam-root --switch . -- dune build @test/pq_containers/container_hosts --force
FRAMEWORK_CONTAINER_HOSTS=required \
  opam exec --root .opam-root --switch . -- dune build @test/pq_containers/container_hosts --force --profile release
```

`test/pq_containers/qualify.py` runs preflight, the isolation check, P0–P6 (`hosts_postgres04.py`) and R1–R10 (`hosts_postgres02.py`) in that order, from the checkout dune runs in. It writes `_build/<context>/test/pq_containers/container-hosts-result.json`, checked against [the result schema](pq-postgres-container-hosts-result-v1.schema.json) (`schema_version: 1`, revision, profile, image IDs, artifact digests, each step and each row with its outcome and, for a partial row, its reason). The engine context is `--context`, then `FRAMEWORK_CONTAINER_CONTEXT`, then `colima`. The last line is one of:

- `PASS container-hosts 17/17`: every row ran in full. Exit 0.
- `PARTIAL container-hosts <full>/17 partial=<rows>`: every row ran, and the named rows are only partly shown (today `P1,P5`, spec Amendment 10). Exit 0, or 1 with `FRAMEWORK_CONTAINER_HOSTS=required` (spec Amendments 11 and 11a). A partial run is not a pass, whatever its exit status.
- `SKIPPED container-hosts: <reason>`: the engine or an input is unavailable (a closed code such as `context_absent`). Exit 0, or 1 with `FRAMEWORK_CONTAINER_HOSTS=required`.
- `FAILED container-hosts: <reason>`: exit 1 in both modes. A digest mismatch, a non-local context, a stage that does not match the checkout and any step error are failures, never skips. So are a step that runs past its wall-clock bound (`<step>_timeout`; the bounds are generous, several times the longest live run, and the step is first interrupted so its own cleanup runs), a dune profile other than dev or release (`profile_unknown`, even with `FW_QUALIFY_PROFILE` set outside dune) and an unexpected error (`internal_error`).

With `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1` on an ownership-disabled mount, the PASS and PARTIAL lines end with ` residual=noowners-socket`. The final line is the last line on standard output; under dune a step's standard error (such as preflight's `residual: …` statement) can appear after it in the combined output, so a wrapper reads standard output. An earlier result file is removed when a run starts and the new one is renamed into place, so a run that ends without a valid result leaves none. Evidence records may cite only `PASS` lines; a `PARTIAL` run is recorded as partial.

For network access, reviewed deployment code can install the separate `framework-db-pq.operator` library. Its bootstrap API accepts an independently approved trust bundle, warms a mutually authenticated PostgreSQL connection, then hands the repository a narrower connector. A failed warmup leaves the current generation serving. Revocation retires affected pools and helpers. The deployment owns the persistent revocation floor and server-side certificate withdrawal. Qualification used PostgreSQL 19 on Darwin arm64 loopback with TLS 1.3, MLKEM768 and ML-DSA-65 client and server certificates. [Operator provisioning and verification](verification/pq-postgres-operator-design-2026-12-05.md)

Physical standby qualification exercises the WAL stream separately from the
application SQL connector. The disposable PostgreSQL 19 pair covers mutual-PQ
authentication, bounded transfer, reconnect and replay. A retention gap leaves
the old standby behind. An explicit recovery test verifies a fresh cold seed
and a subsequent streamed commit. The cold seed requires downtime on the
fixture primary. [Physical WAL qualification](verification/pq-postgres-wal-transport-prerequisites.md) · [Durable write-to-replay benchmark](verification/benchmark-wal-replay-fdec9b2.md)

For authenticated network reads, reviewed bootstrap can pass two live operator connectors to `Framework_db_pq_operator.read_router ~primary ~standby`. Provision a separate read-only login, client identity, and independently approved trust bundle for each server. Both connectors must name the same database and have distinct login roles. The deployment establishes that the standby physically replicates the primary. Pass the returned `Postgres.Read_router.t` to the existing typed repository operations. The router uses each connector's current generation, including after rotation, and keeps one cursor scope across generations. `Fresh` selects the primary. `May_lag` selects the standby and permits stale reads. A revoked or inactive selected connector returns `Closed`. The normal read-only transaction and recovery-status checks apply to both. [Installed routing qualification](verification/pq-postgres-operator-design-2026-12-05.md#installed-read-routing) · [Operator-run network qualification probe](verification/pq-postgres-deployment-probe.md)

### Installed WAL receiver policy

Reviewed deployment code can link the separate `framework-db-pq.operator`
library and build a `Framework_db_pq_operator.Wal_receiver` policy. The policy
selects one approved primary generation. Supply the application SQL role and
current SQL generation separately. The physical replication login must differ,
as must the bundle path and SHA-384 digest, and the WAL generation sequence
must exceed the operator's persisted revocation floor. The bundle represents one
remote endpoint. The policy has no alternate primary or fallback authority.

Pin the primary's PostgreSQL system identifier and timeline from independently
reviewed deployment evidence. The identifier is canonical positive unsigned
64-bit decimal and the timeline is positive unsigned 32-bit. Use
`private_receiver` to capture a private, operator-owned directory for the fixed
`.s.PGSQL.5432` receiver socket. It checks owner-only permissions and trusted
non-symlink ancestors. The policy retains the directory's device and inode
and exposes no socket address. Rechecking the policy rejects permission loss,
aliases and replacement of the directory.

`check_primary` compares an offered generation, role and current persistent
revocation floor to the approval. Checks against the same approved primary retain
the highest observed floor and refuse older values, including after revocation.
A fresh process must restore its floor from durable operator state. At connection time the supervisor still
needs to verify the actual bundle digest, the exact negotiated PQ peer profile,
the selected physical replication login and the Unix socket and kernel peer on
the opened descriptor. Use the authenticated response to verify the system ID
and timeline before admitting a stream. The policy compares pins without
granting a database session, opening a socket, launching a child or writing
a recovery marker.

The policy permits zero to eight retries for classified transport loss, with
exponential delays starting at 100 ms or more and capped at the configured
maximum of at most 30 seconds. The supervisor must own one attempt chain and
carry its budget across reconnects. Identity, credential, peer and protocol
refusals terminate the chain. A verified WAL retention loss requires an
explicit fresh base backup. An ambiguous failure calls for inspection. Both
decisions are closed variants with no peer text, credentials, SQL or paths.
No decision automatically reseeds, promotes or switches timelines.

An independently compiled consumer of the installed operator policy now gates
an owned PG19 CopyBoth stream in the supervised qualification. The native relay
checks the physical-purpose bundle before TCP and waits for a separate policy
grant after it obtains the authenticated system and timeline identity. Linking
this workflow into a deployed receiver, persistent configuration replacement,
retention management and long-lived deployment qualification remain pending. [WAL transport qualification](verification/pq-postgres-wal-transport-prerequisites.md) ·
[Installed public interface](../lib/db_pq/framework_db_pq_operator.mli)

## Local account preprovisioning

Build the uninstalled setup executable and start the disposable harness in this checkout. The harness supplies distinct migration, notes, account, setup and administrator connections on its private Unix socket. It removes the cluster when its child exits.

```sh
opam exec --root .opam-root --switch . -- dune build examples/demo/main.exe test/account_login_setup.exe
PG_BINDIR="$PWD/.postgres/install/bin" python3 test/with_postgres.py /bin/sh
```

In the harness shell, apply the migrations as usual and use the grants above against the owned test database. Use `"$FRAMEWORK_TEST_PSQL" -X "$FRAMEWORK_TEST_MIGRATION_URI"` for the object grants. The harness already grants database CONNECT and public schema USAGE to the test roles.

```sh
_build/default/examples/demo/main.exe migrate --json
python3 -c 'import getpass, sys, warnings; warnings.simplefilter("error", getpass.GetPassWarning); sys.stdout.buffer.write(getpass.getpass().encode("utf-8"))' |
  FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL="$FRAMEWORK_TEST_SETUP_URI" \
  _build/default/test/account_login_setup.exe 'First.Account@example.test'
```

Repeat the last command with a distinct address and password. Setup reads the exact 1–1024 password bytes from inherited descriptor 0 with no line terminator. The example prompt disables echo and writes only to the pipe. Setup also accepts an already open private descriptor redirected to 0, for example `<&3`. It prints fixed status messages, including exit 4 for an existing canonical address. Build and use it separately from HTTP. Hashing finishes before opening a database pool. The managed password string can remain in memory until garbage collection.

`FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL` selects only the setup connection. `FRAMEWORK_ACCOUNTS_DATABASE_URL` is reserved for the separately configured account listener. Use separate Unix-socket credentials for notes, migration, account runtime and setup.

## Local report event publication and status

Apply the registered migrations and both the queue and event grants to an authorized development or test database. Set `FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL` to the private Unix-socket `framework_producer` login. Choose a fresh 24-character lowercase hexadecimal occurrence ID and retain it with its original mode (`summary` or `count`). [Queue grants](../config/postgresql/queue-grants.sql) · [Event grants](../config/postgresql/event-grants.sql)

```sh
framework-demo event:publish --event-id "$EVENT_ID" --mode summary --json
framework-demo event:status --event-id "$EVENT_ID" --mode summary --json
```

A committed publication records the report request and schedules `demo.index_report` and `demo.audit_report` in one PostgreSQL transaction. The response lists each listener in its registered order with its slot, version, phase and receipt presence. `queue:work` runs the jobs independently, so completion order can differ. After retention, `pruned` records the verified removal of that delivery's job. Reusing the same occurrence ID and mode observes the original deliveries. A changed mode produces `conflict`. After `commit_unknown`, inspect status with the original ID and mode. `not_observed` describes the current observation, and `indeterminate` reports unavailable or inconsistent evidence.

## Local queue submission and status

[Optional standalone job uniqueness](queue-uniqueness.md) covers scoped PostgreSQL admission and terminal release.

In a separately authorized development or test database, apply the registered migrations and provision the three dedicated logins and their [queue grants](../config/postgresql/queue-grants.sql). Set `FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL` to the `framework_producer` login on a private Unix socket. The socket directory must be owned by the effective user and exclude group and other access. The local runtime checks its directory when configuring a binding, opening a connection and lending an idle connection. A failed check rejects that checkout. Restoring private permissions allows a later checkout. The operator controls its parent path, roles, memberships and grants. The CLI checks the local environment and the normalized login before opening a pool. Unset or production environments return exit 3. No queue command accepts a production override.

Choose and retain a fresh 32-character lowercase hexadecimal operation ID before submission. Each intent fixes its mode (`summary` or `count`) and delay (0–2,678,400,000 ms, default 0). For an already authorized local intent:

```sh
framework-demo queue:submit --operation-id "$OPERATION_ID" --mode summary --delay-ms 1000 --json
framework-demo queue:status --operation-id "$OPERATION_ID" --mode summary --delay-ms 1000 --json
```

The v1 CLI envelope reports `committed` with a processing phase and a separate `receipt_present` boolean. After verified retention it reports `committed_pruned` with receipt presence. Status locks the gate and any present job before reading the linked work item and receipt. `not_observed` describes the current observation and can precede a concurrent commit. Reusing a key with different intent yields `conflict`. Under `commit_unknown`, inspect status with the original key, mode and delay. A further submission requires a new operator decision. `indeterminate` covers inconsistent or unavailable evidence. The CLI emits only fixed status/error fields. Argument-parser errors and help use ordinary Cmdliner text. [Offline command and job discovery](discovery.md)

A reviewed application service can include a fresh job in its own PostgreSQL transaction. The example below assumes the service has already bound the producer and validated its operation identifier and delay. The caller supplies the additional domain write as a typed repository function. Application code sees the service operation.

```ocaml
let enqueue_with_domain_write ~manager ~producer ~operation_id ~delay ~write =
  let module Pg = Framework_db.Postgres in
  let ( let* ) = Result.bind in
  Pg.Unit_of_work.run manager (fun work ->
    Demo_work_submission.with_admission producer ~work (fun admission ->
      let* job_id =
        Demo_work_submission.enqueue producer admission ~work operation_id
          ~delay Demo_work_submission.Summary
      in
      write ~work ~job_id))
```

Acquire admission before taking domain locks and use it once on its originating fiber. An existing operation returns `Conflict` and rolls back the ancillary write. Only a confirmed outer commit establishes success. After an uncertain commit, reconcile the operation through a fresh status transaction. [Producer interface](../lib/queue/producer/queue_producer.mli) · [PostgreSQL composition tests](../test/queue/composition_fixture.ml)

Reviewed event services can use `Queue_producer.Batch.plan` before opening work to validate one to eight distinct, registered event-delivery slots and encode their payloads. `Batch.run` acquires the queue gate, calls the service to acquire its occurrence gate, then locks every present job among the eight derived keys in ascending slot order. The service reads retained evidence under these locks. It may observe the original plan across a registry upgrade or append the entire new plan and its domain evidence in the same transaction. A fresh job uses the 32-byte key `event:` followed by a 24-character lowercase hexadecimal occurrence ID and slot `00` through `07`. Standalone operation IDs retain their 32-hexadecimal grammar. [Key families](../lib/queue/declaration/queue_declaration.mli) · [Batch contract](../lib/queue/producer/queue_producer.mli)

`Batch.Full` means the complete fresh plan exceeded the 4,096-row physical capacity under the queue gate. A busy database pool returns a database error. The service confirms results after outer commit and reconciles an unknown commit through independent observation. Publication callbacks receive provisional IDs and must propagate failures in their own domain checks. Nested queue admissions veto the surrounding batch. [Owned PostgreSQL batch tests](../test/queue_batch/test_batch.py)

Run the worker separately under the dedicated `framework_worker` login in `FRAMEWORK_QUEUE_WORKER_DATABASE_URL`, with the same local environment and private socket requirements.

Agents can retrieve the output contract for a registered queue command offline with
`framework-demo schema --operation queue:work --json`. The same lookup accepts
`queue:submit`, `queue:status` and `queue:prune`. After a submit reports
`commit_unknown`, query status with the original operation ID, mode and delay.
The `committed_pruned` result preserves receipt evidence after retention removes
the job. [Submission and status](queue-submission-output-v3.schema.json) · [Worker summary](queue-work-output-v4.schema.json) · [Pruning result](queue-prune-output-v3.schema.json). The current versions add `grant_invalid` ("Grants apply only in production", for a `--grant` in development or test; see [grants](grants.md)) to the `audit_unavailable` error of the [operator audit](audit.md#audited-demo-commands). Queue commands take no operator grant in production; they keep their `production_guard` refusal. Earlier versions describe older binaries and are frozen: submission [v1](queue-submission-output-v1.schema.json) and [v2](queue-submission-output-v2.schema.json), worker [v1](queue-work-output-v1.schema.json), [v2](queue-work-output-v2.schema.json) and [v3](queue-work-output-v3.schema.json), pruning [v1](queue-prune-output-v1.schema.json) and [v2](queue-prune-output-v2.schema.json)

```sh
framework-demo queue:work --slots 2 --max-jobs 100 --max-seconds 60 --json
```

The defaults shown above apply with no flags. The respective maxima are 4 concurrent slots, 1,000 selected jobs and 3,600 seconds. The result reports aggregate counts for selection, successful and rejected handling, release, terminalization at claim, lost ownership, unknowns, errors and contained handler failures (`failed`). Check these counts and the `stop` reason even when the envelope is `ok`. A handler exception other than cancellation, interruption, out-of-memory or stack overflow (including those inside `Eio.Exn.Multiple` or `Fun.Finally_raised`) is contained to its job: the attempt is reported `failed`, its lease is abandoned, and the existing lease expiry and three-attempt accounting decide the retry or exhaustion. Other jobs keep running. Each settled attempt is counted once: an attempt whose commit outcome is unknown, whose ownership check failed or whose lease was lost is counted in `unknown`, `errors` or `lost` even if its handler then raised, so `failed` counts only contained attempts that still held their lease. The eighth contained failure in one run stops admissions with `handler_failures`. A deterministic misconfiguration that raises on every attempt, such as a duplicate provider, therefore consumes one attempt on each of up to eight jobs per run (plus any already running in other slots) rather than stopping after the first. An ordinary exception raised before the handler is entered, for example by the start lifecycle report, is contained in the same way but has no `failed` lifecycle record. Handler side effects are not made idempotent by this. Version 2 of the worker summary adds `failed` and `handler_failures`. The response envelope still has `schema_version: 1`, and `queue-work-output-v1` remains available by its exact name for older binaries. A second concurrent dispatcher in one process reports `already_running`. SIGINT or SIGTERM requests a bounded cooperative drain. Retryable work can be delivered again. The local receipt is keyed to the original work item. A per-operation `queue:status` observation distinguishes processing state from receipt evidence.

A worker that selects a job whose locked identity or stored state is inconsistent, or whose body fails typed decoding, stops with `repair_required`, one selected ticket and one error for that row. This is a completed run with exit 0 and an `ok` envelope. The worker retains the job without changing its attempt, invoking the handler or processing later candidates. Inspect the underlying data through separately authorized maintenance before starting another run. Connection, permission and lock failures retain their database error classification. A readable job with an unknown enum payload follows the existing quarantine transition.

For separately authorized inspection, use the `framework_maintenance` login in
`FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL` within development or test.

```sh
framework-demo queue:failed --limit 8 --json
framework-demo schema queue-failed-output-v1 --json
```

The command reads retained rejections, exhausted attempts and quarantines on
the primary in a read-only transaction. It lists job IDs in descending order and
returns up to 32 entries. Pass a non-null `next_before` value as `--before ID`
on the next call. Each call observes current retained rows. A concurrent
prune can remove a job before the next page.

The response contains the job ID, fixed failure category, attempts used and
failure and retention timestamps in epoch milliseconds. The job name and
version come from an exact match in the compiled registry. An unregistered
declaration yields `job: null`. The query excludes payloads, operation keys,
trace identifiers, lock slots and receipts. Inconsistent lifecycle metadata
yields a fixed `repair_required` error without a partial page. Inspection
does not retry or prune jobs. [Failed-job schema](queue-failed-output-v1.schema.json)

For separately authorized retention, set `FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL` to the `framework_maintenance` login under the same local socket policy. Run `framework-demo queue:prune --limit 8 --json` to examine the oldest eligible terminal jobs and prune up to eight, one transaction per job. The default limit is 32 and the accepted range is 1–32. Each confirmed deletion records the original job ID on its retained work item and returns one capacity slot.

A completed retention run returns an `ok` envelope with `pruned` (confirmed deletions only) and `stop`. Inspect both fields, including when the process exits 0. Normal stops are `empty` and `limit`. A missing adapter yields `retention_blocked`; inconsistent evidence yields `repair_required`. Both stop at the oldest affected row. `unavailable` and `indeterminate` stop further attempts. An indeterminate transaction may have committed. Inspect current evidence independently before any further operator action.

### Retry a retained exhausted work item

The demo supports explicit retry of its own retained, exhausted work item
when it has no receipt. Use the failed job ID from `queue:failed` and choose
a fresh 32-character lowercase hexadecimal operation ID. Configure
`FRAMEWORK_QUEUE_RETRY_DATABASE_URL` with the dedicated private-socket
`framework_queue_retry` login. Apply the separately reviewed
[retry grants](../config/postgresql/queue-retry-grants.sql) after migration.

```sh
framework-demo queue:retry --job-id "$FAILED_ID" --operation-id "$RETRY_ID" --json
framework-demo queue:retry-status --job-id "$FAILED_ID" --operation-id "$RETRY_ID" --json
```

A retry reconstructs the typed intent from the retained work item. It
creates a distinct immediate job with a new work item and appends lineage
in the same capacity-gated transaction. The original terminal job and
receipt history remain unchanged. Rejections, quarantines, unregistered
jobs and exhausted jobs with an existing receipt are ineligible. The same
source and operation ID observe the recorded target, and a different
pair conflicts if either identifier is already linked. Status reads
current lineage on the primary without reading payload, mode, operation
keys from a job row or receipt contents. It records submission and does
not certify successful execution.

After `commit_unknown`, inspect the same pair with `queue:retry-status` on a
fresh connection before authorizing another action. `recorded` identifies
the committed target job. `not_observed` describes only the current
observation. No worker or command automatically replays an uncertain
commit. [Retry result schema](queue-retry-output-v2.schema.json) (adds `audit_unavailable`; [v1](queue-retry-output-v1.schema.json) for older binaries)

Lineage has 4,096 database-enforced slots and no automatic eviction. With
separate authorization and the existing maintenance login, use
`queue:forget-retry --job-id "$FAILED_ID" --operation-id "$RETRY_ID" --json`
to retire the exact pair after at least seven days and confirmed pruning
of both queue rows. Both work-item pruning markers must agree with their
retained identities, and both queue rows must be absent. A forgotten
record restores a slot. Its work-item operation IDs stay reserved, and
the pruned source is no longer eligible. Status can report only
`not_observed` once the lineage is retired. Retain any independently
authorized audit evidence before forgetting it. Reconcile an uncertain forget through
a separately authorized retry login because the status command uses that role.
The maintenance credential can delete lineage directly through SQL. Restrict its
use to reviewed maintenance code to enforce the age and pruning checks.

Reapply the retry grant script as the migration owner when upgrading an
existing retry login. It replaces the old table-wide grants with named column
grants in one transaction. Checking a prior submission requires access to its
payload and a row lock. Keep this credential in reviewed operator code.


## Operator status

`ops:status --json` (`database_read`) reports one bounded snapshot for an
operator. It connects as a dedicated login, `framework_monitor`, through
`FRAMEWORK_MONITOR_DATABASE_URL` on a private Unix socket (database TCP fails
closed, and another login name is refused as `invalid_configuration`). It is a
read: it changes no queue or application row and needs no `--force` in
production. In production `framework-demo` requires a bounded `read` operator
grant (`--grant FILE`, at most 1024 uses within 24 hours; see
[grants](grants.md)) and the audit writer login and seed beside the monitor
login, and each run appends an audited intent and outcome to the audit store
and records one grant use. The snapshot is taken after its own intent, so a
granted production `ops:status` normally reports `unresolved_intents` of at
least 1: alert on a value above 1, or on a value that stays above the number
of concurrent runs, not on 1 itself. An invalid `FRAMEWORK_ENV` is refused as
`invalid_environment` before any session.
The output follows the [status schema](ops-status-output-v3.schema.json) (the
v1 and v2 documents stay published but are frozen):

- `database_time_ms`: the database clock, read once for the snapshot.
- `queue.waiting`: jobs in the waiting phase, due or delayed.
- `queue.leased` and `queue.expired_leases`: leased jobs before and after
  their lease expiry (the two do not overlap).
- `queue.failed`: retained rejected, exhausted or quarantined jobs, the
  rows `queue:failed` pages.
- `queue.oldest_waiting_ms`: database time minus the earliest availability of
  a due waiting job, or `null` when no waiting job is due.
- `audit`: `null` when the audit tables are absent (the [audit
  store](audit.md#installing-the-store) is not installed). An incomplete
  installation, whose tables exist but whose install entry was not recorded,
  shows `head_position` 0; `audit:verify` reports it as
  `audit_install_missing`. Otherwise `head_position`, `capacity`, `remaining`
  and `unresolved_intents`. An intent is resolved by a later outcome entry
  with the same trace, because every entry of one invocation carries that
  invocation's trace. An intent left by a killed process, or whose outcome
  append failed, stays unresolved.

Every value comes from one repeatable-read, read-only transaction of fixed
aggregate queries under the configured statement timeout
(`Postgres.Monitor_adapter`). Create `framework_monitor` as a login that is a
member of no role, grant it `CONNECT`, and apply
[`monitor-grants.sql`](../config/postgresql/monitor-grants.sql) as the
migration owner. Apply the file again after `audit:install`; it adds the
audit column grants only when the audit store exists. The grants are column
grants only: `fw_jobs (state, next_ms)`, `fw_audit_head (position,
capacity)` and `fw_audit_entry (position, phase, trace)`. The login reads no
payload, operation key, job name or trace column of the queue, no trace table
and no audit signature, login, operation, outcome, code or key column.

Before reading, the transaction checks that the session login is
`framework_monitor` acting as itself and holds exactly these grants. It
refuses with `unsafe_database_role` (exit 4) when the login holds anything
more or less: any other table, column or sequence privilege on a relation in a
non-system schema, a grant option, a missing column grant (including the audit
columns once the store exists), membership in any role (also `NOINHERIT`,
`INHERIT FALSE` and predefined roles such as `pg_read_all_data`), `EXECUTE` on
a `SECURITY DEFINER` function outside `pg_catalog` and `information_schema`,
`CREATE` on or ownership of a schema outside the system schemas, ownership of
a large object, any large-object privilege granted to the login or to
`PUBLIC`, `lo_compat_privileges` on, or `USAGE` on a foreign-data wrapper or
foreign server. These are the audit logins' checks, after the generic runtime
role check. As there, the check is a hygiene guard, not containment, and an
extension that grants `SELECT` to `PUBLIC` in a non-system schema makes the
login refused. Privileges in other databases of the cluster are not checked,
and PostgreSQL lets any login create new large objects, which no grant
controls. A stored head outside `0 <= head_position <= capacity <= 1048576`
(the audit store's maximum capacity) is refused as `operation_failed`, even if
the table owner has dropped the check constraint. Revoking a table-level
privilege in PostgreSQL also revokes that privilege's column grants, so
reapply the grants file after such a change. Other errors are
`missing_configuration`, `invalid_configuration` and `operation_failed`.
[Monitoring tests](../test/monitoring/test_monitoring.py)

## Console workflow

These commands use the existing local opam switch. Provide the two URLs via your environment; explicitly set `FRAMEWORK_ENV=development` for local work. An unset environment is treated as production. Production mutations require `--force`; status and previews remain read-only. A forced production write, such as `migrate --force` or `notes:create --force`, also requires the [operator audit](audit.md#audited-demo-commands): without it the demo refuses with `audit_unavailable` (exit 4) before any effect. Install the audit store once with `audit:install --force` before the first audited production migrate ([installation](audit.md#installing-the-store)). Dry runs, refused writes without `--force`, reads and `make:*` generators do not use the audit.

```sh
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate:status --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate --pretend --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- notes:create 'Hello from OCaml' --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- notes:list --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- notes:find 1 --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- notes:update 1 'Updated' --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- notes:delete 1 --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate:rollback --pretend --json
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate:rollback --step 1 --json
```

A compiled migration can rename a table with `Schema.rename_table old_table ~to_:new_table`. To rename a column, define both column descriptors on the table as it exists at that step and call `Schema.rename_column old_column ~to_:new_column`. Both descriptors must have the same OCaml value type, SQL type, nullability and bounds. Reverse the actions in the down migration. A direct rename changes the name immediately for all clients, so coordinate deployment with applications that still use the old name.

To introduce a required field across releases, add it as nullable, deploy writers that populate it, retire older writers, then backfill remaining nulls. Register `Schema.set_not_null optional ~to_:required` in a later migration. Both descriptors must name the same table and column and agree on the underlying scalar, including text bounds. Plan for the ACCESS EXCLUSIVE table lock during tightening. An active reader or writer can delay that lock until the configured lock timeout. PostgreSQL checks the stored rows when enforcing the constraint. A remaining null causes the migration to fail and stay pending. A down migration can use `Schema.drop_not_null required ~to_:optional` to accept older writes again.

For a PostgreSQL integer column that may outgrow its 32-bit range, define it with `Sql_type.int32`, which uses PostgreSQL `INTEGER`. The existing `Sql_type.int` and `Sql_type.int64` descriptors both use `BIGINT`. In a new migration, use `Schema.widen_integer before ~to_:after` with the `int32` and `int64` descriptors for the same required column. For a nullable column, use `Schema.widen_optional_integer` with the corresponding option descriptors. The operation checks the live type and nullability under an ACCESS EXCLUSIVE lock and requires a standalone ordinary table and a non-generated, non-identity column. PostgreSQL performs the lossless widening and preserves compatible defaults and constraints. Incompatible dependencies can block it and leave the migration pending.

Disposable PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0 passed the integer widening and JSONB GIN fixtures. The widening fixture checks defaults, uniqueness, nullability, lock contention and transaction rollback. The GIN fixture checks bound-query plans and index identity during rollback. [Migration fixture](../test/test_migrations.ml) · [GIN fixture](../test/jsonb_index/test_gin.py)

Coordinate the migration with the repository deployment. New readers and writers use the `int64` descriptor, and old readers must be retired before writing values outside the 32-bit range. Plan for the lock and table rewrite on existing data. An irreversible widening can use `~down:None`. A new migration can instead declare a guarded rollback with `Schema.narrow_integer wide ~to_:narrow` or `Schema.narrow_optional_integer` for the nullable pair. PostgreSQL checks each stored value during conversion under the exclusive table lock. The signed 32-bit limits are inclusive, and nullable columns retain NULL. An out-of-range value aborts the transaction, including earlier actions in that migration, and the ledger keeps the widening applied.

A narrowing action requires a column with no default. If the widened column has a default, drop it and declare the intended typed replacement in the same down migration, for example `[Schema.Default.drop wide; Schema.narrow_integer wide ~to_:narrow; Schema.Default.set narrow 7l]`. This avoids carrying a BIGINT default expression into future INTEGER writes. Retire incompatible writers before rollback and leave already applied migration definitions intact.

After deploying readers and writers that no longer use a column, a later migration can remove it with `Schema.drop_column column`. The descriptor supplies the table and column names. PostgreSQL uses `RESTRICT`, so a dependent view or foreign key from another table blocks removal and the migration stays pending. PostgreSQL removes the stored values and any indexes or table constraints on the same table that involve the column, including composite indexes and multi-column unique constraints. Review the effect on the surviving columns before applying the migration. Use `~down:None` when those values cannot be restored.

To enforce uniqueness across columns, use `Schema.Unique.make ~name:"project_tag_key" project [Field tag]` with the `Schema.Unique` constructors in scope. Register `Unique.add key` and `Unique.drop key` as the up and down actions. The declaration checks that all columns belong to one table and appear only once. By default PostgreSQL allows repeated keys that include NULL. Pass ``~nulls:`Not_distinct`` to treat matching NULLs as equal. Installation checks existing rows. A conflict leaves the migration pending. Dropping the constraint uses `RESTRICT`, so remove dependent foreign keys in an earlier migration before rolling back a referenced key.

For an existing table, declare a named foreign key with `Schema.Foreign_key.required` or `optional`. The child descriptor determines its table and the parent descriptor identifies the referenced key. `Foreign_key.add fk` validates existing rows during installation. To stage a backfill, register ``Foreign_key.add ~validation:`After_backfill fk`` in one migration. PostgreSQL then checks new references while existing rows await validation. Repair any historical orphan rows before registering `Foreign_key.validate fk` in a later migration. A failed validation leaves the earlier constraint installed. Use `Foreign_key.drop fk` in the installation migration’s down actions.

To reference a composite unique key, declare its parent with `Schema.Unique.make` and install the unique constraint first. Pair each child column with its parent in key order using `Schema.Foreign_key.pair`. Use `optional_child` for a nullable child pointing to a required parent, or `optional_parent` for the reverse. Pass the pairs to `Foreign_key.composite ~name ~parent first rest`. Each pair checks the scalar type and its bounds. The declaration checks the ordered parent descriptors against the supplied key and checks for distinct columns of one child table. PostgreSQL resolves the referenced columns to an eligible unique constraint or index during installation. The same add, validate and drop actions work for both single and composite references. PostgreSQL uses MATCH SIMPLE, so a child row with any NULL component can be stored without a corresponding parent. Parent updates and deletes default to RESTRICT.

Named foreign keys support a PostgreSQL check-timing policy. `Foreign_key.add fk` retains the released `NOT DEFERRABLE` policy. Use `Foreign_key.add_with_timing ~timing:Initially_deferred fk` to allow a transaction to insert children before their parent and check the reference at commit. `Initially_immediate` enables deferral but checks each statement by default. `Foreign_key.set_timing fk Initially_deferred` alters an existing constraint in place. Its down action can restore `Initially_immediate` or `Not_deferrable` according to the earlier declaration. Timing applies to single and composite child references. Keys using the default parent actions keep immediate `RESTRICT` on deletes and updates. Historical row validation remains independent and can be staged with the existing `After_backfill` option. [PostgreSQL foreign keys](https://www.postgresql.org/docs/18/sql-createtable.html), [ALTER CONSTRAINT](https://www.postgresql.org/docs/18/sql-altertable.html).

To select referential actions on a named key, use `Foreign_key.with_actions ~on_delete ~on_update fk` and install the resulting definition. For example, `Foreign_key.with_actions ~on_delete:Set_null ~on_update:Cascade fk` clears an optional child reference on deletion and keeps it attached across a parent key update. Each operation accepts the following policies.

| Policy | Effect on matching child rows |
| --- | --- |
| `Restrict` | Reject the referenced parent delete or key update immediately. |
| `No_action` | Check referential integrity at the configured constraint check time. A deferred check permits repair before commit. |
| `Cascade` | Delete matching children on parent delete, or copy changed parent key values into them on update. |
| `Set_null` | Clear the entire child key. The declaration requires a nullable descriptor for every child column. |
| `Set_default` | Assign each child key column its database default. The resulting value must satisfy nullability, foreign keys and other constraints. |

The first four policies correspond to Laravel's named foreign-key update and delete modifiers. PostgreSQL also supports `SET DEFAULT`. Compound declarations apply the policy to the entire ordered child key. [Laravel foreign key constraints](https://laravel.com/php/docs/13.x/migrations#foreign-key-constraints), [PostgreSQL referential actions](https://www.postgresql.org/docs/18/sql-createtable.html).

Review parent write grants together with the dependent data an action can modify. PostgreSQL propagates an authorized parent operation even when the calling role holds no direct child write grant. Use the default restrictive actions where the child data has a separate authorization boundary. PostgreSQL applies cascades and assignments inside the parent transaction, including while historical validation is pending. Rolling back that transaction restores all its changes.

To change an installed policy, put `Foreign_key.drop old_fk` and the addition of the replacement definition in one migration. Its down actions can reinstall the earlier policy. Previously committed child deletes, rewritten keys, cleared references and default assignments keep their resulting values. Plan any required data recovery separately. [PostgreSQL migration and application test](../test/fk_actions/test_actions.py).

A completed application callback can still have an unresolved reference when the transaction attempts to commit. The transaction adapter conservatively reports `commit_unknown` in that case. Reconcile the application state on the primary through a fresh connection before taking further action. The disposable test observes a rejected commit independently and verifies that both provisional child inserts are absent and the parent key remains absent. [Application transaction fixture](../test/fk_timing/fixture.ml), [PostgreSQL verification](../test/fk_timing/test_timing.py).

Installing a foreign key needs a lock that conflicts with an open writer on the child table. If the configured lock timeout expires, check migration status and schedule another installation attempt after the writer finishes. The separate validation migration can finish while a writer holds an uncommitted insert with a valid parent reference.

Use `migrate:status --pending --json` to list only pending migrations in manifest order.
For deployment checks, `migrate:status --pending=23 --json` returns exit 23 when the list
contains pending migrations and zero when it is empty. The optional value is a decimal
exit code from 0 to 255, written without leading zeros. A successful inspection emits `ok: true` in either case.
Ledger drift, an unknown applied migration, or a database failure still produces an error
envelope and the normal failure exit. The command checks the complete ledger before
filtering and requires the same migration connection as ordinary status.
[Laravel migration status](https://github.com/laravel/framework/blob/13.x/src/Illuminate/Database/Console/Migrations/StatusCommand.php)

With `migrate --step`, each pending migration receives its own batch number. The migration lock covers the entire invocation. Each DDL change commits together with its history record. A later DDL refusal leaves the completed batch numbers visible in `migrate:status`. After resolving the refusal, rerunning applies the pending suffix. Ordinary `migrate` groups pending migrations into one batch. The 27-test migration suite verified this behavior and recovery after a DDL refusal on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. At the 1,024-entry manifest limit, each server applied 1,023 migrations in the first batch and one in the second. The fixture checked every status row, the full reverse-order rollback preview and the return to one pending migration after rolling back the latest batch. [Laravel migration batches](https://laravel.com/php/docs/13.x/migrations#running-migrations)

For a reviewed forward change, run `migrate --expect-version VERSION --expect-checksum SHA256 --pretend --json`. This returns exactly one migration when it is next in the live ledger. Use the same arguments without `--pretend` for a separately authorized write. The runner checks the compiled checksum before connecting and rechecks the next pending version under the migration lock. If another operator has already applied it, execution returns `apply_target_changed` without advancing the following migration. A pin works with or without `--step`. After an uncertain commit, inspect live status and the affected objects through a fresh connection.

Without `--step` or `--expect-version`, rollback selects the latest remaining batch. All selected down definitions are checked before changing anything; an irreversible migration blocks that selection. Each migration's DDL and history change share one transaction. A later failure can leave earlier migrations in a batch committed: inspect status and correct/resume. A lost commit acknowledgement is `commit_unknown`; reconcile history and business state before retrying. No automatic mutation replay occurs.

Agents can read the status, apply and rollback response contract offline with `framework-demo schema migrate-output-v1 --json`. Both the demo and generated application emit this contract. [Migration result schema](migrate-output-v1.schema.json)

For one authorized rollback, use `migrate:rollback --expect-version VERSION --pretend --json` to preview it. Add `--expect-checksum SHA256` to pin the exact definition reviewed in status or offline inspection, and reuse both arguments for execution. A missing version or checksum mismatch fails before the connection opens. Generated applications support the same flags. The runner verifies the latest applied version and its compiled checksum while holding the migration lock and rolls back exactly that migration. An empty ledger or a changed target returns exit 4 and `rollback_target_changed`. An unknown compiled version or a conflicting multi-step count returns exit 2. A known irreversible migration still fails preflight. Restoring and reapplying the same version and checksum creates a new application of that migration, so a version guard alone cannot identify a particular execution.

Each schema change takes a lock on the ledger in a Read Committed transaction before
validating the table and the reviewed history. The lock permits ordinary reads
while it excludes concurrent writes to the ledger. The configured PostgreSQL
lock timeout bounds the wait. The migrator verifies the table identity and the
bounded ordered prefix of positions, versions, checksums and batches before
running the migration. Rollback deletes only the exact row selected from that
prefix. A change to the reviewed prefix causes `apply_target_changed` or
`rollback_target_changed`. Previous migrations committed by a multi-step
command stay committed. The first apply creates a missing ledger within the
transaction that writes its first entry. Snapshot bootstrap creates its own
fresh ledger and holds the new relation through its single transaction.
Schedule independent owner maintenance that changes schemas, privileges or
sequence settings outside deployment and bootstrap operations.

After an uncertain `migrate:rollback --step 1`, open a fresh connection with `migrate:status --json`. Find the version from the original preview and check the affected schema or data against its down actions. Run `migrate:rollback --step 1 --pretend --json` to see which version a new command would select. If the previous rollback committed, that preview can now name an earlier migration. If it aborted, the original version remains recorded as applied and is still eligible for rollback. Investigate the cause and make a fresh operator decision before another mutation. [Rollback recovery test](../test/migration_recovery/test_recovery.py)

### Concurrent B-tree creation

Use `Migrator.Online.plan` with a reviewed `Schema.Index.make` descriptor for a named B-tree on a standalone PostgreSQL table. Keep these plans separate from ordinary migration actions. The demo registers `notes_online_body`. An opted-in generated project registers its own plans in `bootstrap/online_index_plans.ml`. [Generated application](application-skeleton.md#opt-in-concurrent-indexes) The application migration login must own the target table. Continue using a separate runtime login without DDL authority. The demo runs the operation with a 20-second statement timeout and a five-second lock timeout. Deployments needing longer builds can supply reviewed migration timeouts through the typed runner.

```sh
framework-demo migrate:index-plans --json
framework-demo migrate:index notes_online_body --pretend --json
framework-demo migrate:index notes_online_body --expect-checksum "$PLAN_SHA256" --json
framework-demo migrate:index-status notes_online_body --json
```

Migration commands poll the same advisory lock within the configured lock timeout so a waiting command releases its statement snapshot between checks. Preview and status take that lock and report the live catalog and journal without initializing either. Execution requires the exact compiled checksum and the usual explicit `--force` for a production mutation. It commits an intent before issuing one `CREATE INDEX CONCURRENTLY` statement outside a transaction block. After a successful build, it records the verified index OID in a separate transaction. Concurrent writes can continue. PostgreSQL can wait for old writers and snapshots, and concurrent schema changes may conflict. Schedule owner-level schema work through the same operation boundary and avoid independent DDL during the build. A companion connection holds ACCESS SHARE from the final target OID check through confirmation, preventing an uncoordinated table rename or replacement while the build resolves its target. A target changed before the guard is acquired is refused before issuing the build. Regular migrations and snapshots keep their existing transaction and history semantics. [CLI result schema](migrate-index-output-v1.schema.json)

The table lock protects identity while the companion backend remains connected. The runner checks that connection before dispatch, during the build and after PostgreSQL replies. Detected guard loss closes the build connection and reports `commit_unknown`. The online runner requires a PostgreSQL platform that supports `client_connection_check_interval` and enables it before writing intent. PostgreSQL detects the closed client at its interrupt checks, so cancellation is cooperative and can leave a committed or invalid index. An independent guard failure creates a window before detection and cancellation. Keep owner DDL and administrative backend termination out of that window by coordinating schema work and allowing both connections to run through the attempt. Reconcile the result on a fresh connection after any interruption.

The runner verifies a logged, standalone B-tree with the declared uniqueness, key order, PostgreSQL default operator classes and collations, and the database's default tablespace. It excludes partial, expression, covering, temporal, exclusion, constraint-backed and replica identity indexes, custom storage and operator-class options, and recorded clustering. PostgreSQL may retain a physical index after an interrupted build. The journal separately verifies its logged table shape and refuses incoming foreign keys, triggers, rules, external grants or incomplete mutation receipts. Recovery compares the exact attempt, checksum and target OID again in the conditional write.

After an interrupted attempt or `commit_unknown`, obtain a new primary observation through `migrate:index-status`. An `unresolved` receipt means the exact attempt is recorded and the index name is absent. `invalid` means the expected catalog definition exists in an unusable state. `observed` means a usable matching index is visible for the unresolved attempt. PostgreSQL attests to the definition and identity at observation time. A matching definition alone cannot establish which owner action created it. `occupied` reports a name conflict, and `changed` means recorded identity or plan no longer agrees with the catalog. `applied` verifies the recorded OID and expected definition against the current catalog.

A separately authorized reconciliation can record a reviewed OID or clear an unresolved intent when the name is verified absent. Use the exact checksum and attempt ID returned by status. Clearing does not run a build. Authorize a new apply separately. Invalid or unrelated objects need independent owner review. A failed unique build can leave an invalid index that still enforces uniqueness. The framework never drops or rebuilds these objects. The 1,024-entry journal retains confirmed plan identities. Completing a build does not add an ordinary migration entry or a rollback command.

```sh
framework-demo migrate:index-recover notes_online_body --expect-checksum "$PLAN_SHA256" \
  --expect-attempt "$ATTEMPT" --confirm-oid "$INDEX_OID" --json
framework-demo migrate:index-recover notes_online_body --expect-checksum "$PLAN_SHA256" \
  --expect-attempt "$ATTEMPT" --confirm-absent --json
```

The online-index integration suite at `199a89a` passed on disposable PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0 clusters with fsync enabled. Each run checked continued application writes, coordination with a regular migrator, target identity, substituted and invalid indexes, and independent reconciliation after losing the intent, build or confirmation acknowledgement. The 31 ordinary migration tests at `c3cc78f` passed in release mode on the same five server versions. [Online-index fixture](../test/concurrent_index/test_online.py) · [Migration tests](../test/test_migrations.ml)

At revision `68fef8f`, the release online-index workflow also checked guard disconnection and stale journal comparisons on all five server majors. The 33-case migration suite passed on PostgreSQL 19.0. Two further fsync-enabled runs exercised the 1,024-entry limit with per-transaction history checks. [Migration history benchmark](verification/benchmark-migration-history-68fef8f.md)

### Typed B-tree indexes

Use the same `Query.asc` and `Query.desc` values for an index declaration and for the query's `order_by`. The first term determines the public table. Each index has a checked name and 1 through 32 distinct columns from that table.

```ocaml
let entries = Query.table "entries"
let group = Query.column entries "group_id" Sql_type.int64
let rank = Query.column entries "rank" (Sql_type.option Sql_type.int64)
let id = Query.column entries "id" Sql_type.int64
let first = Query.asc group
let rest = [Query.desc rank; Query.asc id]
let by_rank = Schema.Index.make ~name:"entries_by_rank" first rest
let up = [Schema.Index.add by_rank]
let down = Some [Schema.Index.drop by_rank]
```

The generated PostgreSQL B-tree uses each column's default operator class and collation. Ascending places NULL last. Descending places NULL first. A matching query can scan forward or reverse every term in a backward scan. The planner chooses a plan using table statistics and costs. Use `~unique:true` for a unique index with PostgreSQL's default distinct-NULL semantics.

Creation takes the standard transactional index-build lock, which blocks writes to that table until the migration completes. A failed unique build rolls back earlier actions in the migration. `Schema.Index.drop` checks the owning table, ordered key columns, B-tree shape, uniqueness and operator classes before dropping the declared index. It rechecks the index identity under lock. Native `RESTRICT` still refuses a drop while a foreign key or another object depends on the index. Keep schema-wide index names reserved for their declared definitions throughout their lifetime and coordinate manual DDL with migrations. Existing releases keep their original `Schema.create_index` and `Schema.drop_index` declarations and checksums.

To rename a standalone index, declare both names with the same public table, ordered columns, directions and uniqueness. Use the reverse rename as the down action.

```ocaml
let by_priority = Schema.Index.make ~name:"entries_by_priority" first rest
let up = [Schema.Index.rename by_rank ~to_:by_priority]
let down = Some [Schema.Index.rename by_priority ~to_:by_rank]
```

The migration role must own the index or hold the corresponding PostgreSQL ownership rights. The action takes a `SHARE UPDATE EXCLUSIVE` lock on the declared table and checks the live source before renaming. It requires a valid standalone B-tree with the declared keys, default operator classes, null ordering and column collations. It refuses a partial, expression, covering or constraint-owned index. PostgreSQL would also rename the associated primary-key, unique or exclusion constraint when renaming its backing index. Keep those transitions under explicit constraint management. The framework verifies the renamed object's OID within the same transaction. Foreign keys referencing a standalone unique index retain their original dependency. A conflicting destination name aborts the migration, including any earlier rename in that migration. [PostgreSQL ALTER INDEX](https://www.postgresql.org/docs/18/sql-alterindex.html), [stored-data and dependency tests](../test/typed_index/test_index.py).

### Column defaults and named checks

Use `Schema.Default.column column value` when creating or adding a table-owned column. Both the column descriptor and its OCaml value participate in type checking. `Schema.Default.set column value` and `Schema.Default.drop column` change an existing column. Replacing a default affects future inserts that omit the column and updates that explicitly assign `DEFAULT`. Existing stored values keep their previous values. For a nullable column, `Some value` and `None` represent a concrete default and an explicit SQL NULL respectively.

Use `Schema.add_columns table first rest` to expand a table with up to 32 distinct columns in one PostgreSQL statement. Existing rows receive the declared defaults or NULL for nullable columns without defaults. A conflicting column causes PostgreSQL to reject the entire statement.

A migration can retire a group of columns with `Schema.drop_columns label [Schema.Field quantity]`. The first descriptor selects the table. Up to 32 distinct columns of different types can participate. Each drop uses `RESTRICT`. A view depending on any selected column blocks the whole action and leaves the migration ledger unchanged. Successful removal discards the stored values.

```ocaml
open Framework_db

let inventory = Query.table "inventory"
let quantity = Query.column inventory "quantity" Sql_type.int64
let capacity = Query.column inventory "capacity" Sql_type.int64
let limits = Schema.Check.make ~name:"inventory_limits"
    (Schema.Check.and_ (Schema.Check.value quantity Ge 0L)
                       (Schema.Check.columns quantity Le capacity))

let add_quantity = Schema.add_column inventory (Schema.Default.column quantity 0L)
let stage = Schema.Check.add ~validation:`After_backfill limits
let validate = Schema.Check.validate limits
let remove = Schema.Check.drop limits
```

A check can compare a field with a typed value, compare columns of the same table and scalar descriptor, or test an optional column with `is_null` or `is_not_null`. The comparisons are `Eq`, `Ne`, `Lt`, `Le`, `Gt` and `Ge`. Combine predicates with `and_` and `or_` up to 64 leaves and one MiB per expression. A CHECK rejects false. SQL comparisons involving a stored NULL can yield unknown and pass. To require a value, use a non-nullable column or an explicit `is_not_null` condition. Use a NULL test when the intended comparison value is `None`.

By default `Check.add` validates existing rows while installing the named constraint. Staged addition immediately constrains new inserts and updates, including updates to historical rows. Repair historical violations before calling `Check.validate` in a later migration. Encode the intended down actions explicitly. A validation down migration can drop and reinstall the staged constraint in one transaction. A default change can restore the previous default in its down action.

Defaults and CHECK literals are compiled migration data. PostgreSQL stores these definitions and the migration preview displays their SQL, so use nonsecret reviewed values. Query-time values continue to use bound parameters. Numeric, boolean and database-time values use fixed SQL syntax. Text literals must fit their declared byte bounds, contain valid UTF-8 and exclude NUL. The renderer quotes apostrophes, escapes backslashes, and encodes non-ASCII and control characters with explicit PostgreSQL Unicode escapes. Identifiers and operators come from the typed schema API.

### Rolling release qualification

The [overlap fixture](../test/migration_overlap/test_overlap.py) builds three
executables. The legacy application knows only the original columns. The
current application writes the new field and uses nullable or required
projection declarations on the corresponding schema. A separate typed
migration executable applies the reviewed manifest and backfills the
missing values through its owner connection.

The legacy client remains connected as expansion applies. Both application
binaries write using distinct least-privilege roles. An uncommitted legacy
write leaves its row invisible while the current client commits and prevents
tightening until the old transaction completes. The owner backfills the
last nullable row. The old process then arms a write and withholds delivery
until after successful contraction. PostgreSQL refuses that old write and
the current client keeps writing through the same session. The rejected
statement closes the legacy client's connection. After rolling back the
contraction, an explicitly opened legacy connection writes successfully.
The fixture checks row contents, migration status and both backend PIDs to
verify the connection lifetimes.

Both executables are built from their respective fixture modules with the
same framework checkout and driver. This qualifies overlapping application
schema versions. Cross-version framework or driver compatibility requires
separate evidence. The owned gate passed in development on PostgreSQL 15.20
and in release on PostgreSQL 19.0, with fsync and synchronous commit enabled.
Run it using the target PostgreSQL server binaries in `PG_BINDIR`.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release @test/migration_overlap/runtest
```

### Reviewed schema bootstrap for a fresh database

`Framework_migrate.Snapshot.create` takes a stable name, an ascending list of released version/checksum pairs and a list of typed `Schema.action` values. Both lists accept 1 through 1,024 entries. Pin the historical checksums as constants in reviewed source. Each migration checksum covers its up and down definitions. The snapshot has a separate SHA-256 over its name, ordered pins and action SQL. Compare that identity when reviewing a deployment.

The compiled demo registers `demo_initial_six`, through `20261204035959`. It creates the session table with its recipient lock present from the start. The remaining schema and initial policy rows reuse the released typed definitions. The notification, tenant-notes and work-retry migrations remain pending. An operator with separate authorization for the target can preview, bootstrap and inspect the result.

```sh
framework-demo migrate:snapshots --json
framework-demo migrate:bootstrap demo_initial_six --expect-checksum 69887ab15ce2403f365f3dc452eb3825e58ef0051ab3145083721cc1cd850034 --pretend --json
framework-demo migrate:bootstrap demo_initial_six --expect-checksum 69887ab15ce2403f365f3dc452eb3825e58ef0051ab3145083721cc1cd850034 --force --json
framework-demo migrate:status --json
```

The offline catalog lists each registered snapshot in name order, its SHA-256, cutoff version, migration and action counts, and whether its historical pins match the compiled manifest. The optional `--expect-checksum` applies to preview and execution. A mismatch returns exit 4 with `snapshot_identity_changed` before opening a database connection.

Configure `FRAMEWORK_MIGRATION_DATABASE_URL` with the dedicated migration credential and private socket. The default production guard requires `--force` for the write. Preview acquires the migration advisory lock, verifies the pins and target, and returns the compiled DDL and seed actions. A successful write returns the same snapshot name, checksum, cutoff and counts. Normal `migrate` subsequently applies the remaining migrations. Existing installations continue through normal migration history.

Provision a dedicated target as described above and keep it exclusively reserved for this procedure. The migration login must own `public`. Admission requires precisely the standard `pg_catalog`, `pg_toast`, `information_schema` and empty `public` namespaces, with no `framework_internal` namespace. A PostgreSQL catalog dependency on `public` blocks admission, including a relation, function, type or per-schema default ACL. The gate also rejects event triggers, extensions other than the standard `plpgsql`, publications, subscriptions for this database, foreign data wrappers and servers, large objects, extra procedural languages, transforms, and user-allocated casts and access methods. For the last two catalogs the supported PostgreSQL majors reserve OIDs below 16,384 for initialization. Use a freshly provisioned database from the trusted server template. The checks cover application-target admission. The server binaries, the contents of system schemas, built-in definitions and server provisioning are trusted. Provision and review cluster roles, database settings, locale, schema grants and default privileges separately. The migration lock serializes framework migration operations. Administrators must exclude independent DDL, grant changes and privileged database modifications throughout preview and application.

Bootstrap rechecks the compiled prefix and target for the actual write. A single transaction creates the protected ledger, runs the snapshot actions and records each pinned historical entry in order as batch 1. A failed action rolls back the new schema, seeds and ledger together. A later bootstrap on a populated target returns `snapshot_target_not_empty`. A contender that times out waiting for the advisory lock receives `database_timeout`. Historical checksum or ordering disagreement returns `snapshot_mismatch` before any database effects. After `commit_unknown`, stop and read `migrate:status --json` through a fresh connection to the same primary. Confirm the prefix and application state before authorizing any new action.

A checksum identifies the reviewed source. Establish equivalence to full replay for each registered snapshot. The disposable qualification independently compares the two paths on separate databases. It checks relation owners and ACLs, ordered columns and defaults, keys, indexes, sequences, policies, all public table rows, and ordered ledger positions, checksums and batches. PostgreSQL allocates object OIDs and ledger timestamps independently. A six-release replay followed by a separate three-release upgrade has the same batch boundary as bootstrap followed by that upgrade. A single nine-release replay places all nine entries in batch 1. Its schema, seed data, ledger positions, versions and checksums match the two-stage installation. Its batch-level rollback selects a different set of migrations. A separate 129-migration history is replaced by two typed actions and exercised through a later reversible migration. Additional application-specific triggers, grants, functions and data invariants need their own comparison when present.

The release fixture passed serially on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. The harness checked each server’s reported version on its own private socket. The tested `demo_initial_six` snapshot SHA-256 is `69887ab15ce2403f365f3dc452eb3825e58ef0051ab3145083721cc1cd850034`. The acknowledgment-loss case discards the successful COMMIT response and independently reads all six ledger entries from the running primary. [Qualification fixture](../test/migration_snapshot/test_bootstrap.py)

### Register a generated migration in the demo

From the project root in the local opam switch, generate a migration with an explicit version later than the last manifest entry.

```sh
dune exec framework-demo -- make:migration:preview create_widgets --migration-version 20261204060001 --json
dune exec framework-demo -- make:migration create_widgets --migration-version 20261204060001 --json
```

Agents can discover `make:migration:preview` as an offline read. Its JSON data contains the proposed path, version, exact source and next actions. Pass the same name and version to `make:migration` to create the reviewed file. The preview needs neither a workspace migration directory nor a configured database. Exclusive creation checks the destination when writing.

Review `database/migrations/m20261204060001_create_widgets.ml`. The template uses the migration name for the table. For this example set `let table = Query.table "widgets"` and review the identity column and the down action that drops the table.

In `examples/demo/dune`, add this top-level stanza so Dune copies precisely the reviewed source into the demo build directory.

```lisp
(copy_files ../../database/migrations/m20261204060001_create_widgets.ml)
```

Append `m20261204060001_create_widgets` to the existing `modules` field of the `demo_data` library. Preserve every existing module.

In `examples/demo/app_migrations.ml`, append the following entry immediately before the closing bracket of `manifest`. The registered migration immediately preceding it is `M20261204060000_create_work_retries.migration`.

```ocaml
  M20261204060001_create_widgets.migration;
```

Add the reviewed source path to the compiled-migrations entry in `config/trusted-modules.md`. In `config/demo-boundary.json`, add the following reviewed entry to `external_migrations`.

```json
{"source":"database/migrations/m20261204060001_create_widgets.ml","destination":"m20261204060001_create_widgets.ml"}
```

Compute `shasum -a 256 examples/demo/dune` after reviewing both stanza edits and replace its digest in `configuration`. Each copied migration requires its own source and destination. Build the registered demo, exercise its repository against a disposable cluster, and preview the manifest against another fresh cluster.

```sh
dune build examples/demo/main.exe test/test_repository.exe config/http-boundary/demo-boundary.checked
python3 test/with_postgres.py _build/default/test/test_repository.exe
python3 test/with_postgres.py _build/default/examples/demo/main.exe migrate --pretend --json
```

The preview should list the nine default migrations followed by `create_widgets`, with a `CREATE TABLE` action for `"public"."widgets"`. When changing the demo manifest, update the discovery snapshot and `test/test_database_cli.py` with the expected migration lifecycle. Run the full project checks before applying a reviewed migration to an application database.

Without an explicit version, the generator uses a 14-digit UTC timestamp. Two generations in one second may need distinct explicit versions. The generator creates files exclusively under `database/migrations` and rejects symlink escapes.

Each migration checksum covers its version, name, up actions and down actions. Add a migration for subsequent changes so existing installations can verify their recorded history. Ordinary migrations execute typed schema actions and their history updates in one transaction per migration. Use the separately registered online index workflow for concurrent B-tree creation and its recovery procedure. [Concurrent B-tree creation](#concurrent-b-tree-creation)

## Repository programming model

See `examples/demo/notes_repository.mli` for the application API and its implementation for reviewed query declarations. `create_input` and `update_input` are distinct opaque types. Their decoders reject unknown/duplicate fields, empty or oversized bodies, and NUL. IDs require positive decimal int64 values.

Query values carry parameter, result and multiplicity types. Columns, assignments, predicates and parameter tuple positions must agree on OCaml value types and scalar descriptors, including byte bounds and nullability; names are validated and quoted; supplied values become bind parameters. This does not prove declarations match the live schema, uniqueness, permissions or authorization: PostgreSQL/runtime tests verify those properties. Every update/delete requires an explicit predicate; `Query.all` is an explicit reviewed bulk operation.

Bootstrap creates a pool, repository and `Postgres.Unit_of_work.manager`. Services compose repository calls with `Unit_of_work.run` and pass the opaque work context to each reviewed repository. One pinned connection runs the service transaction at explicit Read Committed isolation. Each statement sees changes committed by other transactions before that statement begins. Standalone typed mutations, explicit `Postgres.transaction` calls and migrations use the configured PostgreSQL isolation default. Call `Postgres.transaction_at` to select Read Committed, Repeatable Read or Serializable for one explicit transaction. The adapter invokes the callback at most once. A server-confirmed serialization conflict returns `Conflict`, including at commit. A lost commit acknowledgment returns `Commit_unknown` and requires reconciliation. Standalone mutations decode their results before commit.

`Postgres.Retry.run ~pool ~isolation ~max_attempts` opts a standalone runtime transaction into one to three attempts. Each callback invocation receives a fresh session. Keep business effects inside that transaction and send messages, publish local events or perform other external effects only after a successful return. An aborted attempt can consume generated sequence IDs. PostgreSQL must explicitly report a serialization failure (40001) or a deadlock (40P01) on that attempt before another invocation is eligible. Exhaustion reports the exact cause and attempt count. Constraint errors, caller errors, timeouts and uncertain commits end the operation. Reconcile an uncertain commit through an independent observation. The adapter propagates exceptions and cancellation. [Owned PostgreSQL retry tests](../test/transaction_retry/test_retry.py)

A repository joins through `Postgres.in_work` or `Postgres.Work.with_access`. Each callback receives a fresh session view or opaque typed executor that expires when its callback exits, including on exception or cancellation. Successive joins share the same transaction. Work closes when the service callback exits, before the adapter starts COMMIT or ROLLBACK. An unfinished join or outstanding database call at scope exit forces rollback. The adapter drains its own pending I/O independently of suspended callback code.

A closed view, a different pool or a foreign domain returns `Closed` before business I/O or callback entry. A live nested transaction or same-manager nested service run returns `Nested_transaction`. Same-domain overlapping joins return `Concurrent_use` and mark the transaction for rollback. An operational error or exception in a `Work.with_access` callback also prevents commit, even if the service catches it. Query failures discard the connection and prevent partial writes.

Defaults are four connections, sixteen waiting callers, two seconds for checkout/statements, one second for locks, five seconds for connection establishment and 64 dynamic prepared statements per connection. A 250 ms allowance lets the client observe server timeouts. Connections and pools belong to one Eio domain. Borrow exit revokes the session, cancels and drains outstanding framework I/O, and discards unfinished transactions. Pool shutdown also revokes checked-out, queued and connecting borrowers. Escaped user callbacks cannot continue using a revoked executor. Ordinary I/O does not need extra domains. Cross-domain use fails closed; hard deadlines for native/DNS calls require OS isolation.

For a multicore listener, `Postgres.Config.partition_runtime ~parts` divides one logical runtime binding before any worker opens its pool. Each worker receives the quotient of each budget, plus one for the first remainder workers in index order. Connections and waiting slots divide independently. Each worker needs at least one connection and may receive zero waiting slots. For example, seven connections and two waiting slots across three workers give 3/1, 2/1 and 2/0. The generated authenticated starter applies this calculation separately to account and owner-notes bindings, preserving each role and its configuration. Spare capacity on one worker cannot serve a checkout on another. Size and test each binding against its own workload. The default database transport continues to require a private Unix socket. [Pool interface](../lib/db/postgres.mli) · [Multicore qualification](verification/http-multicore-2026-12-05.md)

Text defaults to a 4096-byte bound (maximum 65536); returned text is bounded in SQL and checked by the decoder without silent truncation. Required SQL NULLs fail decoding, and nested nullable scalar declarations are rejected. Fixed scalar projections bound both returned values and cast inputs; oversized legacy encodings fail with a fixed diagnostic. Query construction caps selected rows at 1000, result columns at 32, parameter fields at 64 and the conservative result wire budget at 1 MiB. The predicate budget is 64 units. Use `Query.not_ predicate` to negate a group. Each negation consumes one additional unit and preserves SQL NULL as unknown. Each equality, timestamp comparison, and `Query.all` counts once per occurrence. `Query.one_of` checks 1–64 bound values against a required column and charges one leaf per value, including repeated slots. `Query.and_` rejects an oversized conjunction before combining fragments. `Query.select` accepts up to 32 ordering terms, including repeats, and rejects longer lists after inspecting at most 33 list cells. Limits are not a complete CPU/memory proof for arbitrary SQL plans or native allocations. The restricted query set, server timeouts and deployment budgets work together.

### Finite model enums

Declare a repository-local brand and a versioned finite set of labels with `Sql_type.Enum.make`.
`Enum.of_storage` converts a recognized string into an opaque domain value, and
`Enum.to_storage` exposes its canonical persisted label. Use `Enum.scalar` to declare typed
fields, query parameters, and defaults, and `Sql_type.option` for an optional enum. Declarations
support 1–32 distinct labels, versions 1–65,535, and names and labels of 1–64 bytes made from
lowercase ASCII letters, digits, and underscores.

```ocaml
type publishing
let publishing : publishing Sql_type.Enum.t =
  Result.get_ok (Sql_type.Enum.make ~name:"publishing" ~version:1 "draft" ["published"])
let articles = Query.table "articles"
let status = Query.column articles "status" (Sql_type.Enum.scalar publishing)
let draft = Result.get_ok (Sql_type.Enum.of_storage publishing "draft")
let status_column = Schema.Default.column status draft
```

New enum columns use bounded TEXT with PostgreSQL's `C` collation and a membership check.
A versioned model receives the typed value in its snapshots and receipts. `Create` still requires
an explicit value, including explicit `None` on optional fields. PostgreSQL defaults apply
when inserts omit the column. An unknown legacy label fails typed decoding. A trigger that
changes a submitted value is detected during receipt verification, and the write rolls back.
Changing a deployed label set requires a reviewed schema migration and a new declaration version.

Portable keyset contexts include the enum name, version, and sorted allowed labels. Encoded
enum positions include the same declaration identity, and resume validates both that identity
and the label. Normal cursor position and filter byte budgets apply, including all nested optional
and paired values. A declaration change invalidates previous tokens. This feature covers
finite canonical text enums and leaves general application-defined casts outside its scope.

### Atomic batch writes

`Query.insert_batch` declares a repeated row of typed insert assignments. `Query.upsert_batch` also declares the conflict columns and the columns that receive the submitted values on a conflict. Conflict columns must be non-null typed columns in the insert assignments, and the update list preserves those keys. Create a matching nondeferrable unique index or constraint in the migration. PostgreSQL infers the arbiter and performs the insert or update in one statement.

`Postgres.insert_batch` and `Postgres.upsert_batch` return the number of affected rows, with a maximum of 64 bound parameters across the batch. A duplicate arbiter key, another violated constraint or a suppressed row rolls back the statement and its transaction. A missing or deferrable arbiter returns `Invalid_config`. Concurrent upserts use PostgreSQL’s unique-index and row locks, and each successful conflicting update applies its own submitted values. The normal transaction contract covers deadlocks, timeouts and uncertain commits. [Tenant-scoped batches](tenant-postgresql.md#tenant-scoped-batches)

`Query.update_batch` declares one typed assignment set for an explicit list of stable keys. `Query.delete_batch` declares the key for the same exact-set contract. The executor verifies a live, immediate, nonpartial unique B-tree on the key, reads and writes only the specified ordinary table, and materializes at most one more candidate than requested. It executes one mutation only when all keys have a distinct match. PostgreSQL locks the target rows during the mutation. The executor compares the returned keys before commit, including when another transaction deletes a candidate or a trigger suppresses a mutation or changes a key.

For an explicitly provisioned partitioned parent, select `` ~target:`Partitioned_parent `` in the batch declaration. PostgreSQL must mark a matching, immediate, nonpartial unique B-tree on the parent valid before the batch can enter its partitions. One exact key set can span multiple partitions. The ordinary target keeps its existing `ONLY` behavior for inherited tables.

Empty batches return zero. Duplicate or out-of-budget inputs return `Invalid_data` before the statement. A nonempty success returns the number of requested keys. Missing, invisible, unverified or changed keys return `Conflict` and roll back the batch. An existing transaction becomes rollback-only after an executed exact-set check fails. [Tenant-scoped batches](tenant-postgresql.md#tenant-scoped-batches)

### Keyset pagination

Declare a page once in reviewed repository code. A non-null sort column and a unique, non-null tie-breaker define a total order. Both columns use the same direction. The database schema must enforce the declared uniqueness. A composite index on equality-filter columns followed by the ordered columns can support the seek efficiently.

```ocaml
let pages = Query.Keyset.select ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field id) ~where:(Query.equal account_id (Query.param Sql_type.int64))
  ~sort:created_at ~tie:(Query.Key.identity id) ~direction:Descending ~size:25

let read_page session account after = Postgres.page ?after session pages account
```

Each call returns `items` and an optional `next`. The adapter asks PostgreSQL for one extra row and returns a continuation only when it observes another row. That continuation records the last returned sort value and key. The next query binds both values and applies a strict lexicographic comparison. Sizes range from 1 through 999. The two ordering fields, returned row, and lookahead row all count toward the existing projection and wire limits.

For two-way navigation within the process, call `Postgres.navigate session layout params`. Its `rows` always follow the declared sort and tie-break direction. Pass `previous` or `following` to the next call as `~cursor`. A backward read seeks strictly before the first row, reads at most one extra row in reverse order, and restores presentation order. The cursor remains usable when its anchor row disappears. Each read sees its transaction's current view, so following a return link after other commits can produce different rows or an empty page. An empty page contains no links. Session, unit-of-work, tenant and primary/standby readers support the same operation. These in-process cursors are opaque and bound to their layout, filter and reader scope.

Keep the same declaration, filter values and execution scope for subsequent calls. A pool shares its cursor scope across leases. A direct connection, a tenant binding and a read router each own a separate scope. A mismatch returns `Invalid_data`. A closed session returns `Closed`. These opaque values live in the running OCaml process. They convey a position. Each operation still needs its normal session, work scope, tenant binding or read route. `Postgres.Read_router.page` defaults to a fresh primary read. A continuation can follow the same router to its standby when the caller explicitly allows lag. That server may see an earlier database state. `Postgres.Tenant.page` supplies the tenant ID and verifies the registered table. `Postgres.Work.page` uses the current lexical unit.

A later read sees the data visible to its transaction. Deleting the cursor row preserves the seek boundary. Inserts behind the boundary are skipped, and new rows ahead may appear. Updating an ordering value can move a row across that boundary. For a stable snapshot, traverse all pages inside one bounded `Repeatable_read` transaction. The notes repository exposes 16-row pages ordered by body and identity. The existing `list` operation retains its 50-row identity order.

### Counted and simple offset pages

Use `Query.Pagination.select` to declare a projection, typed filters, a non-null sort column and a unique tie-breaker. The chosen direction applies to both ordering columns. `Query.Pagination.request ~page ~per_page` accepts page numbers 1 through 10,000 and sizes 1 through 100. Values outside either range return `Invalid_data`. The SQL binds the calculated offset and fetch limit as parameters. The projection may contain up to 30 fields. Each request also checks the one-MiB result budget, including its lookahead or count metadata.

```ocaml
let orders = Query.Pagination.select ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field id) ~where:(Query.equal account_id (Query.param Sql_type.int64))
  ~sort:created_at ~tie:(Query.Key.identity id) ~direction:Descending

let load session account page_number =
  Result.bind (Query.Pagination.request ~page:page_number ~per_page:25)
    (Postgres.paginate session orders account)
```

`Postgres.paginate` returns `total`, `last_page`, and a `page` containing items and navigation metadata. The count and ordered slice come from one statement and share its PostgreSQL snapshot. A requested page past the end returns an empty list and the actual total. An empty dataset has last page 1. An actual row whose projected fields are all NULL remains an item. `Postgres.simple_paginate` fetches at most one extra row to determine `has_more` and omits the count operation. Both forms return the current page and size, a previous page for requests after page 1, and a next page when another page is visible and permitted. At the maximum supported page, `has_more` can be true while `next_page` is absent.

The Work, Tenant and Read_router modules expose both operations through their existing access checks. Tenant scope applies to counts and rows. The read router checks the selected server for each request. Separate requests can observe different database states, so inserts or deletes before an offset can shift later pages. A large offset can require scanning earlier matches, and counting can require scanning all matches. Normal database deadlines apply.

### Numbered page links

Pass the numbered endpoint used by your handler to `Pagination_links.counted_for endpoint result` or `Pagination_links.simple_for endpoint page` in `framework-kit.pagination_links`. Each URL uses the declared path and parameter bounds. For a single link, call `Http.page_link endpoint ~page ~per_page`. A plain GET endpoint fails type checking here. Applications that already hold a canonical local path can use `Pagination_links.counted ~base` and `Pagination_links.simple ~base`. The result carries `first`, `current`, `previous`, `next` and `last`. Feed each available link directly to `View.a`. A simple result omits `last`. A counted result also omits it when its last page exceeds the request limit.

The base must be a canonical local path. Links contain just the decimal `page` and `per_page` parameters, in that order. For example, page 2 of size 25 at `/reports` gives `/reports?page=2&per_page=25`. Declare a receiving route with `Http.public_paged_get ~default_per_page`. Its handler receives a validated `Http.page_input` with `page` and `per_page`. Pass them to `Query.Pagination.request` in the repository and obtain authorized filters independently. A bare GET uses page 1 and the declared size. The unit-input public GET binder continues to ignore query parameters, and protected browser navigation requires its exact canonical path. Keyset continuations remain process-local values. Both `inspect --json` and `routes --json` publish the bounds and defaults for each opted-in public GET. See [route discovery](discovery.md).

## Test-owned admission repository

The installed `framework-auth.admission` repository reserves form and login capacity in separate transactions and table pairs. Both use 60-second windows, 256 retained buckets and a cleanup budget of eight per reservation. Form limits are 120 globally and 20 per peer. Login limits are 60 globally, 12 per peer and five per canonical email. The peer key encodes four direct IPv4 octets as eight lowercase hex digits. The identifier key uses the same canonical ASCII address as the credential repository. A confirmed reservation remains charged if a later business transaction rolls back.

The account-storage fixtures exercise typed exact-key locks, checked database wall time and a bounded admission transaction. The owner/child fixture locks both rows before checking ownership and expiry. The quota fixture runs in a separate test database with a migration-owned gate. The runtime role can read the gate and update its physical count and time floor. Only the migration owner and test administrator can change policy or replace the gate.

Each reservation locks the gate, compares its stored policy, removes a bounded batch of expired rows, locks the requested keys in byte order and samples the database clock again. A confirmed admission charges all dimensions together. A denial can commit maintenance and advance the time floor. Cancelled calls and unknown commit outcomes produce no admission result. The repository never replays a reservation or refunds a charge after a later business rollback.

| Fixture bound | Range |
| --- | --- |
| Configured bucket capacity | 1–4,096 |
| Retained bucket rows | 0 through the configured capacity |
| Configured cleanup budget per reservation or sweep | 1–32 |
| Deleted rows per reservation or sweep | 0 through the configured cleanup budget |
| Dimensions per reservation | 1–3, including the fixed global key |
| Encoded key size | Up to 256 bytes |
| Epoch-aligned window width | 1–2,678,400,000 ms |
| Attempts per dimension per window | 1–1,000,000 |

The physical count includes expired rows awaiting cleanup. Its equality with stored cardinality depends on every writer using the gate, starting from the empty migration seed. Disk space, WAL and dead tuples have separate maintenance requirements. Fixed windows permit bursts across a boundary. The retry value is advisory. An empty store too small for all requested dimensions returns one second, and admission still requires fewer dimensions or a reviewed policy change. Clock checks detect a sampled time below a recorded observation. They cannot detect every unobserved clock change.

Two independent worker processes exercise simultaneous requests in an owned PostgreSQL cluster. With a fixture global limit of 12, 20 requests produced 12 admissions and 8 denials. With one physical slot remaining, two distinct new keys produced one admission. The suite reconciles the physical count with actual rows after these races, bounded cleanup, cancellation and interrupted COMMIT. The account listener uses the reviewed Admission implementation for its fixed form and login policies. Public GET routes can separately bind a PostgreSQL policy that charges the direct IPv4 peer. [Local account checks and recovery](accounts.md) · [Public route rate limits](rate-limit.md)

## Evidence

The [account-storage qualification record](verification/account-storage-2026-12-04.md) records the locked/time-aware repository tests, exact migration compatibility, independent worker races and PostgreSQL 16.16 quota replay. It also records the independently reviewed correction for a compiler-policy false rejection of one permitted service-interface syntax.

`dune runtest --force` starts owned private-socket clusters with separate runtime/migration roles, TCP disabled, private directories and cleanup. It never uses the two application database URLs and fails when server binaries are absent. Tests cover hostile bound values, stored/input bounds, privileges, rollback, cancellation during a blocked query, lost commit acknowledgement, admission, stale sessions/work contexts, escaped work and pool shutdown, warm-role changes, ambient native settings, required/optional NULLs, column/sequence ledger privileges, migration history/drift/batches/locks, repository CRUD, generation, JSON output and policy rejection. The vendored driver's source, license and patch are in `lib/postgresql_driver`; its native exceptions are in `config/trusted-modules.md`.

The CLI's JSON envelope is specified in `docs/cli-output-v1.schema.json`. After argument parsing, exit codes are 0 for success, 2 for input/configuration errors, 3 for the production guard, 4 for database/migration failures and 5 for local I/O/unexpected operational failures. An explicitly selected `migrate:status --pending=CODE` also returns CODE on a successful nonempty pending report. Read the JSON `ok` field to distinguish this result from a failure. Cmdliner reserves its own parsing/help/version behavior, so those responses are not JSON. Agents should branch on `error.code`, tolerate future codes, and never infer success from human text.

Connection startup enforces the dated server security baseline in `Postgres.Config.supported_server_version`: 15.20, 16.16, 17.12, 18.7 or 19.0 minimums. Unknown major versions fail closed. Operators must still track new advisories; these minimums cannot remain current without updates. See the [audit record](dependency-audit.md).

The fixture package has its own migration manifest, runtime login and seed registry. [Fixture seeds](fixture-seeds.md)

## Portable keyset pagination

The `framework-kit.portable_keyset` library wraps a fixed `Query.Keyset` declaration. Trusted bootstrap creates one `Portable_keyset` service with an independent keyring branded by `Portable_keyset.purpose`, a wall clock and a stable dataset generation. Replicas serving the same dataset use the same keys, route, application layout version, TTL and configured PostgreSQL endpoint identity. Give restored or independently operated data a fresh generation. Keep the outgoing key as a previous key for the outstanding TTL during rotation and retire it sooner to invalidate remaining cursors. TTL is 1 to 86,400 seconds. Keep replica clocks synchronized.

Declare a public endpoint with `Http.public_cursor_get` and render each continuation with `Http.cursor_link endpoint token`. Call `Portable_keyset.navigate` to receive optional Previous and Next continuations, or `Portable_keyset.page` for forward-only paging. Next tokens work with both calls, including tokens issued by the earlier forward-only format. Previous tokens authenticate the reverse direction and compiled reverse statement. Serve Previous links after all replicas on the route support `navigate`. The exact path serves the first page. Later requests carry only the optional `cursor` parameter with a bounded canonical encoding. A portable continuation is an authenticated encrypted position tied to its dataset generation, route, layout version, statement shape, ordering, page size, typed filter values and PostgreSQL endpoint. A dedicated tenant reader also binds the tenant ID, login name and PostgreSQL role OID. Dropping and recreating the login invalidates its old cursors, even after the replacement role receives the same tenant grant. The repository must reapply its current authorization and filter inputs for each page. The tenant adapter performs the existing tenant authorization and reads within its scoped transaction.

To qualify a rolling upgrade against actual release executables, run the wire fixture under the disposable database harness. Supply the new executable first and the previous release as the optional issuer. The fixture follows a forward link in each upgrade direction and checks how the older server handles a Previous link.

```sh
python3 -B test/with_postgres.py --owned-tree python3 -B test/portable_keyset/test_wire.py \
  "$CURRENT_CURSOR_FIXTURE" --legacy-server "$PREVIOUS_CURSOR_FIXTURE"
```


Both directions seek using the ordered tuple of the sort column and unique tie-breaker, including when the anchor row has been deleted. Previous reads fetch in reverse and return rows in the declared order. The first window omits Previous and an exhausted forward seek omits Next. Each request reads current committed data. Inserts behind the seek are skipped, updates can move rows across windows, and deletes can empty an issued link. Numbered pages and the existing in-process cursor API have independent contracts. Portable cursors support public repositories, dedicated tenant logins and [shared-login repositories with verified account grants](tenant-postgresql.md#authenticated-portable-pages).

## Text encoding

Private-socket connections set the libpq client encoding to UTF-8. A role default or `PGCLIENTENCODING` setting cannot reinterpret application strings. Bounded text parameters, returned columns and portable cursor values must contain valid UTF-8 and exclude NUL. Limits count bytes. On a legacy SQL_ASCII database, invalid stored text yields `Invalid_data` on read. The integration fixture checks an actual legacy database as well as a UTF-8 database with conflicting client settings.

## Computed projections

Use `Query.Expression.column` to start a typed expression. `coalesce` accepts a nullable expression and a required fallback of the same scalar type and bounds. `lower` uses PostgreSQL’s collation rules, and `char_length` counts characters. Name each result with `Expression.field ~alias`, combine fields with `Expression.pair`, and pass them to `Query.Read.select_expressions`. Filters accept the usual bound parameters. Ordering references source columns even when a projected field has the same label.

Each expression can contain up to 32 nodes from one table. A read can return up to 32 fields, within the existing per-query row and byte limits. The result codec enforces the declared bounds on computed values.

## Correlated reads

Use `Query.Read.select_related` to select outer rows that have a related row (`Exists`) or that lack one (`Absent`). Declare the outer and inner correlation columns with matching scalar descriptors. The inner and outer filters bind positions in the same typed parameter tuple. Each filter resolves only against its own table. Duplicate inner matches produce each outer row once, and NULL correlation keys never match. Ordering and the result limit apply to the outer rows.

For example, this finds the first twenty customer IDs with an open order. The number of matching orders does not affect the page size.

```ocaml
let customers_with_open_orders =
  Query.Read.select_related ~presence:Exists ~outer:customer_id ~inner:order_customer_id
    ~params:(Sql_type.scalar status_type) (Query.field customer_id) ~where:Query.all
    ~inner_where:(Query.equal order_status (Query.param status_type))
    ~order_by:[Query.asc customer_id] ~limit:20
```

Both relations are recorded for authorization. Primary and standby reads require PostgreSQL privileges on both. Single-layout tenant readers allow self-correlation under their existing row policies and reject cross-table declarations.

## Full-text search

Declare the searchable text column once and use the same declaration for its GIN index and repository predicate.

```ocaml
let content = Query.Full_text.required ~config:English body_column
let index = Schema.Full_text_index.make ~name:"articles_body_search" content
let terms = Sql_type.text ~max_bytes:128 ()
let search = Query.Read.select articles ~params:(Sql_type.scalar terms)
    (Query.field article_id)
    ~where:(Query.Full_text.matches content ~mode:All_words (Query.param terms))
    ~order_by:[Query.asc article_id] ~limit:20
```

Register `Schema.Full_text_index.add index` and `Schema.Full_text_index.drop index` in the migration. Rollback checks the owning relation, GIN operator class and exact search expression, then confirms the index identity under lock. Use `Full_text.optional` for a nullable text column. `All_words` requires all recognized terms and `Phrase` respects their order and spacing using the selected PostgreSQL dictionary. `Simple` and `English` select fixed catalog configurations. Both modes parse plain bound input with a maximum declared term length of 256 bytes. An all-stop-word query or a NULL document yields no match. Tenant repositories compose this predicate with their authorized scope as usual. PostgreSQL 15 and 19 selected the generated GIN index for both custom and generic prepared plans on the selective fixture. [Query and plan fixture](../test/full_text/test_search.py)

## JSONB documents and predicates

Use a UTF-8 PostgreSQL database for JSONB text and escaped Unicode input. Declare a JSONB column with `Sql_type.jsonb ~max_bytes ()` and use the scalar in both the column and its typed insert, update, or ordinary comparison parameters. `Jsonb.of_string` admits one bounded UTF-8 JSON value. It preserves input spelling and rejects duplicate object members, decoded NUL, and excessive nesting, width, size or decimal expansion. The global limits are 65,535 input bytes, 16 container levels, 64 entries per container, 1,024 value nodes, 4,096 bytes per decoded string or name, and up to 1,024 digits on each side of the decimal point after applying an exponent. The default column/input bound is 4,096 bytes.

Use `Query.Jsonb.required` or `optional` to supply the JSONB column. `contains` and `contained_by` accept bound JSONB documents and use PostgreSQL containment. `has_key` accepts a bound `Sql_type.json_key` created with `Jsonb.key_of_string` and uses PostgreSQL top-level existence semantics, including matching string array elements. Compose repeated key checks with `Query.and_` and `or_`. SQL NULL and JSON `null` are separate values. Use `Query.is_null` for SQL NULL. Arbitrary JSON paths, JSONPath expressions, and document patch operators remain outside this API.

Use `Schema.Jsonb_index.make ~name ~opclass source` to index a JSONB column from the same required or nullable source used by the query. Register `Schema.Jsonb_index.add index` in the migration and `Schema.Jsonb_index.drop index` in its down plan. `Jsonb_ops` supports `has_key` and `contains`. `Jsonb_path_ops` supports `contains`. PostgreSQL chooses the plan based on the query and statistics. Neither operator class accelerates the framework's reverse `contained_by` predicate. `has_key` uses the indexable PostgreSQL operator with a bound key. Portable continuations issued before the operator change authenticate the same typed layout, filter and scope and can resume through the new operator.

The migration manages one plain column on a standalone ordinary table. It builds the index transactionally and can block writers. Rollback locks the owning table and index, checks the catalog definition and index identity, then drops it with `RESTRICT`. A different table, column, operator class, expression, predicate or set of index options blocks rollback. An independently created index with the same verified definition is structurally equivalent. [PostgreSQL index fixture](../test/jsonb_index/test_gin.py)

A typed migration column checks the size of PostgreSQL’s rendered JSONB. Rendering may change whitespace, member order, or number spelling. A compact input that fits its byte bound can still fail storage when PostgreSQL expands its representation. Typed projections also bound the value returned from legacy tables before decoding it, and decoding enforces the structural limits. JSONB comparison uses PostgreSQL semantics. Cursor filters keep their original validated byte representation, so use the same encoded filter on continuations. The ordinary cursor size budgets also apply to JSONB filters and positions. Versioned model creates and replacements use PostgreSQL JSONB equality to verify their returned business value. The row incarnation, revision, timestamps, and resulting snapshot still receive exact checks. [PostgreSQL fixture](../test/db_jsonb/test_jsonb.py) · [Tenant fixture](../test/tenant/test_tenant.py)

## Bounded joins

Use `Query.Read.inner_join` to read matching pairs from two tables or `Query.Read.left_join` to keep every left row within the final result limit. Supply one equality column from each table with the same scalar descriptor. SQL NULL keys never match. Provide each side's projection and filter separately. The right filter applies before matching, so a left row remains when every candidate on the right fails that filter.

Both filters share the declared parameter tuple. Wrap ordering terms with `Query.Read.Left` or `Query.Read.Right` to choose the input, including for self-joins. The limit of 1 through 1,000 applies after matching and ordering. Add enough ordering terms to distinguish ties when their order matters. The combined projection and decoding budget applies to the final returned rows. A left join returns a pair with an optional right projection. `Some None` for a single nullable right field means that a right row matched and its projected field was NULL.

Public and routed reads use the selected PostgreSQL role's grants for both relations. A dedicated-login or shared-account tenant binding authorizes only its single table, so it permits self-joins under that table's tenant checks and rejects a different right table. Use a registered relation graph for reviewed multi-table tenant relationships. [Join fixture](../test/read_union/test_union.py) · [Physical standby fixture](../test/replica/test_routing.py)

## Combining bounded reads

Use `Query.Read.branch` to declare each single-table projection, predicate, and local row limit. Call `Query.Read.union` to collapse duplicate rows or `union_all` to keep them. Build both branches against the final typed parameter tuple using `Query.left` and `right`. The same position can appear in several branches, including the tenant ID supplied by a verified binding. Branches can use different subsets of positions. The final query verifies that every position is used and that each reference matches its declared scalar.

A union requires two to eight branches. Its branch limits total at most 1,000 candidate rows and its outer limit is 1 through 1,000. Branch projections must have matching scalar descriptors, including nullability and byte bounds. Set comparison and ordering use the underlying PostgreSQL values. Client decoding and the normal wire budget apply to the final projected rows. The first branch supplies the output labels. Use `Query.Read.Asc n` or `Desc n` for ordering by a 1-based output position. Add ordering positions until they distinguish any ties whose order matters to the caller. Without outer ordering, PostgreSQL can return rows in any order.

Public and routed unions can name multiple tables that the selected PostgreSQL role is authorized to read. A single-table tenant binding checks every source relation before execution. Reviewed query adapters use `Query.Adapter.sources` when walking compound statements. The singular `target` accessor only accepts a single source. This API supports column projections from bounded SELECT branches. Aggregate results, existing compound statements, locking reads, and mutations are outside its branch type. [Set query fixture](../test/read_union/test_union.py) · [Physical standby fixture](../test/replica/test_routing.py)

## Extension-backed vector reads

[Optional pgvector provisioning and typed nearest-neighbor reads](postgresql-vector.md) are available through the separate `framework-db-vector` package.

### Physical WAL startup and streaming

Install the optional `framework-db-pq-wal` package on a reviewed operator host to verify a private startup configuration against the durable revocation floor. An approval captures distinct filesystem identities for its local receiver and authority directories. Its installed `--serve-one` command owns a private relay on an already-accepted Unix connection. A trusted listener can supply the PID explicitly. With a version 2 configuration, `--serve-observed` instead looks up the active receiver using a dedicated standby database login. The installed package matched two successive PostgreSQL 19 receivers to their socket peers and replayed committed WAL on both connections. The bounded `--listen-observed` service owns the socket for up to 90 seconds and retains the original directory identities and highest revocation floor across retries. It requires a standby that can already answer the private identity query. These CLI modes connect upstream to `127.0.0.1`. [Startup command and relay qualification](verification/pq-postgres-wal-installed-startup.md)

A reviewed operator can use the separate `serve_private_observed` library entry point for one enrolled private IPv4 pair. It requires a receiver admission policy and an accepted standby Unix socket. Before opening upstream TCP, the owner checks the immutable binding and revocation floor on the authority primary. It checks them again after verifying the upstream PostgreSQL system identity and before starting replication. The v4 server guard checks the socket addresses, service port, client identity and exact HBA rule. The default Kit uses private Unix sockets.

Two containers on a single Linux host exercised this path. A separately authenticated SQL reader held a parameterized query session across durable WAL replay, and a raised floor disconnected the sender. Independent-host deployment and continuous service remain open. [Private pair enrollment and qualification](verification/pq-postgres-private-pair-enrollment.md)

### A database budget for two worker domains

Reviewed startup can call `Postgres.Domain_pools.prepare` with one runtime
configuration, then give the first slot to one worker and the second to the
other. Preparation checks the driver, private socket, server version and live
runtime role and closes its connection before either worker starts. Give each
worker its local Eio environment when calling `Domain_pools.with_pool`. It
opens and checks one connection before invoking the callback and drains the
pool when the callback ends. Each slot permits exactly one claim, including
when startup fails. A new startup attempt needs a fresh pair.

The two slots divide the configured connection and waiting limits, assigning
any odd remainder to the first. For example, three connections and one waiter
give the first worker two connections and one waiter and the second worker one
connection and zero waiters. Each worker enforces its own share even when its
peer is idle. Other pools, processes and independently prepared pairs have
separate budgets. Pass a slot across domains and keep its live pool on the
domain that claimed it.

Cold connects to the framework's statically linked Caqti driver synchronize
its initial cache entry. Waiting for initialization counts toward the ordinary
connection deadline. The ready flag is published after a successful driver
connect, and a cancelled or failed attempt releases the gate. Pair preparation
qualifies the configured address and login at that time. The operator remains
responsible for custody of the private directory and for maintaining the
intended PostgreSQL instance there throughout the worker lifetime.

To exercise the pool pair through a real HTTP application, run
`opam exec --root .opam-root --switch . -- python3 -B test/multicore_notes/check_installed.py --profile release`
with the repository's native build prefixes and PostgreSQL server binaries.
Use `--profile dev` for a development installation. The check stages the
packages in a temporary prefix and compiles a separate consumer with explicit
dependencies. The HTTP application serves public notes through a typed numeric
GET on two POSIX worker domains. Each worker checks out its own runtime pool.
A separate process uses a distinct writer login and a parameterized transaction
to publish an update. The fixture owns the database, rows and both logins.

The control holds a table lock until it observes both readers and the writer
waiting in PostgreSQL, then checks the committed value and counts live backends
after shutdown. Reader HTTP requests have column-level read privileges. This
fixture exercises development/test loopback transport; production HTTP and
general multicore use of account or crypto services require separate qualification.

### Matched HTTP benchmark

The separate `test/multicore_notes/benchmark.py` harness stages one release
consumer and gives both listener modes the same typed public GET, role, fixture
rows and response. The single-domain mode opens two PostgreSQL connections in
one pool. The dual-domain mode opens one connection in each of its two pools.
The ordinary workload has 16 aggregate database waiters and eight clients.
The overload control uses the same eight clients with zero database waiters.
A database pool denial has a fixed 503 body. A database failure uses a different
body and invalidates the sample. The measured workload only reads its
disposable PostgreSQL data.

Build the standard-library-only Go load generator in
`test/http_scaling/loadgen` and pass its path to the benchmark. Use the pinned
local switch and point `PG_BINDIR` at the qualified PostgreSQL server binaries.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/multicore_notes/benchmark.py \
  --loadgen /absolute/path/to/loadgen
```

This runs correctness smoke only. In the zero-wait cases a disposable table
lock holds both backend requests so the load generator must validate a real
overload response from each listener mode. The smoke prints no timing data.

Use `--measure --wait-for-start` for measurements. After the temporary release
stage is ready, enter `measure` on stdin during an isolated timing window.
The default campaign alternates listener order over three paired rounds and
uses 512 warmup requests followed by 4,096 measured requests per sample.
Each sample uses a fresh listener and the same seeded database. Preflight
checks the measured ID, a neighboring row with distinct bytes, and a missing
ID. The Go load generator uses fresh client processes for warmup and
measurement, each pinned to `GOMAXPROCS=2`. It validates
every success or allowed overload response and reports errors separately.
Successful goodput and complete HTTP response throughput use the same elapsed
client interval. Keep-alive uses the normal 16-request and two-second idle
bounds. Report latency percentiles for successful requests and retain all
individual samples, including unexpected failures.

Listener CPU deltas cover its own process after warmup through the measured
client exit, with startup and shutdown included only in the separate lifetime
CPU and peak RSS fields. PostgreSQL CPU, PostgreSQL memory and allocations are
outside these measurements. The counters describe this owned local read
workload and the two pool layouts under test.

[Recorded PostgreSQL 19.0 benchmark and per-round evidence](verification/benchmark-postgres-http-multicore-2026-12-05.md).

For a matched role-plan comparison, pass `--direct-source /absolute/path/to/direct-checkout`
from the Static candidate checkout. Both installed binaries use the normal
one-domain listener with the same 16-waiter database budget. The default is
correctness smoke. Use the same explicit timing-window controls for
measurements. [Bounded role-proof component and plan evidence](verification/postgres-role-proof-components-2026-12-05.md).

[Matched Direct and Static single-domain results](verification/benchmark-postgres-http-role-preparation-2026-12-05.md).
