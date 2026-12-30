# Named PostgreSQL queues

The ordinary PostgreSQL queue uses the existing default path. Standalone jobs
can opt into a durable, named destination with
`Queue_declaration.declare_routed_job`. Each declaration supplies one default
and up to seven other distinct queues. `Queue_declaration.Queue.make` accepts
1–32 lowercase ASCII bytes with an initial letter followed by letters,
digits, underscores or hyphens.

Preview a routed job with the demo or generated application CLI.

```sh
framework-demo make:job:preview deliver_notice --job-version 2 --queue mail \
  --allow-queue urgent --allow-queue bulk --json
```

Use the same arguments with `make:job` to create the reviewed source. Each
`--allow-queue` adds a distinct override and requires `--queue`. Explicit
`--queue default` selects the routed cohort for the queue named `default`.
Omitting both options generates an ordinary job. Chain and batch scaffolds use
their existing declaration modes. Register the generated module and its
reviewed handler, rebuild, and check the default and allowed destinations with
`inspect --json` using the compiled v23 schema. Generation and inspection are
offline. Follow the deployment steps below to apply the routing migration and
grants and compose the runtime roles.

Bind a producer with `Queue_producer.bind_routed` and the exact registered job.
Omit `destination` to use the declared default or supply a typed queue from its
allowlist. Binding rejects an unregistered override. The binding fixes the
destination for submission, tracing, retry, transaction-scoped enqueue and
status. Operation IDs, codec, physical admission cap, lease lifecycle, local
receipts and commit-unknown outcomes keep their existing contracts.

The routed adapter records the logical name, version and destination in the
application's durable operation evidence in the same transaction as the job. It returns that
destination on observation and retains it with the prune marker. Use a
coherent operation evidence store across bindings that share operation IDs.
Reusing a routed ID with another destination conflicts, including after
pruning. Producer status and retry verify that the live destination agrees with the
domain evidence. The routed retention adapter receives the locked destination
and verifies its durable marker against that evidence. A retry uses a fresh operation ID and the
original queue. Unique jobs still reserve their declared scope by logical job
name and version across all destinations.

## Worker order and the old cohort

Compose `Queue_worker.create_routed` with a list built by
`Queue_worker.preferences`, then call the ordinary `Queue_dispatch.run`.
A worker accepts one to eight distinct ordered queues and requires an eligible
job for every selected queue. Each poll visits the highest-priority queue
first. Within a queue it rotates across registered eligible job identities. Repeated
bounded runs retain those cursors for the same preference and eligible registry.
For each identity, PostgreSQL selects by due time and then by job ID among
unlocked rows. An empty pass through one queue proceeds to the next queue.
The bounded pass can visit up to 64 registrations in each of eight queues.
Strict preference can starve lower queues under sustained higher-priority work.
This is queue selection priority rather than per-job priority or FIFO across
different job identities.

Ordinary jobs can also participate in `default` on a routed worker when its
registry supplies them. A compiled registry still has a single declaration
per logical name and version. Different worker cohorts can use the same
logical identity when the application deliberately registers and maintains
each cohort independently. A separately declared routed job uses the existing
PostgreSQL lease and receipt row with a different physical version range.
Logical versions remain 1–65,535. A routed record encodes logical version
`v` as `65,535 + v` in storage. Old workers can issue claims only for logical
versions and therefore cannot consume routed records under that identity.
A routed operation verifies its stored destination under the job lock,
including on renewal, receipt and settlement.

Per-group lease budgets count routed job leases across destinations. A budget
catalog with routed members emits the v2 projection and includes the cohort
in its installed pin. Catalogs containing only ordinary members retain their
existing v1 projection and pin. When a deployment changes a budget catalog,
use the documented drain and pin-update procedure.

## Deploying and retaining routed jobs

1. Add a reviewed migration with `Queue_producer.routing_schema`. It takes a
   PostgreSQL relation lock and validates all existing physical versions in
   the legacy range before accepting the routed range. It adds
   `queue_name` with the legacy `default` default, an ordered-claim index and
   a check for the combined version range and the ordinary row's default
   queue. Existing checksums and populated rows are preserved. The table
   bounds the destination field. The typed declaration and claim enforce
   the canonical name and registered allowlist.
2. Install the packaged `queue-routes-grants.sql` to add destination insertion
   and read permission for the existing producer login. Keep its destination
   update privilege absent. A reader with the standard worker or maintenance
   table SELECT grant can read the new column. Existing worker claims retain
   their mandatory generation and role checks.
3. Replace earlier maintenance workers and commands with maintenance that calls `Queue_maintenance.prune_with_routes` before
   the first named submission. Supply ordinary and routed resolvers
   separately. A routed resolver sees the logical identity and its marker
   receives the locked stored destination. Workers without the bound
   route-aware declaration continue serving only their ordinary cohort.
   A frozen maintenance binary can pass a routed row to an unrestricted
   resolver. The current ordinary-only maintenance entry points stop before
   invoking such a resolver. Failed-job inspection in the new binary projects
   the logical name and version from the exact registered cohort.
4. Start the routed worker and producer composition. Use a fresh logical
   version when converting an existing job unless its application explicitly
   supports both cohorts and their shared operation evidence.

`Queue_worker.inspect_routes` is an offline projection of a registered catalog
and declared worker order. The installed queue package ships the named routing
and v2 budget schemas. Compiled application inspect v23 includes each routed
job's default and allowlist along with existing application metadata.
Ordinary apps retain their existing manifest versions and output. Both
projections describe policy configuration.

Named batches have a separate opt-in. Queued event deliveries and scheduled
jobs continue on their current default path. [Named batches](queue-batches.md#named-postgresql-destinations).

The owned PostgreSQL fixture checks migration refusal and prior checksums,
mixed cohorts, queue order and ties, trace and uniqueness evidence, delayed
commit acknowledgement, retention, retry and shared budgets.
[Routing fixture](../test/queue_routes/test_routes.py) ·
[Routing schema](queue/queue-named-routing-v1.schema.json)

Run `dune build @test/queue_routes/runtest` through the pinned switch. The
installed gate is `python3 -B test/queue/check_installed.py --profile release --routes-only`.
To test a worker from the first public import, run
`python3 -B test/queue/check_routing_upgrade.py --profile release --routes-only`
through the pinned switch. The [public baseline](continuous-integration.md#public-compatibility-checks)
already includes routing support. To repeat the earlier pre-routing comparison
add `--historical` in a checkout containing Git revision `789e0f3`.
The check stages the selected revision in a temporary prefix, links a worker,
then tests it alongside independently installed native and bytecode routed
workers on disposable PostgreSQL. Both cohorts register the same maximum
logical version. The old executable can claim the ordinary row and sees no
eligible job once only its routed counterpart remains. Omit `--routes-only`
to include all installed queue scenarios, as in the full workflow.

The frozen-worker comparison passed on PostgreSQL 15.20, 16.16, 17.12,
18.7 and 19.0 with the pre-routing worker rebuilt from `789e0f3`. Each
version used a fresh local cluster and exercised migration refusal, mixed
cohorts, reconciliation after a lost commit acknowledgement, durable receipts,
retry, pruning and lease budgets.
On 19.0 the full installed suite also ran native and bytecode consumers
against the same frozen binary. [Upgrade check](../test/queue/check_routing_upgrade.py)

## Ordered chains with named destinations

Declare routed members with `Queue_declaration.declare_routed_chain_job` and
build a `Queue_producer.Chain.Routed.plan`. Every ordered step and configured
callback must come from a routed-chain declaration in the supplied registry.
A step or callback override takes precedence over the optional chain-wide
default, followed by the job's declared default. The resolved queue must be
in that declaration's allowlist before the plan can be published. Ordinary
chains continue using their original plan and producer interfaces.

Preview a typed routed member or callback with the demo or generated app CLI.

```sh
framework-demo make:job:preview deliver_chain_notice --job-version 1 --routed-chain-step \
  --queue mail --allow-queue urgent --json
```

Use the same arguments with `make:job` to create the source file, then register
its reviewed handler and the chain plan. Choose `--routed-chain-step` as the
only job mode. It requires a default queue. Preview and source creation are
offline.

Install `Chain.Routed.routing_schema` in a new forward migration after
standalone routing and the existing chain and callback migrations. The
migration validates the prior physical version range before widening it
under the same table lock and transaction. It changes the admissible physical
version range from `1..131070` to `1..196605`. Rows for routed chains occupy
`131071..196605`, while their declared versions remain `1..65535`. The
constraint checks cohort ranges and preserves the ordinary default queue.
The typed producer, worker and retention adapter check each actual named
destination against the declaration and membership evidence.

Install maintenance using `Queue_maintenance.prune_with_routed_chains` and
apply `queue-chain-routes-grants.sql` before admitting routed chains. Its
separate resolvers can retain a standalone job and a routed chain job with
the same logical identity during rollout. If using the dedicated chain cancellation
login, also apply `queue-chain-routes-cancel-grants.sql` after the existing
chain cancellation grants. Existing ordinary and standalone routed workers
can serve their own cohorts while routed-chain workers are rolled out. Every
routed-chain worker that can settle a step must register all successors and
callbacks of that plan. The worker may activate a successor on a queue it
does not consume. Register independent consumers for all admitted destinations.
Frozen maintenance with an unrestricted resolver must be retired before
admission. Budgeted workers need immutable pins generated for the intended
routed-chain cohort and the existing dedicated role cutover.

The application supplies the trusted transactional intent and receipt
adapter. Record the logical identity, encoded payload, resolved destination,
plan digest and original job ID with the application intent. Keep these
fields with each prune marker for reconciliation. Retrying a live attempt
uses its stored queue. Terminal operator resubmission and named routing for scheduled jobs and
queued events remain open.

Inspect v24 exposes routed-chain job declarations and per-member queue
destinations for registered plans, including configured callbacks. Budget
catalog v3 distinguishes these plans' job cohort in the pin. These offline
contracts disclose static policy. They carry neither live queue state nor
operation keys, plan digests or selected payloads.

Run `dune build @test/queue_routed_chain/runtest` and
`python3 -B test/queue/check_routing_upgrade.py --profile release --routed-chain-only`
through the pinned switch. The installed check builds the standalone named-queue
worker from the first public import, then uses it alongside native and bytecode
routed-chain workers on disposable PostgreSQL. To repeat the pre-chain comparison
below, add `--historical` in a checkout containing revision `1659c98`.

The installed release comparison passed on private PostgreSQL 15.20, 16.16,
17.12 and 18.7 clusters at `3ad0d448`, and on 19.0 at `a3b28c99`.
Both native and bytecode consumers exercised the same frozen worker, including
a positive claim for its original job and an empty claim for the routed chain
with the same logical name and version. The suite also removed a predecessor
receipt after pruning while the success callback was waiting. Status reported
an indeterminate outcome until the fixture restored that receipt.
[Upgrade fixture](../test/queue_routed_chain/test_routed_chain.py)
