# Optional scoped caches

Add `framework-cache` explicitly. The default application and database packages operate
independently of it. Trusted bootstrap creates a store and hands a reviewed repository a
`Framework_cache.scoped` handle for the namespace it authorizes. Namespaces and keys allow
lowercase ASCII letters, digits, underscores and hyphens. Namespaces are 1–64 bytes and
key names are 1–96 bytes. The namespace must come from reviewed application context.
Repositories can use the same typed key declarations in different scopes.

```ocaml
module Cache = Framework_cache
let limits = Result.get_ok (Cache.limits ~entries:128 ~bytes:262_144)
let store = Cache.Memory.create limits
let repository = Cache.scope store (Result.get_ok (Cache.namespace "published-metadata"))
let title = Result.get_ok (Cache.Key.text ~max_bytes:120 "title")
let ttl = Result.get_ok (Cache.ttl_ms 60_000L)
let save_title text = Cache.put repository title ~ttl text
```

A store accepts 1–256 physical entries and a serialized byte budget from 1 through 1,048,576.
An entry charges the encoded namespace, key type, key, payload and stored tags. The limits apply across
the store's scopes and include live lease entries. Text is valid UTF-8 without NUL, up to 4,096
bytes with optional tighter per-key bounds. The other key types hold booleans and signed
64-bit counters. The type tag gives each kind its own key space. These budgets bound the
logical payload and metadata counts. PostgreSQL needs ordinary VACUUM and disk capacity
management for physical storage.

Every entry has a TTL from 1 millisecond through seven days. `get` observes expiry, `touch`
sets a new deadline on a live entry, and `invalidate` targets one typed value. `add` succeeds
only if the key has no live value. `increment` preserves a live counter's expiry and uses
`initial + delta` with the supplied TTL on a missing or expired counter. Overflow leaves
the counter unchanged. New writes may reclaim expired entries under capacity pressure.
A full store returns `Capacity`. The store reclaims expired entries and leaves live entries in place.

`acquire` attempts one lease. A live lease returns `Ok None`. Pass the opaque token to
`release` using the originating store and namespace. A release succeeds only while its
owner serial still holds the live lease. A stale token cannot release a successor. A reviewed caller can use
`renew scope lease ~ttl` to extend a still-live lease. Renewal keeps the original token,
uses the storage clock and leaves a later existing deadline in place. It returns
`Ok false` for expired, released or replaced owners. A lease coordinates callers
during its TTL. Protected work still needs to tolerate expiration and storage errors. [Tests](../test/cache/test_memory.ml)

## Namespace-scoped tags

Construct a tag with `Tag.make`. Labels are 1–48 bytes of lowercase ASCII letters,
digits, underscores and hyphens. Pass up to four distinct tags to `put`, `add` or
`get_or_compute`. Tag order has no effect. A successful write replaces the previous
tag set. Touch and increments of a live counter preserve tags. An increment that
creates a counter stores it untagged. Explicit writes and counter initialization replace
a pending fill fence atomically, including when its slot fills the store. A rejected
over-budget write leaves the pending owner in place. Tags for a fill are assigned by the caller that
claims it and apply to both its fence and the published value. A cache hit or a
waiting caller leaves the current tag set alone. Call sites for the same logical key
should use the same tag declaration.

```ocaml
module Cache = Framework_cache_scoped

let category = Result.get_ok (Cache.Tag.make "article")
let store_title cache key ~ttl title = Cache.put ~tags:[category] cache key ~ttl title
let clear_articles cache = Cache.invalidate_tag cache category
```

`invalidate_tag` removes matching entries and in-flight fences within the supplied
handle's namespace and returns the number of **live values** removed. It also reclaims
matching expired rows. An owner retired by this operation can observe a successor
value, or returns `Lease_lost` if the key is still absent. The operation visits at most
the configured 256 physical entries under the existing storage gate. PostgreSQL pages
the scan and removes matching rows in one transaction. The tag bytes share the same
entry budget, and an invalidation needs no tag registry or tombstones. The memory
adapter supports tags immediately.


## PostgreSQL deployment

Register `Framework_cache.Postgres.install limits` and `Framework_cache.Postgres.remove` as
the reviewed up and down actions for your migration. The migration creates tables
`public.fw_cache_gate` and `public.fw_cache_entries` plus the expiry index. Use a separate
runtime pool and grant the cache login these table rights from the migration role:

```sql
GRANT SELECT ON public.fw_cache_gate TO cache_runtime;
GRANT UPDATE (entries, bytes, owner_serial, floor_ms) ON public.fw_cache_gate TO cache_runtime;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.fw_cache_entries TO cache_runtime;
```

Keep the gate and entries under the migration owner. Runtime roles and ordinary code must use
the typed facade to alter cache state. Bind the runtime pool with the same limits registered
by the migration. The first bind checks the physical row/byte accounting in bounded pages.

To opt into tags, apply `Postgres.enable_tags` as a separate forward-only migration
after the base install. Pause old cache clients and durable workers for the upgrade,
then use `Postgres.bind ~tagged:true` and `Durable.worker ~tagged:true` respectively.
The upgrade preserves existing values as untagged and renames the payload storage
column so legacy clients cannot silently mutate tagged data. Table grants above cover
the new metadata column. If the deployment uses column-specific rights, update them
for the tagged schema before starting clients. Legacy databases keep using the default
bind mode. Existing durable outbox records remain deliverable by upgraded workers, and
still designate individual typed keys.

Every operation then locks the singleton gate, observes database time with a nondecreasing
stored floor, checks the installation incarnation and runs the bounded state transition.
Bindings from before a drop and reinstall fail closed. Rebind after an authorized rollback
or database restore. Independent PostgreSQL connections share one serialized store. A
dedicated pool and its lock/statement timeouts bound waiting for the gate, including reads.
The cache adapter owns a transaction per call. Use the after-commit plan below for invalidations
associated with an application transaction.

Database and permission failures return an error. An uncertain write acknowledgement surfaces
as `Commit_unknown`. Re-read the affected key or follow the lease expiry policy before taking
another action. Increments require special care because repeating one can apply the delta
twice.

[PostgreSQL fixture](../test/cache/test_cache_postgres.py) · [Installed consumer gate](../test/cache/check_install.py)

## Qualification scope

The process-local memory implementation protects transitions across OCaml domains. The
database fixture exercises concurrent callers, scope isolation, stale tokens and installation
replacement on owned clusters. Independent PostgreSQL processes verify explicit lease
renewal, expiry, owner replacement and grant revocation. Redis remains unqualified.

## Scoped fills

Trusted composition uses `Framework_cache.Caller.attach ~clock scoped` to inject a cache
handle into application code. An ordinary consumer depends on `framework-cache.scoped`
and calls `Framework_cache_scoped` with that handle. The facade exposes scoped value
operations and a fill policy. Bootstrap, database binding and manual lease administration
remain in the reviewed package.

```ocaml
module Cache = Framework_cache_scoped

let load_title cache key ~ttl ~policy compute =
  Cache.get_or_compute cache key ~ttl ~policy compute
```

A fill policy specifies a lease TTL and a wait budget of zero to 30,000 milliseconds.
A caller finding a cached value returns it immediately after the backend check. A caller
claiming a missing key invokes its own callback outside the cache mutex and database
transaction. Other callers observe the committed value through bounded monotonic polling
or return `Wait_timeout`. The cache owner may also run after the first claim with a zero wait
budget. Database checkout, lock and statement waits use the dedicated pool's limits.

Publication rereads the live owner fence in the write transaction. A valid owner can
exchange its fence for the value within the same storage budget. An expired or invalidated
owner returns the committed successor if available, or `Lease_lost`. A successful explicit write wins
over an in-flight loader, and invalidation also revokes a pending fill. The callback can run
once per claimant. If it exceeds the lease, another caller may compute concurrently, so
use read-like or independently idempotent callback work. Callback errors return `Compute`.
Exceptions and cancellation propagate after best-effort owner cleanup. An uncertain
publication acknowledgement returns `Store Commit_unknown` without an automatic repeat.

Independent PostgreSQL processes exercise waiting, committed successor visibility and stale
publication fencing. Cache handles inherit their backend's domain and lifetime constraints.
Scoped fills use the fixed lease TTL selected by their policy. Reviewed repositories can
renew separately acquired manual leases.

## Request, job and database lifetimes

Add `framework-cache-handlers` at the composition root when a route or job needs
cache access. Register `Framework_cache_handlers.route` in the normal HTTP router.
Its resolver receives the prepared endpoint guard. Register
`Framework_cache_handlers.bind_job` in the normal queue registry. Its resolver receives
the decoded payload. Supply a scope selected by trusted application policy. Public
endpoints can use a fixed public namespace. A handler's typed input alone confers no
authority to access a namespace. A resolver may decline access. The HTTP route returns
503 and the queue binding rejects the job without entering the application handler.

```ocaml
module Wiring = Framework_cache_handlers
let cached_route ~clock endpoint public_cache handler =
  Wiring.route ~clock endpoint ~scope:(fun () -> Some public_cache) handler

let cached_job ~clock job job_cache handler =
  Wiring.bind_job ~clock job ~scope:(fun _ -> Some job_cache) handler
```

Both wrappers use `Framework_cache.Caller.with_caller` and pass only its scoped
application handle to the handler. The handle belongs to the originating fiber.
A forked fiber, an escaped caller and a caller on another domain receive
`Unavailable`. The bracket revokes the handle on return, exception and cancellation.
A retry receives a fresh handle. The shared store retains its cache values across
invocations. A reviewed concurrent operation can receive an independent injection.
`Caller.attach` remains available for longer-lived reviewed repository handles.
Routes and jobs without cache wiring continue to use their normal registrations.

[Installed handler fixture](../test/cache_handlers/check_install.py)

Use `Framework_cache.After_commit.run ~pool` to run application database work and stage
cache invalidations. Give only its opaque pending plan and a scoped caller to the
application. `Framework_cache_scoped.defer_invalidate` accepts a typed key and records
its invalidation without accessing the cache. Stage after the relevant repository
statement returns to the unit-of-work callback. The bound is 16 invalidations in
registration order. A rejected stage on live work vetoes the database transaction.
Rollback, uncertain database commit and closed plans perform no delivery.

Once the database commit is confirmed, the wrapper attempts the queued cache operations
in separate transactions. An authorized staged key remains queued if its caller bracket
has closed in the meantime. The confirmed result contains the application value and ordered
cache outcomes. `Finished` records each cache operation's result. `Interrupted` records a
cancelled attempt and `Not_started` marks subsequent queued entries.

There is a visibility window between the confirmed database commit and successful cache
invalidation. Readers can still observe the cached value during that window. After a cache
error, interruption or process exit, that value may remain until its TTL expires or
invalidation is reconciled. A retry should target the affected cache key once its backend
recovers. An interrupted invalidation or a cache `Commit_unknown` can be reconciled by
reading the key and repeating its idempotent invalidation when needed. The database write
has already committed. The optional durable outbox below can retain work across process failure. The owned-cluster test holds the cache gate after the database
commit and observes the window directly. It also verifies cache grant failure after a durable
database update. [Lifecycle fixture](../test/cache/test_cache_lifecycle.py)

## Durable PostgreSQL invalidations

Use the durable outbox when application data and the target cache share one PostgreSQL
database. Register the original `Framework_cache.Durable.install` after `Postgres.install`.
Apply `Durable.isolate` in a separate forward migration before starting the current producer
or worker. The outbox has a restrictive foreign key to the cache gate. Keep migration ownership
separate from producer and worker credentials. Use durable PostgreSQL settings, including
`fsync` and synchronous commits. Disaster recovery inherits the database's backup and replication
guarantees.

For an upgrade, stop admitting legacy producer work and drain the outbox with its previous
worker. The isolation migration locks both relations and refuses a nonempty or inconsistent
legacy backlog. It preserves the original migration checksum. After applying the upgrade,
revoke legacy direct gate UPDATE and broad job INSERT grants from producer logins and apply
the column-specific rights below. Use the current binaries for the isolated outbox.

Enroll each producer login in one namespace with `Durable.enroll ~login namespace` as migration
owner. Trusted composition then binds that login's pool to the same namespace. At enqueue
PostgreSQL checks the original login's role name, OID and effective INSERT privilege, the
canonical typed target, and the enrolled namespace before charging capacity. A delegated
`SET ROLE` does not change the original identity. PostgreSQL supplies the immutable producer
OID. Ordinary producer and worker roles cannot write the backlog counter directly.

Run the change through `Durable.run` and pass its injected
`durable_pending` handle to the repository. `Framework_cache_scoped.defer_durable`
records a typed key in that namespace. The plan accepts up to 16 distinct keys and
deduplicates repeated keys in one transaction. The repository can stage without any
target cache privileges, and the producer appends the staged records in the same
transaction as the application write. Failure to enqueue rolls back that write.
A full 256-entry backlog returns the database's `Busy` outcome. There is an intentional
visibility window after that commit until a worker processes the record.

Use a separate worker pool with cache permissions and worker access to the outbox.
For example, a migration role can grant:

```sql
GRANT SELECT (gate, producer_scope_v2) ON public.fw_cache_outbox_gate TO cache_producer;
GRANT INSERT (address) ON public.fw_cache_invalidations TO cache_producer;
GRANT SELECT ON public.fw_cache_outbox_gate TO cache_worker;
GRANT UPDATE (lock_slot) ON public.fw_cache_outbox_gate TO cache_worker;
GRANT SELECT, DELETE ON public.fw_cache_invalidations TO cache_worker;
```

`Durable.revoke_producer ~login` withdraws the namespace binding. It serializes against already
admitted enqueues. Queued, committed invalidations remain eligible for delivery after revocation.
A replacement PostgreSQL role with the same spelling must receive its own grants and a new
enrollment after the former binding is removed. Keep producer and worker role memberships
separate.

Give the worker the cache runtime grants described above. It needs no application
table write permissions. `Durable.pending` reports the outstanding count even when
target cache permissions are unavailable. An operator-owned loop may call
`Durable.deliver worker ~limit` with a limit of 1–16. Independent workers serialize
on the outbox gate. A delivery clears each selected value and its fill fence, removes
the records, and updates both ledgers in one transaction. Failed transactions leave
the original records pending, and a replay after successful acknowledgment cannot
delete a newer fill for the already delivered record. Separate application commits
may independently invalidate the same cache key.

After producer or worker failure, reconnect and poll the outstanding count. Retry
delivery after resolving the outage with the usual bounded checkout and statement
limits. `Commit_unknown` from a producer means the application write and its queued
records have the same uncertain fate. Reconcile the application operation before
repeating it. An uncertain worker acknowledgment can be reconciled by polling
again. The task is either still present or the cache change and acknowledgment
both committed. Inspect corrupted records through separately authorized maintenance.
Drain outstanding work before retiring either schema. The outbox does not schedule
its own process and covers one database. Redis and external cache delivery require
a different acknowledgment protocol.

[Durable outbox fixture](../test/cache/test_cache_durable.py)
