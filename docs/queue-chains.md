# Ordered PostgreSQL job chains

A reviewed producer can compile an ordered plan of two to eight typed standalone
jobs using `Queue_declaration.declare_chain_job` and
`Queue_producer.Chain.plan`. All steps must come from the exact linked
registry. Chain declarations use a separate operation-key family and cannot
enter ordinary submission, scheduling or event batches. Run `inspect --json`
on the compiled application to find them. When the registry contains a
chain step, manifest v17 marks it with `"chain_step": true`. Other jobs in
that manifest carry `false`. [Offline discovery](discovery.md)

To generate a chain step, run `make:job:preview refresh_bookmarks --job-version 2 --chain-step --json`.
Use the same arguments with `make:job` to create the reviewed source. Register
the module in Dune, bind the handler, rebuild, and verify its identity with
`inspect --json`. Use a fresh version when changing an existing ordinary job
to a chain step.

Give each new intent a distinct `Queue_declaration.Chain_key.id` consisting of
24 lowercase hexadecimal characters. Keep the exact plan and ID for
reconciliation. Use one reviewed operation-evidence adapter across every step
and every producer of the same chain IDs. It must retain domain evidence and
ordinary prune markers for the operation keys. Bound chain IDs to the
submitting application's authority.

`Chain.submit` reserves physical queue capacity for the entire plan and
commits the jobs, step membership and domain evidence together. The queue
worker can claim only the first step. As a worker confirms receipt-backed
success, its settlement transaction makes the next exact staged step
eligible. Recoverable worker errors preserve the sequence. Terminal rejection,
exhaustion or quarantine stops every remaining step in the same transaction.
A stopped step never claims and writes no receipt. Worker cancellation or
process death leaves the ordinary lease recovery rules in effect.

Use `Chain.enqueue` inside a reviewed unit of work to join a new chain with
its domain changes. A refusal vetoes the outer transaction. Use
`Chain.status` on a fresh unit to reconcile an uncertain acknowledgement.
An identical fresh request can observe an already committed chain. Treat
`Retired` as retained retirement evidence and never reuse the identifier for
new work. Order and worker fencing constrain durable job admission and
receipts. The application retains responsibility for effects outside those
receipt transactions.

## Trace correlation

Use `Chain.submit_traced ~trace` or `Chain.enqueue_traced ~trace` with the
originating typed `Trace_id`. Provision the existing queue trace migration
and [separate grants](../config/postgresql/queue-trace-grants.sql). Reservation
stores the same trace for every step and configured callback in the
transaction that creates those jobs. Trace-enabled workers read it when they
lease a job, so each attempt and any activated callback retain the correlation
used by handler context and reviewed queue logs.

Trace metadata is independent of plan identity. Duplicate submission and
fresh status after an uncertain commit preserve the first committed trace.
Historical chains keep their original absence of correlation. Observation and
cancellation require no trace grants. An outer rollback removes the new
reservation and its trace rows together. The existing trace foreign key
deletes correlation when the corresponding job is pruned.

## Testing ordered submission intent

Inject a `Queue_chain_submission.submitter` or `Queue_chain_submission.Routed.submitter`
into the application function that chooses the ordered steps and callbacks.
Live bootstrap binds the matching `Queue_producer.Chain.submitter` or
`Queue_producer.Chain.Routed.submitter` to the reviewed registry, pool and adapter.
Test composition uses `Queue_testing.Chain.with_fake` or its `Routed.with_fake`.
Each valid call returns `Recorded` and captures its ordered intent, resolved
queues and requested trace. Tests of chain progress, receipts, callback activation
and uncertain commits use the PostgreSQL producer. [Scoped test example](test-clients.md#ordered-queue-chain-submissions)

## Completion and failure callbacks

Use `Chain.plan_with_callbacks` to attach at most one typed success job and
one typed failure job from the same chain registry. Submission reserves a
normal queue slot and separate domain evidence for each supplied callback.
Callback plans require the adapter to read both reserved callback keys.
Step-only adapters continue to access the eight reserved step keys.
An omitted callback uses no queue slot. Each callback begins dormant and
follows ordinary claim, lease, retry and receipt rules once activated. Keep
all possible callback handlers linked in workers that settle chain steps.

The final successful step activates the success callback in its settlement
transaction. A terminal rejection, exhaustion or quarantine stops the
remaining steps and activates the failure callback in that transaction.
The unselected callback is stopped. Explicit operator cancellation stops
both dormant callbacks and preserves any already settled steps. A callback
after terminal settlement continues under ordinary worker recovery.
Callback failure concludes that callback job's attempts.

Keep using the ordinary `Chain.status` for the ordered steps, or use
`Chain.status_with_callbacks` for separate success and failure callback
phases. Either form checks the exact plan and ID on a fresh connection after
an uncertain commit. A surviving callback carries the exact plan even
after ordered steps are pruned. Once every associated job is pruned,
`Retired` confirms prior use of the ID. Exact original plan confirmation
requires retained membership.

Set `QUEUE_CHAIN_LEGACY_WORKER` to an external `chain_fixture.exe` linked
against the release-installed queue packages from 07c213e to exercise the old
worker against a callback-enabled installation. The fixture owns its database.

## Register an application plan

A generated application provides `bootstrap/chain_catalog.ml` for reviewed
chain composition. Generate step and callback job source using
`make:job:preview NAME --job-version VERSION --chain-step --json`, then register
the reviewed types and handlers in `App_jobs.registry`. In the catalog,
compile the plan with `Chain.plan` or `Chain.plan_with_callbacks` and register
its stable name and version with `Chain.Catalog.register`. The catalog accepts
up to 64 entries. It checks each step and callback against the exact job
registry and rejects duplicate name/version pairs. For example, after
generating and registering these job modules, replace the initial
`registrations` function and retain the generated `load` function.

```ocaml
let registrations jobs =
  let module C = Queue_producer.Chain in
  let step = C.Step (Job_index_bookmarks_v1.job, Job_index_bookmarks_v1.Run) in
  let on_success = C.Step (Job_finish_bookmarks_v1.job, Job_finish_bookmarks_v1.Run) in
  Result.bind (C.plan_with_callbacks jobs ~on_success [step; step]) (fun plan ->
    Result.map (fun entry -> [entry])
      (C.Catalog.register ~name:"bookmarks.refresh" ~version:2 plan))
```

Build and run `inspect --json`. A registered plan selects v19 and the
`chains` field lists its ordered step and callback identities. The generated
bootstrap checks these declarations before running commands. It builds the
catalog without obtaining a database pool. A reviewed producer can load the
same catalog and retrieve the original typed plan with `Chain.Catalog.find`.
Submission and status still require that producer's separately provisioned
pool, operation-evidence adapter and authorized chain ID. The catalog
reports compiled capabilities and keeps configured payloads and live state
private.

## Explicit cancellation

A reviewed operator service can bind `Queue_producer.Chain.cancellation` to
its dedicated login and the read-only side of the same evidence adapter.
Provision that login with `queue-chain-cancel-grants.sql` and read access to the
application's operation and receipt evidence. This role has queue lifecycle
column updates under the reviewed adapter, with no capacity-gate, admission,
membership writes or receipt writes. Keep its SQL credential confined to
trusted operator bootstrap.

Cancel with the original exact chain ID and typed plan after application
authorization. Cancellation holds the surviving steps in sequence and
atomically stops an unreceipted waiting step and the dormant suffix.
Completed steps and their receipts remain unchanged. A leased step,
including an expired lease awaiting worker recovery, returns `In_flight`.
A retry-waiting step with a committed receipt returns `Receipt_present`.
Let the worker reconcile that effect before taking fresh action.
After an uncertain cancellation acknowledgement, use fresh status to confirm
whether the suffix stopped. Repeated cancellation observes the prior stopped
state. Normal retention applies.

## Installation and retention

Register `Queue_storage.Chain.install` as a forward-only application migration
and apply it while the existing queue is online. Apply
`Queue_storage.Chain.callbacks_install` as a separate forward migration before
submitting callback-bearing plans. Existing step-only memberships and grants
remain valid. A callback-bearing membership uses an expanded persisted range
that older workers refuse before taking a lease. Stop or replace all older
workers and maintenance processes sharing the queue before admitting
callback-bearing chains. An older worker can stop its dispatch loop when it
encounters the new membership, and older maintenance can stop pruning when it
reaches a callback row. A worker that can settle a predecessor must carry
the declarations for all of its possible successors.
Use a fresh name or version for each chain declaration, keeping existing
ordinary declarations for their live jobs and retained maintenance.
The installed queue
package ships `queue-chain-grants.sql` in its data directory, typically
`share/framework-queue`. The reviewed producer needs SELECT and INSERT on the
membership table and the worker needs SELECT. Workers use their existing
queue row and domain receipt grants for all worker operations. Keep all
chain-enabled declarations available to workers while chains can still advance.

Registered maintenance may prune settled or stopped jobs after their existing
retention window. PostgreSQL deletes the pruned job's membership row with it.
Domain adapters keep the operation evidence used to recognize retired IDs.
If a completed prefix has already been pruned, surviving step membership
verifies the exact plan and status includes the pruned positions with their
retained receipt presence. Status continues reporting the live suffix.
When the entire chain has been pruned, status reports `Retired`.
Ordered chains reserve physical capacity; chain tails still consume that
capacity until they settle and are pruned. Arbitrary post-settlement closures
and external broker support remain open. Shared PostgreSQL worker lease budgets
can include declared chain job identities. [Queue lease budgets](queue-lease-budgets.md)
Independently runnable batches also provide terminal callback jobs. [Job batches](queue-batches.md)

Run `dune build @test/queue_chain/runtest` through the pinned switch.
From a framework checkout, run `test/queue/check_installed.py --profile release`
with Python through the pinned switch to qualify native and bytecode consumers
of the installed package. The check uses demo adapter grants from
`share/framework-queue/examples/queue-grants.sql` under the staged prefix.
Use grants for your application's reviewed evidence adapter when provisioning
its queue.

[Local PostgreSQL 19 timings for two, four and eight steps](verification/benchmark-queue-chains.md)
