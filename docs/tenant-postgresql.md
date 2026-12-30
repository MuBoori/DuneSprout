# Shared PostgreSQL tables for tenant-bound services

A deployment binds one tenant to each dedicated PostgreSQL login. Trusted startup resolves a fixed local login and expected durable tenant ID, constructs the repository and injects it into application code. All operations use the primary. Configure PostgreSQL authentication to bind each credential or OS peer identity to its intended SQL login. Socket directory checks establish path ownership and private permissions. An account session, URL segment or request field cannot select a tenant through this repository. Applications that share one login across end-user tenants need a separately authenticated membership authority.

The migration creates `fw_tenants`, `fw_tenant_bindings` and `demo_tenant_notes`. The migration owner allocates a tenant identity, creates its binding to the actual role name and OID, and controls revocation. Several dedicated logins may serve the same tenant. Keep the login, credentials and existing sessions confined to that tenant. Retire old sessions and credentials during a transfer. Role names and internal OIDs alone are unsuitable permanent business identifiers.

## Provisioning

Run migrations with the independent migration role. Provision each login through the deployment's PostgreSQL administration process. The login needs database CONNECT, schema USAGE and the generated grants for its business tables. Use a nonowner login without predefined PostgreSQL role memberships, elevated role attributes, database or schema creation, authority-table writes, TRUNCATE, REFERENCES or trigger management. Keep tenant roles separate from account, queue, migration and general application credentials. PostgreSQL grants database CONNECT to PUBLIC by default. Effective revocation accounts for both PUBLIC and group grants.

The following example uses psql variables set by a trusted operator. Record the durable ID returned by the first statement as the deployment's expected tenant. A binding operation must affect exactly one row.

```sql
INSERT INTO public.fw_tenants DEFAULT VALUES RETURNING id;
INSERT INTO public.fw_tenant_bindings (tenant_id,login_name,login_oid,active,lock_slot)
SELECT :'tenant_id'::bigint, r.rolname, r.oid::bigint, true, 0
FROM pg_catalog.pg_roles AS r WHERE r.rolname = :'tenant_login';
```

Render the grants from the deployed table descriptor and review them before applying them as the migration owner. The lock on its own binding requires UPDATE privilege on the inert `lock_slot` column. The binding policy rejects actual updates, including to that column.

```ocaml
let statements =
  Framework_db.Schema.Tenant_v1.grants ~login:"tenant_alpha" Tenant_notes.layout
  |> List.map Framework_db.Schema.sql
```

Use the `framework-kit.tenant_notes` library for the example. Construct its pool from a fixed `Connection_binding.local_runtime` for the expected login. After authorization, `Tenant_notes.create`, `find`, `list`, `update` and `remove` operate through the bound repository. Lookups for another tenant's IDs return absence and updates/deletes report zero changes. The same business key may exist in different tenants.

## Adding a tenant table

Declare identity and tenant columns with `Schema.Tenant_v1.layout`. List only the business columns that the service may insert or update. Use `tenant_reference` for the durable tenant ID, `unique` for tenant-local business keys, and `reference` for a composite child-to-parent relationship within the same tenant. The parent needs its `protect` actions before the foreign key is created. Add the new table and its `protect` actions to an explicitly registered migration, and render `grants` for each authorized login. Keep global unique business keys and single-column cross-tenant relationships outside this layout. PostgreSQL integrity checks operate independently of row visibility. [PostgreSQL row security](https://www.postgresql.org/docs/15/ddl-rowsecurity.html)

A reviewed repository binds `Postgres.Tenant` to its layout and uses a tenant-parameterized typed query for each operation. The adapter supplies the first parameter from the verified binding. Include that parameter in each row predicate and set it on insertion. The adapter checks the query's target table and expires its access when the owning callback returns. A cross-table operation vetoes the transaction. The database independently applies its restrictive policy to existing rows and to new row values. Additional permissive policies cannot widen this restriction. [PostgreSQL policy semantics](https://www.postgresql.org/docs/15/sql-createpolicy.html)

## Revocation and schema trust

Revoke access with an owner transaction that sets `active = false` on the binding. Each repository transaction locks the matching row FOR SHARE while checking the actual session user, current role OID, expected tenant and effective privileges. Each new scope requires LOGIN and effective database CONNECT, including on an already-open backend. PostgreSQL retains its normal password-expiry rules for the selected authentication method. If the operation obtains the lock first, revocation waits for that operation to end. If revocation obtains it first, the waiting application operation is refused after the commit. PostgreSQL applies RLS independently to direct statements using their snapshots. Use the bound repository when the operation must serialize with revocation. After an uncertain commit, reconcile through an independently authorized read.

Before admitting the primary callback, the adapter checks the binding and catalog,
selects zero rows from the declared table using its granted identity column, and
rechecks the catalog in a fresh Read Committed statement. PostgreSQL holds an
ACCESS SHARE lock on the declared relation through commit or rollback, including
when the callback joins an outer unit of work. Owner DDL requiring ACCESS
EXCLUSIVE on that table waits. If that DDL acquired its lock first, the final
check sees the committed definition. For a partitioned layout the lock targets
the registered parent. Keep the existing operational controls for role grants,
partition membership, and changes to other relations.

A renamed role or a replacement with the former name fails the binding checks. Authorize a replacement only through a fresh administrative decision to update the binding to its current name and OID. Before widening role grants or changing policies, RLS or schema, drain affected workers and active transactions. The binding-row lock serializes changes to that row. Other PostgreSQL catalogs follow their own locking and visibility rules. Revoke unused bindings before recycling roles or restoring a database onto another cluster. Requalify OID bindings during restores.

Each checkout retains the runtime role checks. The tenant transaction also checks the table kind, enabled and forced RLS, the presence and catalog shape of the named restrictive policy, and dangerous effective privileges, including direct and indirect role memberships. The migration owner and deployed policy expressions are trusted. The catalog preflight does not compare expressions with a recorded copy and does not certify arbitrary owner edits, views, triggers or grants outside the reviewed schema. PostgreSQL superusers can bypass RLS. Keep operational administration independent of runtime service principals.

The disposable gate configures separate in-memory SCRAM credentials on its private Unix socket, verifies that one credential cannot authenticate the other login, and exercises two business relations under those logins, own and foreign CRUD, direct database denials, tenant-local uniqueness and parent references, both orders of revocation, pooled checks and role replacement. [Integration fixture](../test/tenant/test_tenant.py)

### Read-only PQ router qualification

A separate installed PostgreSQL 19 fixture composes two independently
certified reader roles for the same tenant through `Postgres.Read_router`.
The actual dedicated-login policies protect typed queries on both physical
endpoints using only reviewed SELECT grants. The standby applies changes
to role bindings when it replays them. Use the primary for access decisions
that depend on a committed revocation. The qualification covers one owned
loopback topology. [Routing and replay evidence](verification/pq-postgres-routing-2026-12-05.md#dedicated-tenant-reader-qualification)

## One shared data login for verified account members

Deployments with account sessions may add `Schema.Shared_tenant_v1` to their own compiled manifest. The existing account and tenant schemas supply `fw_accounts` and `fw_tenants`. Append the actions in `Shared_tenant_v1.authority` once. For each new table, declare a `Tenant_v1.layout`, create its tenant foreign key using `Tenant_v1.tenant_reference`, and append `Shared_tenant_v1.protect layout` in the same migration. The default Kit manifest uses the dedicated-login layout. The shared variant has separate policies and authority records. [Typed migrations](../lib/db/schema.mli)

The operator creates two independently authenticated roles, `framework_tenant_shared` for business data and `framework_tenant_issuer` for verified-account attestations. Both need CONNECT on the same database. Use distinct credentials on its private Unix socket, require PostgreSQL to authenticate the selected login, and keep these credentials in trusted bootstrap. Neither login may own tables, schemas or security-definer functions, hold other role memberships, or change the registered policies, functions, deployment record, grants or memberships. Apply `Shared_tenant_v1.provision` and `Shared_tenant_v1.grants layout` using the migration owner. Provisioning pins both login OIDs. A dropped and recreated role requires deliberate owner-side reauthorization. Copies and restores also require operator requalification of the deployment UUID and both role OIDs. Before serving traffic from an independently operated copy, drain its inherited sessions, reset its sixteen proof slots, give it its own deployment UUID and pin its intended local role OIDs. Control object ownership, migration ordering, default privileges and future grants. Drain active requests before changing role privileges, object ownership, policy definitions or account-service deployment.

The membership operator inserts `(account_id, tenant_id, can_change)` in `fw_shared.members`. A row grants read access for that pair. Setting `can_change` grants change access to a verified change request. Delete the row to revoke membership. Membership updates wait for data transactions that have already obtained that row's share lock. Every fresh request reads its live membership. Global account inactivity, session revocation and expiry remain subject to the account service's final check.

Trusted startup constructs `Account_service.Shared_tenant.bind ~data ~issuer layout` from named local pools using the same canonical socket directory, port spelling and database name. Authenticate the request through `Account_service.Recipient`, targeting the data pool. A reviewed repository invokes `Shared_tenant.read grant binding ~tenant` or `Shared_tenant.change grant binding ~tenant`. Only the requested tenant ID comes from the application. The service recovers the account ID from the verified grant, locks the session and account, checks membership and injects the tenant into typed statements on the registered table. The grant and resulting access are confined to their request, originating fiber and callback. Read access accepts `Query.Read` and change access also accepts writes. Keep the low-level `Postgres.Shared_tenant` binding and the issuer pool inside trusted bootstrap and the account bridge. An operator controlling the issuer credential can make attestations for a live data backend. [Account bridge](../lib/auth/service/account_service.mli)

Before invoking application code, the data transaction checks each registered
layout against the issued proof, current membership, grants, and forced
policies. It acquires an ACCESS SHARE lock on each declared table using its
existing identity-column SELECT grant. It then checks every layout again
under Read Committed. Owner DDL requiring ACCESS EXCLUSIVE on those tables
waits through commit or rollback. A policy change that completes before
the locks are acquired is visible to the final checks.

Relationship reads pin their registered models (one to sixteen), including
models their callback might never query. Relationship changes pin their
declared source, target, and any junction table. Each scope acquires these
locks in qualified table-name order. Partitioned layouts pin their parent.
The operator still coordinates role changes, partition membership, and
objects outside the registered layouts.

Each scope checks out an issuer connection while the account and data transaction remains open. The issuer commits one of sixteen fixed proof slots for the deployment UUID, live data backend PID and full PostgreSQL transaction ID. The issuer confirms that backend's login, database and transaction lock. An attestation authorizes its tenant and mode across all tables protected by the shared policies and granted to the data login. The repository confines its callback to the table in the bound layout and checks every statement’s target. Database policies check the transaction proof, the data login identity and live membership. Both an authorized change grant and a change-enabled membership are required for a mutation. The transaction ID ceases to authorize on commit or rollback, including when the same pooled backend serves another request. Later issuers can reuse completed slots. PostgreSQL reports prepared transactions as in progress and discards sufficiently old completed status information. [PostgreSQL transaction IDs](https://www.postgresql.org/docs/15/functions-info.html#FUNCTIONS-PG-SNAPSHOT)

New work returns Busy when every slot is live or locked. Connection acquisition and lock waits use the existing pool bounds. The account session gate remains locked until the data transaction completes, so callbacks should contain short database operations.

Issuer failure stops the data operation. Loss of its COMMIT acknowledgment returns `Commit_unknown` and rolls back the outer work before the application callback starts. An already committed proof expires with that outer transaction. Data COMMIT uncertainty retains the ordinary database reconciliation contract. The bridge never retries either transaction. Exact deployed policy expressions, function ownership and bodies, normal tables, triggers and grants are migration-owner responsibilities. At use time the bridge checks forced RLS, the four named restrictive policy shapes and critical privileges. [PostgreSQL qualification](../test/shared_tenant/test_shared.py)

The two-table account membership fixture passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0. Each run used its own private cluster, two database identities, distinct SCRAM logins and sixteen concurrently live data transactions. The fixture covers read-only and change memberships, cross-table scope, session and membership revocation, issuer replacement, a failed issuer COMMIT, pooled reuse and denial after the transaction ends. [Qualification fixture](../test/shared_tenant/test_shared.py)

### Authenticated portable pages

A reviewed repository can use `Portable_keyset.shared` with the account bridge binding, its canonical route, a stable policy identifier, the layout version and a fixed `Query.Keyset` layout on the registered table. Call `Portable_keyset.shared_page` for a forward page or `Portable_keyset.shared_navigate` for Previous and Next. Each call requires the current `Account_service.Recipient` read grant and requested tenant. The repository derives the actor and current account generation and credential revision from the locked account. It checks membership, forced row policies and the live session on each request, and revalidates the session before the data transaction commits. An invalid continuation rolls back the paging transaction's session-floor update.

The cursor also binds the read policy, deployment UUID and the role OIDs of the attested data connection and successful issuer. A replacement issuer or data role requires fresh authorization and new cursors. Key rotation can retain prior keys for the outstanding TTL. Cursors for the same account generation and credentials can be resumed through a fresh session for that account. Revocation denies requests while the account, session or membership lacks authority. The cursor remains a position and the current grant supplies the read authority.

The public `Http.public_cursor_get` declaration serves public routes. Place requests for shared-login pages behind the account admission flow that supplies the read grant. Enforce application-specific policies in that flow before invoking the repository. [Portable cursor configuration](postgresql.md#portable-keyset-pagination)


### Tenant-scoped batches

Both tenant batch insert adapters check the compiled insert assignments against the registered table layout before executing. The tenant column must use the injected parameter at slot zero. Each other assignment must use an application parameter and match a declared insert column, including its scalar bounds and nullability. A mismatch marks the transaction for rollback even for an empty batch.

Use `Postgres.Tenant.upsert_batch` inside the dedicated-login binding or `Postgres.Shared_tenant.upsert_batch` inside a verified account change grant. The declaration must put the injected tenant parameter in the tenant column and include that column in its conflict tuple. The registered layout supplies the other permitted insert and update fields. An upsert also checks the tenant on the conflicting row before applying updates. Use a tenant-scoped unique index such as the index emitted by `Schema.Tenant_v1.unique` for the declared conflict tuple. [Atomic batch writes](postgresql.md#atomic-batch-writes)

`Postgres.Tenant.update_batch` and `delete_batch` require the registered int64 identity. The shared-login counterparts require a verified change grant. Both check the current tenant in the candidate query and again in the mutation. A live unique B-tree on the identity or on the tenant and identity pair proves key uniqueness. Update assignments must match the registered mutable fields. A batch that includes an invisible or missing row rolls back as a whole. [Exact-set behavior](postgresql.md#atomic-batch-writes)

Use `Schema.Tenant_v1.partitioned_layout` for an explicitly provisioned partitioned parent and `` ~target:`Partitioned_parent `` for its batch declaration. The parent needs forced tenant policies and one valid parent-level unique index on the identity or tenant and identity pair. Grant the runtime role access through the parent and keep the leaves outside its direct grants. The dedicated login and shared-account membership checks continue to use the parent’s registered layout.
