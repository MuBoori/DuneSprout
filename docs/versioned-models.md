# Versioned model repositories

A versioned model has a bigint identity, an explicit set of writable business columns and four database-owned metadata fields. Use a previous typed snapshot to update or delete that particular row. The snapshot binds its declaration, data pool, row incarnation, revision, and, for a protected model, the verified actor and tenant. The revision starts at one. Use `Versioned_model.revision_number` to render its branded value. Creation and update times are UTC epoch milliseconds. [Model interface](../lib/db/versioned_model.mli)

Register `Schema.Model_v1.authority` once in a reviewed migration. Declare a history with `Schema.Model_v1.declare table`, include `Schema.Model_v1.columns history` in the table definition, then apply `Schema.Model_v1.track history`. The invoker trigger assigns a new UUID row incarnation at insertion, preserves the original creation time and increments the revision on every update. A backward-moving database clock leaves the previous update time in place. A revision at the maximum bigint rejects a further update. Give the role SELECT on the identity and business columns, SELECT on metadata through `Schema.Model_v1.read_grant`, INSERT and UPDATE on the declared business fields, and DELETE when the repository allows removal. Keep identity and metadata write privileges with the schema owner. Existing tables need an explicit append-only backfill and deployment plan before enrollment. The schema owner is trusted to retain the installed trigger, constraints, identity and grants. [Versioned schema actions](../lib/db/schema.mli)

Give each repository model its own OCaml type. Declare the business field with its scalar and bounds, then call `Versioned_model.declare model ~history ~field`. For multiple fields, use `Versioned_model.declare_fields` with a typed product. Every declared field must belong to the table and differ from its identity and metadata. A tenant layout must include each column and its scalar for insertion and update. The database must generate the identity on creation. Required columns outside the declaration need database defaults or a separately designed insertion path. A JSONB business field exposes PostgreSQL-rendered JSONB in the snapshot. Create and replace verify that value against the input using PostgreSQL JSONB equality. The database still distinguishes SQL NULL from the JSON value `null`. Optimistic snapshots and the final receipt check compare the stored value and metadata exactly. [Versioned notes declaration](../examples/versioned_notes/note_layout.ml)

Public repositories bind their reviewed primary pool with `Postgres.Versioned.bind`. Call `find` with the model's key, then `mutate` with `Create value`, `Replace (previous,value)` or `Delete previous`. Each operation owns a unit of work or joins the one supplied with `~work`. Replacement checks the locked row, previous revision and incarnation, including when another writer has used a guarded relationship update. A stale snapshot returns `Conflict`. A missing row returns `Not_found`. The repository checks the resulting row again after the hook. Repeated writes of the same value advance the revision. The result of a joined operation becomes durable when the owner confirms the outer commit. After `Commit_unknown`, use a fresh authorized read to reconcile the operation. [Public repository fixture](../test/versioned_models/test_lifecycle.py)

Account-owned repositories use `Account_service.Shared_tenant.bind_versioned ~data ~issuer`. A live read grant can call `versioned_find`. A separately verified change grant can call `versioned_change`. Each operation checks the membership and forced table layout. The account bridge revalidates the session before commit. A tenant hook receives access to that protected table in the same transaction. Reading a row grants no continuing permission to change it. [Authenticated fixture](../test/shared_tenant/test_shared.py)

Register the typed `before` and `after` hooks at binding time. The before hook receives the typed change after scalar validation and, for an existing row, after the snapshot check. The after hook receives the actual persisted row or deleted snapshot. Only writes made through the versioned repository invoke its OCaml hooks. Guarded relationship updates take typed keys, compare the expected business value and advance each changed row’s database revision. Place invariants shared by all writers in database constraints. Use hooks for transaction-local validation or database work. A returned error, exception, recursive model mutation or failed resulting-state check vetoes the unit. Application-visible side effects use the existing `Event_after_commit.run` and a deferred publisher. A rollback or unknown commit discards the staged dispatch. [Confirmation boundary](../lib/events/after_commit/event_after_commit.mli)

The optional `framework-versioned-example` package installs the notes-style repository and its separate one-migration manifest, `Versioned_notes.manifest`. Its input type enforces 1 through 120 bytes of UTF-8 text. Supply that manifest to the normal migrator for a separately authorized deployment. The default Kit application continues using its original notes repository and migration ledger. [Application interface](../examples/versioned_notes/versioned_notes.mli)

## Multi-field records

Build the writable record with `Versioned_model.Fields.field` and `Fields.pair`. The pair order
determines the type supplied to `Create` and `Replace` and returned by `Versioned_model.value`.
The repository validates every value before invoking a hook, then checks the full returned
record and confirms it again after the hook. PostgreSQL JSONB equality applies to the JSONB
fields in a submitted receipt. Other fields retain their scalar equality and SQL NULL stays
distinct from JSON `null`. Declarations accept up to 26 distinct writable fields within the
read wire budget.

An application can keep a named request type at its repository boundary:

```ocaml
type edit = {title : string; published : bool}

let article_record =
  Versioned_model.declare_fields article ~history
    ~fields:Versioned_model.Fields.(pair (field title) (field published))

let replace binding previous {title; published} =
  Postgres.Versioned.mutate binding
    (Versioned_model.Replace (previous, (title, published)))
```

Define `article` as a branded model and declare its `title` and `published` columns with bounded
scalars. Bind the declaration through the reviewed public or shared-account repository API.
The normal snapshot, scope, hooks, deletion visibility and transaction rules also apply to
multi-field records. [Public record fixture](../test/model_enum/test_enum.py) · [Shared-account fixture](../test/shared_tenant/test_shared.py)

## Soft deletes

For a new opted-in table, use `Schema.Model_v1.declare_soft_delete table` and include its columns and normal tracking trigger in the migration. For an existing tracked table, deploy the nullable marker and its constraints in a new migration before enabling the repository. Build the model once with `Relation.soft_delete ~history`, then use that declaration for both versioned operations and relationships. Model relationships, relation counts, and guarded relation updates use live rows by default. A separately declared `Query` targets the SQL table explicitly. Repository authors should use the model operations for model visibility.

`Delete previous` sets `fw_deleted_ms` from the database clock, preserves the business value and row incarnation, and advances the revision. For an opted-in table, the `Deleted` event carries the new snapshot with `Versioned_model.deleted_at` populated. Normal repository reads exclude it. Reviewed callers can use `find_with_visibility ~visibility:With_deleted` or `Only_deleted` to obtain a snapshot under the same read authority. Account-owned repositories use `versioned_find_with_visibility` with their independently verified read grant.

Recover a deleted row with `Postgres.Versioned.restore` or `Account_service.Shared_tenant.versioned_restore`. Restoration clears the marker and advances the revision. `force_delete` and `versioned_force_delete` permanently delete the row identified by the supplied current snapshot, including a live row when policy permits it. Both maintenance operations use the normal confirmed transaction and tenant change authority. The existing ordinary hooks apply to `Create`, `Replace` and `Delete`. Restore and permanent deletion are explicit maintenance operations. Reconcile after an unknown commit with a fresh authorized read using the appropriate visibility.

Grant SELECT on model metadata with `read_grant` and grant UPDATE on the marker with `tombstone_grant`. The marker cannot be assigned through typed business fields, relationship writes, or generic `Query.set`. For shared tables use `Schema.Shared_tenant_v1.soft_delete_grants layout history`. Reviewed deployments that allow permanent removal grant DELETE separately with `permanent_delete_grant`. Keep table and trigger ownership with the migration role. All rows, including tombstones, retain their existing uniqueness and foreign-key relationships until permanent deletion. [Public lifecycle fixture](../test/versioned_models/test_lifecycle.py) · [Tenant authority fixture](../test/shared_tenant/test_shared.py)

## Read scopes and field projections

A repository can declare a reusable read scope with `Versioned_model.scope`. The declaration
takes a typed predicate, the matching parameter codec, and bound values. It belongs to one model
declaration. Supply `~default_scope` on `Versioned_model.declare` to apply it to that repository's
snapshot and projected reads. A caller can supply another `~scope` to narrow the result. The
repository combines both predicates with AND and separately checks model identity, row key,
authorized tenant, and deletion visibility. A scope cannot broaden a key lookup or select rows
outside an authorized tenant.

```ocaml
let visible = Versioned_model.scope article ~params:(Sql_type.scalar Sql_type.bool)
  ~where:(Query.equal published (Query.param Sql_type.bool)) true
let tracked = Versioned_model.declare ~default_scope:visible article ~history ~field:body
let titles = Versioned_model.project article (Query.pair (Query.field title) (Query.field author))
```

Use `Postgres.Versioned.find_projected` or `Account_service.Shared_tenant.versioned_find_projected`
with a repository binding, projection, and model key. These live-only reads return the selected
typed fields. Use the snapshot APIs for optimistic writes and for explicitly reading deleted
records. Each projection uses the typed query field and row-byte budgets, and combined read scopes
share the budget with the key, tenant and visibility checks. An invalid stored value fails when
the projection decodes that field. A projected read that joins an existing public work unit
vetoes that unit on a conversion failure. [Enum conversion and rollback fixture](../test/model_enum/test_enum.py)

Scopes apply to repository reads. Mutation locking and receipt verification continue to check
the full tracked snapshot under the existing write authority. A successful replacement may fall
outside the repository's default scope and disappear from subsequent reads. Database tenant policies
and operation authorization still apply to every read.
