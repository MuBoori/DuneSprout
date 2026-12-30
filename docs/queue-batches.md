# Durable PostgreSQL job batches

Declare standalone members and optional callbacks with
`Queue_declaration.declare_batch_job`. A reviewed producer compiles two to
eight typed members from the linked registry with
`Queue_producer.Job_batch.plan`. The jobs use a separate operation-key family
from ordinary submissions, ordered chains, and event fan-out. Each member
becomes eligible when the whole submission commits. Workers may lease and run
different members concurrently.

Choose a fresh `Queue_declaration.Batch_key.id` of 24 lowercase hexadecimal
characters. The exact ID, compiled plan and one shared operation-evidence
adapter identify the batch. The adapter records the domain intent and
continues to supply confirmed receipts and ordinary prune markers. Keep this
evidence after retirement so the batch ID cannot be admitted again.

`Job_batch.submit` reserves capacity and records the members, declared
callbacks, and complete batch identity in one transaction. A missing
callback reserves neither a queue slot nor domain evidence. Use
`Job_batch.enqueue` to join a fresh submission with changes in an existing unit
of work. Any enqueue refusal vetoes that unit. A caller can reconcile an
uncertain commit through fresh `Job_batch.status` with the exact intended plan
and ID. Status keeps member totals and the selected callback kind separate
from receipt evidence for the callback job itself.

## Tracing a batch

Use `Job_batch.submit_traced ~trace` for a fresh producer transaction or
`Job_batch.enqueue_traced ~trace` inside an existing unit of work. Named batch
plans use the corresponding functions in `Job_batch.Routed`.
Both accept a `Framework_core.Trace_id.t`. Provision the existing optional
`Queue_storage.Trace.install` schema and its producer/worker grants.
[Trace grants](../config/postgresql/queue-trace-grants.sql)

Fresh admission stores that origin on every member and both configured
callback jobs in the same transaction as the plan, queue capacity and
domain records. A missing grant or a rollback leaves no partial batch.
An exact submit replay retains the first origin, including its absence
on previously untraced work. Enqueue remains fresh-only. After
`Commit_unknown`, read `status` with the intended batch ID and plan before
taking any further action.

A trace-aware worker receives the origin in `Queue_bootstrap.trace` when it
runs a member or selected callback. Routing and retries preserve the value.
An ordinary worker can process the same jobs without reading the sidecar.
Pruning a job removes its trace through the existing foreign key. The
retained aggregate and domain evidence continue to serve status and replay.

## Testing submission intent

Inject a `Queue_batch_submission.submitter` or its `Routed.submitter` into
the application function that chooses the members, callbacks, routes and
optional trace. Reviewed bootstrap binds `Job_batch.submitter` or
`Job_batch.Routed.submitter` to a producer pool, adapter and the exact registry
that this service may submit.

Test composition passes that application function a scoped handle from
`Queue_testing.Job_batch.with_fake` or `Queue_testing.Job_batch.Routed.with_fake`.
Each `Recorded` call adds one validated intent to the ordered snapshot,
including repeat calls with the same batch key. The snapshot records declared
enum codes, destinations and callback slots. Its trace is the origin requested
on that call. PostgreSQL integration tests cover the persisted first origin,
worker effects, receipts and commit outcomes. A scope accepts 1–256 calls
according to its configured capacity and closes on callback return or exception.
The existing `Queue_testing.with_fake` continues to accept standalone jobs.

## Completion and callbacks

Stable progress records the number of pending, succeeded, failed and
cancelled members. A receipt-backed settlement increments success. A
rejected, exhausted or quarantined member increments failure while other
members remain independently eligible. Normal retry and lease recovery
leave progress unchanged. Settlement locks the member row, any callback rows
in slot order, then the aggregate. Cancellation locks the retained job rows
in slot order before the aggregate. Submission inserts its job rows before
reserving an aggregate slot and creating the aggregate. Retirement verifies
prune evidence and job absence before locking the aggregate gate and row.

A success callback becomes eligible when all members settle successfully.
A failure callback becomes eligible after all members settle and at least
one fails. The final settlement transaction advances at most one configured
callback and stops the unselected one. Keep both possible callback
declarations in every worker that can settle members of the batch. A
callback runs under ordinary queue leases and its own receipt transaction.
The aggregate records its selection even after its job is pruned. Initial
failure callbacks, in-process closures and external effects outside the
receipt transaction remain open.

## Installation, cancellation and retention

Register `Queue_storage.Job_batch.install` as a forward-only migration.
Apply it before deploying batch-aware workers and maintenance. Use fresh
names or versions for batch declarations and keep existing registrations
available during the rollout. The installed package ships
`queue-batch-grants.sql` and two separate optional operator grant scripts in
its data directory, typically `share/framework-queue`. The producer retains
its existing queue admission and domain write privileges. Workers can
increment success or failure and use their existing queue and receipt
privileges. The batch store holds at most 1,024 retained aggregates in
addition to the ordinary queue capacity.

A separately credentialed operator uses `Job_batch.cancellation` with
`queue-batch-cancel-grants.sql` and read access to the application's operation
and receipt evidence. The application authorizes the operator for the
original ID and exact plan. Cancellation atomically stops waiting,
unreceipted members and all dormant callbacks. It preserves any completed
members. A leased member, including an expired lease awaiting recovery,
makes cancellation return `In_flight`. A retry-waiting member whose receipt
already committed yields `Receipt_present`. The cancellation login can
update cancellation progress without batch-capacity or receipt-write access.
The database grants on those lifecycle columns apply to the shared queue.
The typed operator service enforces the batch ID, exact plan and application
authorization. Keep SQL credentials confined to reviewed operator services.

Ordinary maintenance can prune each settled member or callback after its
retention window. Batch progress survives those prunes and remains available
until explicit retirement. A dedicated operator uses `Job_batch.retirement`
with `queue-batch-retire-grants.sql` and read access to retained application
evidence. Retirement requires the original plan and ID, a terminal batch,
and exact prune markers for every reserved job. It releases one aggregate
slot. Status on a fully retired ID returns `Retired` from the retained
application evidence. This outcome confirms prior use of the ID. Exact plan
matching and progress remain available while the aggregate is retained.
Cancellation and retirement commit uncertainty both require fresh status
before taking new action.

Run `dune build @test/queue_job_batch/runtest` through the pinned switch.
From a framework checkout, run `test/queue/check_installed.py --profile release`
with Python through the pinned switch to qualify native and bytecode consumers
of the installed package. The check uses demo adapter grants from
`share/framework-queue/examples/queue-grants.sql` under the staged prefix and
applies the optional operator grants separately. Provision your application
with grants for its reviewed evidence adapter.

## Named PostgreSQL destinations

Use `Queue_declaration.declare_routed_batch_job` for independent members and
callbacks. The demo and generated starter both offer a typed scaffold.

```sh
framework-demo make:job:preview batch_notice --job-version 1 --routed-batch-job \
  --queue priority --allow-queue default --json
```

Publish the reviewed declaration with `make:job` and the same options, then
register the generated module and its reviewed handler explicitly.
`--routed-batch-job` requires `--queue` and is exclusive with `--batch-job`,
`--chain-step` and `--routed-chain-step`.

Compile a separate `Queue_producer.Job_batch.Routed.plan` from the exact
worker registry. Each position uses its explicit override, then
the optional batch-wide default, then the declaration's queue. The plan
constructor refuses any resolved queue outside its declaration's allowlist
and any member from the ordinary batch cohort. Callback reservation,
selection and cancellation retain the ordinary batch semantics.

Install `Job_batch.Routed.routing_schema` in a newly registered forward
migration after the batch aggregate schema and the standalone and chain
routing migrations. It checks the earlier version range under the table
lock before extending it. The new physical version range `196606..262140`
is disjoint from ordinary jobs, standalone routed jobs and routed chains.
Existing workers can continue serving their own cohorts. Deploy
`Queue_maintenance.prune_with_routed_jobs` with a separate named batch
resolver before admission and apply `queue-batch-routes-grants.sql`.
Every worker processing a named member must register any callbacks of its
plans, even if another worker consumes their destinations. Configure workers
for every destination used by published plans.

The optional named batch cancellation grant adds only read access to the
stored job destination. Apply it after the existing cancellation grants.
Retirement uses the existing role. Runtime worker grants for the batch
aggregate and application effects apply to the dedicated lease-budget worker
when opted in. Its v4 compiled pin distinguishes named batches from all
previous cohorts. Named membership keeps its original destination on every
attempt.

The routed transactional adapter stores the exact job identity, encoded
payload, destination, original job ID and plan digest with the domain intent.
Keep those fields through pruning and aggregate retirement. Maintenance
stores the locked terminal disposition, succeeded, failed or stopped, with
each prune marker in the deletion transaction. Status checks each succeeded
member's own receipt and reconciles the retained dispositions with the
aggregate and its eligible callback. A failed member may legitimately have a
receipt. Reconcile with fresh status after any uncertain commit. A retired
routed ID still verifies the exact plan and retained callback evidence.
Completion callbacks are reserved with the original batch and selected
atomically at terminal settlement.

Inspect v25 describes the declaration-level batch roles and queue allowlist
of the compiled application. The existing registry binds jobs, with no
registered catalog of concrete batch plans. Use the pure
`Job_batch.Routed.describe` to inspect resolved destinations for one reviewed
plan. Its output omits operation IDs, payloads, plan digests, receipts and live
status. Manual terminal replay and external broker support remain open.

Run `dune build @test/queue_routed_batch/runtest` through the pinned switch.
For the installed upgrade check, run
`python3 -B test/queue/check_routing_upgrade.py --profile release --routed-batch-only`
in a full public checkout. The [public baseline](continuous-integration.md#public-compatibility-checks)
already includes batch routing. Add `--historical` to repeat the earlier
comparison in a checkout containing revision `52e46303`. The check builds
the routed-chain worker from the selected revision and verifies it can claim its original
job after migration. It then verifies that the worker sees an empty queue when
only a batch job with the same logical identity and destination is eligible.
Both native and bytecode consumers use disposable PostgreSQL clusters.

This comparison passed for both installed consumers on PostgreSQL 15.20,
16.16, 17.12, 18.7 and 19.0 at revision `9801348`. Each run also checked
concurrent member completion, selected callbacks, rollback, lost commit
acknowledgements, cancellation permissions, receipt consistency after pruning
and shared lease budgets. [Integration fixture](../test/queue_routed_batch/test_routed_batch.py)

To check the generated application's offline batch inventory, run
`python3 -B test/queue_routes/check_discovery_installed.py --profile release`.
The installed application publishes the batch job’s allowed destinations and
callback roles alongside its existing chain plans.
