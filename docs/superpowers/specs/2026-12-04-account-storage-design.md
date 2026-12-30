# Account storage prerequisites

This design extends the reviewed PostgreSQL repository layer with locked reads, checked database time and lexical service-work access. A disposable integration fixture qualifies ownership and bounded admission. It follows the [qualified typed HTTP boundary](../../verification/typed-http-2026-12-04.md); browser accounts and credential delivery are separate implementation milestones.

## Scope and invariants

Allow a reviewed repository to lock an exact installed key, read current database time after waiting, and compose bounded queries in one service transaction. Qualify those primitives with parent/child ownership and an exact-key quota repository under concurrent PostgreSQL clients. The fixture ships only in tests. Application services keep the existing narrow `Postgres.Unit_of_work.run` interface. All DB operations continue to use the private Unix-socket configuration, separate runtime/migration roles, bounded pool/lock/statement timeouts and the existing Caqti driver. The post-quantum/no-RSA requirement still excludes database TCP. Preserve warnings 8/74, current scalar validation, row/byte bounds and all existing migrations.

## Types, keys and time

The following are additions to the named interfaces. The value type for an instant is distinct from int64, including inside Query and Sql_type descriptors. One acyclic arrangement is a private lower-level integer-time codec in Sql_type, with a checked abstract `Sql_type.epoch_ms` and `Db_time.t = Sql_type.epoch_ms`. Keep the low-level conversion/codec helpers in the restricted DB package. None of these modules is added to the ordinary controller facade.

```ocaml
(* Db_time *)
type t = Sql_type.epoch_ms
type span
val scalar : t Sql_type.scalar
val of_epoch_ms : int64 -> (t, Error.t) result
val to_epoch_ms : t -> int64
val span_ms : int64 -> (span, Error.t) result
val add : t -> span -> (t, Error.t) result
val compare : t -> t -> int

(* Query *)
module Key : sig
  type 'a t
  val identity : int64 column -> int64 t
  val unique : 'a column -> 'a t
end
type ('k,'r) locked_read
val lock_key : 'k Key.t -> 'r row -> ('k,'r) locked_read
val at_or_before : Db_time.t column -> ('p,Db_time.t) param -> 'p predicate
val insert_if_absent : table -> conflict:'k Key.t -> params:'p Sql_type.t ->
  'p assignment list -> returning:'r row -> ('p,'r,[`Zero | `One]) t

(* Schema *)
val key_column : 'k Query.Key.t -> column
val reference : int64 Query.column -> parent:int64 Query.Key.t -> column
val optional_reference : int64 option Query.column -> parent:int64 Query.Key.t -> column
val time_column : ?initial:[ `Epoch ] -> Db_time.t Query.column -> column
val seed_int64_row : Query.table -> (int64 Query.column * int64) list -> action
```

- Store instants in BIGINT UTC epoch milliseconds, 0–253402300799999 inclusive. Span accepts 1–2678400000 ms inclusive (31 days). Invalid input, decode or checked addition returns `Invalid_data`. Encode and decode through a redacted bounded scalar, including bounded scalar projection for unexpected live types. `at_or_before` accepts an exact matching non-null time descriptor, binds the parameter and renders indexed `column <= $n` as one predicate leaf. Keep the existing ceilings of 64 predicate leaves, 64 parameter positions, 32 projected columns/ordering terms/assignments, 1000 selected rows and 1 MiB projected wire budget. Apply current wire accounting to the entire returned projection.
- A key carries its validated column and kind. Identity requires the exact int64 descriptor. Unique requires a non-null scalar. `key_column` installs the corresponding generated primary key or required unique column and its scalar constraints. For time keys also enforce the time range. For references compare both the exact required/optional int64 child descriptor and the exact required int64 parent descriptor. Render an inline schema-qualified FK with `ON DELETE RESTRICT ON UPDATE RESTRICT NOT DEFERRABLE`. Include separate indexes on referencing columns in the fixture. A nullable child may be unbound. A private resource requires its owner. The DAL still rechecks owner and ID together; an FK alone proves no request authority. [PostgreSQL foreign keys](https://www.postgresql.org/docs/15/ddl-constraints.html#DDL-CONSTRAINTS-FK)
- Extend the private Schema.column record with `owner_table : Query.table option`. Existing string constructors for every legacy descriptor store None. New constructors take the actual validated column's name, scalar and owning table, and store Some of the declaring table, including the child table for FKs. `create_table` and `add_column` compare validated identifier values before rendering. This metadata never enters the SQL bytes. Reject the new time descriptor (also nullable time) in the legacy string-based constructor. `time_column` emits BIGINT NOT NULL and a literal CHECK of the inclusive range. Add `DEFAULT 0` only when the caller supplies ``~initial:`Epoch``. Test SQL, decoding and checksum differences for both forms.
- `seed_int64_row` accepts 1–8 distinct non-null int64 columns on one table and nonnegative int64 public constants in declared order. Reject overflow before traversing more than nine list cells. Render quoted identifiers and decimal values from the checked integer representation. A compiled migration seeds an ordinary non-generated unique gate key. Omit its time column so the reviewed epoch-zero default initializes the floor. Other time columns are required with no default. Preview matches the applied statement. Any failed seed rolls back the enclosing migration and ledger entry. No runtime seed/repair on a missing gate.
- A locked read projects bounded scalar fields of the key's table. Render equality on the non-null key with one bound parameter and `LIMIT 2 FOR UPDATE`. Use the two-row wire budget. Decode zero rows as None, one row as Some, duplicates as `Invalid_data` with rollback-only. There is no gap lock for None. Validate the real unique/index/constraint deployment separately. A locked descriptor cannot be passed to ordinary select/exec and has no conversion to an executable Query.t or public raw request. The restricted Query adapter may supply validated identifiers, column projections and codecs internally so Postgres.Work can issue this fixed shape. [PostgreSQL row locking](https://www.postgresql.org/docs/15/explicit-locking.html#LOCKING-ROWS)
- `insert_if_absent` performs one VALUES insert, `ON CONFLICT ("key") DO NOTHING RETURNING ...`. Accept only a same-table non-generated unique conflict target with a matching assigned key column and scalar descriptor. Apply normal result/assignment/parameter bounds, mark as a mutation and return Some on insert or None on target contention. Other constraints, deadlocks and serialization conflicts remain operational failures; SQLSTATE class 23 is already broader than duplicate keys. A later read can observe the winner in a fresh Read Committed statement while accounting for concurrent deletion. No automatic replay. [PostgreSQL INSERT](https://www.postgresql.org/docs/15/sql-insert.html#SQL-ON-CONFLICT)
- Retain the exact v1 migration checksum representation and rendered byte sequences for all existing actions. Pin the shipped demo manifest's create_notes checksum to `b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52`. The `test_migrations.ml` local migration_notes fixture has a different table name. Measure the shipped manifest in its existing repository or CLI harness. Do not edit the applied definition.

## Work, views and transaction control

```ocaml
(* Inside Postgres, restricted to reviewed repository callers *)
module Work : sig
  type access
  val with_access : pool:pool -> Unit_of_work.t ->
    (access -> ('a,Error.t) result) -> ('a,Error.t) result
  val find : access -> ('p,'r,[`One]) Query.t -> 'p -> ('r,Error.t) result
  val find_opt : access -> ('p,'r,[`Zero | `One]) Query.t -> 'p -> ('r option,Error.t) result
  val collect : access -> ('p,'r,[`Zero | `One | `Many]) Query.t -> 'p -> ('r list,Error.t) result
  val exec : access -> ('p,unit,[`Zero]) Query.t -> 'p -> (int,Error.t) result
  val lock : access -> ('k,'r) Query.locked_read -> 'k -> ('r option,Error.t) result
  val wall_now : access -> (Db_time.t,Error.t) result
end
```

Use the existing service manager, nested-work exclusion and one pinned connection/lease. Inside the shared transaction machinery select a fixed `BEGIN ISOLATION LEVEL READ COMMITTED` only for Unit_of_work.run. The legacy explicit transaction function, automatic mutation wrapper and migration transactions still use their existing BEGIN. When role defaults explicitly select Repeatable Read, prove both the service's fresh snapshots and legacy behavior. [PostgreSQL isolation](https://www.postgresql.org/docs/15/transaction-iso.html#XACT-READ-COMMITTED)

1. The adapter holds the outer session for transaction control. Allocate distinct liveness for outer work, and fresh liveness per join. Each legacy `in_work` callback receives its own borrowed session view, sharing the pinned raw/lease and carrying work and join guards. `Work.with_access` receives an opaque access with equivalent guards and typed operations. Reuse one entered flag across both join paths. A fresh join may follow its predecessor on the same work.
2. Before touching mutable state or invoking a callback, reject a foreign domain. Reject a wrong pool or stale/closed view with Closed without disturbing its legitimate owner. Check work/join validity and actual in-transaction state before every business executor, any implicit/explicit transaction entry, and pending I/O. A live nested transaction retains the existing Nested_transaction behavior. Same-domain concurrent entry on otherwise live work returns Concurrent_use and marks rollback-only. A stale legacy session used between a later access's statements must be denied even when nothing is pending.
3. Revoke each view on callback return, exception and cancellation **before** releasing entered. Revoke work at the outer callback exit before yielding to COMMIT/ROLLBACK. Closure immediately prevents further business calls through all prior views. If a still-active join or pending DB call escaped on scope return, poison the transaction. Cancel/drain framework-owned I/O within existing cleanup bounds or discard the connection. Do not wait for arbitrary suspended user code. Internal control uses its own session independent of closed business views. These are new guarantees beyond the current outer lease guard. Require deterministic evidence at both scope boundaries. Restore healthy pool reuse following every failure.
4. Operational error in a new access operation or its trusted callback marks the work rollback-only. A stale/foreign probe rejected before entry does not poison a different live join. Ordinary business denials may be successful results after validating all preconditions. Partial business writes must roll back. Preserve existing exception/cancellation propagation and rollback/uncertain-COMMIT handling. `Commit_unknown` means discard and reconcile. Cancellation in COMMIT propagates with unknown outcome. Defer a typed business-rollback runner to its first concrete consumer.
5. After the final required lock, call fixed `SELECT pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000)::bigint` through Work.wall_now. Decode with the same time codec. If another necessary lock or uniqueness wait intervenes, resample and recheck the relevant preconditions. The linearization point for expiry is the observed post-lock sample. Equality expires. Time regression below an observed floor, impossible decoded times, arithmetic overflow and clock/storage failure deny service. Retain a separate monotonic Eio request/checkout timeout. An unobserved wall-clock step or failover cannot be reconstructed from per-row history; deployments need a clock-health policy. [Database time functions](https://www.postgresql.org/docs/15/functions-datetime.html#FUNCTIONS-DATETIME-CURRENT)

## Reviewed fixture and acceptance

Implement these protocols in test-owned modules. Existing services and demo manifests receive no new account tables or operations. The parent/child fixture locks the parent, then the child selected by exact ID, checks live parent/status/owner and a checked deadline, performs an owner-and-ID-scoped update and requires one affected row. Detail for a missing key and a foreign owner must yield the same denial. No write may follow a denied check. For later account transactions the order is optional session capacity gate, account, session, resource, with sorted distinct keys within each class. Keep independent admission and Argon2/dummy verification outside the business transaction. No crypto or HTTP implementation in this milestone.

The test-only quota repository owns one fixed gated namespace and two relations. Select the policy limits in the test's compiled manifest. Seed the required unique int64 gate key 1, policy generation, physical count 0, capacity, window width and the three attempt limits (8 integers). Omit the required time floor declared with the epoch default. Bucket rows have one non-null unique bounded key (at most 256 bytes), attempts and required exclusive end time. Index (end, key). Grant runtime SELECT and updates of mutable control columns, withhold control INSERT/DELETE and configuration updates. Include table/sequence privileges needed by fixture data. Keep the owner-only migration ledger private. A read-only startup check reads the application-visible policy fields; compare every policy field again under the gate. Missing gates, negative/over-cap counts or mismatches fail closed. Do not modify grants on existing deployed application tables for this fixture.

Accept 1–4096 physical rows, sweep size 1–32, 1–3 distinct scoped keys per reservation, one common width 1–2678400000 ms, and 1–1000000 attempts per dimension/window. These are fixture bounds, not recommended production sizing. Fixture keys are bounded injective prefix/length encodings of a static namespace and normalized test key, compared exactly with deterministic database equality. Reject oversized/duplicate/malformed inputs before acquiring the connection. Global, peer and identity keys have different namespaces; one fixed global key suffices. Sort by canonical bytes. Keep all data bound and out of output.

- Reserve in a dedicated service unit, lock the gate first, check configured policy and invariants, then sample time. Abort on any observed regression. Sweep up to B eligible rows using the typed indexed select with `expiry <= cutoff ORDER BY expiry, key LIMIT B`. Under the gate, exact-delete each selected key with the same expiry guard and require affected count one. Deduct actual removed rows. This also supports a standalone bounded sweep. Gate ownership serializes all writers including cleanup. Unexpected missing rows or affected counts abort.
- Read/lock the requested rows in key order, then sample again. Reject a backwards second sample and roll back provisional cleanup. For an epoch-aligned fixed window compute `end = now_ms - (now_ms mod width_ms) + width_ms` with checked conversion to time; never round through float. For each existing row require positive count within its configured cap and a plausible aligned end. Equality at end opens a new window. Update expired keys in place when they survived cleanup. Under the gate absence permits a fresh row within the physical capacity. On unexpected targeted conflict, abort. Check all dimensions and required slots before changing attempts. Commit all increments, occupancy and final time floor together. A denial may commit bounded maintenance and the floor, consuming zero attempts. A gate update must affect one row. An unavailable database is an error. A fixed window permits edge bursts.
- If a live cap blocks admission return the maximum blocking end across exhausted dimensions. Physical capacity exhaustion considers the earliest indexed bucket expiry as a retry hint. If bounded cleanup leaves an already expired candidate, use a 1-second hint. Round remaining milliseconds up to a positive number of seconds with checked arithmetic. Reserve commits before work on behalf of the caller, including password verification in a future service. A cancelled or ambiguous reservation produces no success/credential, no replay and no automatic refund. A later failed business transaction does not undo confirmed charges. Physical cardinality counts retained live tuples including expiry backlog; WAL, disk allocation and dead-tuple maintenance are separate operational concerns.
- Gate serialization is deliberate. Alternate hashed buckets share unrelated callers' limits; independent exact-key shards require another mechanism for a hard global cap. Revisit only if measured contention warrants it. The fixture must expose neither its gate nor any raw executor to application users.

Qualify with real private PostgreSQL clusters under separate roles and at least two independent worker processes for contention. Synchronize with barriers or observed blocked backends and finite timeouts. Cover the pre-existing checksum, enforced FK/DDL rollback, exact no-op insert under contention, unaffected independent keys, duplicate locked rows in a malformed fixture, fresh time after a wait, clock regression, denied owner mutations, cap all-or-none, cleanup equality, high-cardinality pressure, gate version/grants, cancellation, lost acknowledgement and next-borrower recovery. Use negative compilation and policy fixtures plus valid typed consumers. Run full local-switch dev/release builds and forced tests. Record actual bounds and qualified behavior only.

## Compiler-policy prerequisite

An independent pinned-compiler preflight during the first storage task found that scoped warning attributes could disable required exhaustiveness errors while passing the existing implementation checker. An authored interface can also contain a checked module expression with the override. The [bounded warning-policy repair](2026-12-04-ordinary-warning-policy-design.md) is scheduled after typed declarations and before lifecycle/locking work. It preserves the separate strict compiler pass and adds complete interface policy/provenance coverage. It changes no database or runtime API and does not extend the earlier HTTP qualification claims retroactively.
