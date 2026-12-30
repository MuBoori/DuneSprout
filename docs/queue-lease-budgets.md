# Shared PostgreSQL queue lease budgets

A worker can opt into one compiled `Queue_worker.Budget.catalog` for the
database it serves. Each group names a logical queue, one stable slot and
a maximum number of simultaneous durable leases. Groups contain the actual
typed job declarations, identified by name and version. The queue producer,
operation IDs, default dispatch rotation and published application manifests
retain their existing contracts. Jobs outside the catalog remain eligible
on the budget-aware worker.

```ocaml
let open Queue_worker.Budget in
Result.bind
  (group ~slot:1 ~name:"emails" ~max_leases:2
     [Queue_bootstrap.Declare welcome_job; Queue_bootstrap.Declare receipt_job])
  (fun group -> catalog [group])
```

A catalog accepts 1–32 groups, 1–8 distinct job declarations per group, at
most 64 jobs total and a 1–32 lease limit per group. Group names and slots
are unique. A job identity can appear in only one group. Every budget-aware
process registers the exact declarations in the catalog, even if different
processes usually service different jobs. Compiled catalog pins persist
the reviewed declaration identities and limits. Every transaction claiming
a job checks the pin for its group or the catalog's unassigned-job pin.

## Admission and expiry

A managed claim holds its one budget row lock in the same Read Committed
transaction that inspects existing leases and acquires a generation. Existing
physical queue capacity bounds the inspection to at most 4,096 retained job rows,
and a group performs at most eight counts. Workers in a different group
use independent budget rows. At capacity, the due query selects only an
eligible expired lease, even if a ready job has an earlier due timestamp.
Blocked ready jobs keep their attempts. Expired leases continue to consume
a slot until resolved by existing generation recovery and settlement. This
prevents a backward database clock adjustment from resurrecting capacity
that was lent to another row. Renewing a lease consumes its current slot.
Release, terminal settlement and exhaustion all release a slot through the
existing job lifecycle. A failed or uncertain claim uses the existing worker
outcome and durable generation rules.

The budget measures durable leases across reviewed workers. Broker priority
and per-group backlog remain separate features. The existing dispatcher
limits still bound slots, selected jobs and run time in each process. A
process that survives after losing its lease remains subject to the existing
fenced receipt checks.

## Reviewed rollout

1. Link the exact catalog, use `Budget.schema catalog` in a fresh reviewed
   migration, and deploy budget-aware worker code. Keep any previously applied
   migrations intact. Provision the dedicated local `framework_budget_worker`
   login without role memberships or administrative privileges.
2. Stop and drain all previous workers and remove any alternative credential
   with worker access. Inspect direct, inherited and switchable privileges,
   owner-controlled functions and job-table access relevant to the application.
   The standard example cutover covers the stock `framework_worker` and
   `framework_budget_worker` roles. It locks the budget and queue tables,
   removes table and column grants from the old role, refuses effective
   residual access and grants the new role narrow queue privileges. It also
   refuses any other login outside the queue owner and superusers with direct
   or reachable UPDATE privilege on the claim's `attempt` column. Standard
   cancellation and retention grants keep their narrower authority.
   The old role cannot claim under its previous login, including from an
   earlier installed binary. The cutover verifies PostgreSQL ACLs and role
   memberships at installation. It refuses pre-existing grants that can
   change budget pins, rows or job columns outside the worker contract. On
   PostgreSQL 17 and later it checks effective MAINTAIN for both worker roles.
   It also refuses row-level security on either table so the budget counts
   every retained lease. Operators control owner-defined functions, later
   ACL or visibility changes and the new credential. Grant the new role
   only its reviewed application receipt and optional chain, batch, trace or
   uniqueness relations. Reserve its credential for the new reviewed worker.
3. Compose `Queue_worker.create_budgeted ~budgets:catalog` with a pool for the
   dedicated login. A current no-catalog worker using the dedicated login
   refuses before selecting a job. A budgeted worker connected as an ordinary
   login also refuses. The worker checks its actual PostgreSQL checkout login
   rather than deriving it from the configured URL.
4. Change a catalog only through a separately reviewed maintenance window.
   Drain workers, review existing leases and update the installed pins and
   compiled code together. Workers with stale pins refuse. The provided v1
   migration helper installs a new catalog and grants no online editing
   authority.

The installed queue package provides this guide, the cutover SQL and the
versioned budget schemas in its share area. `Budget.inspect catalog` uses v1
for ordinary jobs, v2 for standalone named jobs, v3 for named chains and v4
for named batches. Each cohort has a distinct durable pin and uses the same
dedicated worker cutover. The projection describes the compiled groups and
declared job identities. It runs offline and reports no live jobs, leases,
payloads or database credentials.

Run `dune build @test/queue_budget/runtest` through the pinned switch. The
fixture submits typed jobs under a separate producer account, exercises
competing worker processes, kills one worker and waits for the real lease
boundary, and checks fenced receipts, stale ownership, catalog mismatch and
the legacy login cutover. [Discovery schema](queue/queue-lease-budgets-v1.schema.json)

Run `python3 -B test/queue/check_installed.py --profile release --budget-only`
through the pinned switch to exercise the same fixture against staged native
and bytecode consumers.

## PostgreSQL version qualification

At `789e0f3`, the release queue fixture and all 66 database integration cases
passed on PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0 using independent
disposable clusters. The cutover refused direct, public and reachable
`MAINTAIN` grants on versions that support them. Each version exercised
contending workers, a two-lease group and recovery after worker process loss.
The prepared role check returned the backend login on the same checkout
that verified its privileges. Existing worker, chain, batch, dispatch and
trace regressions also passed on 15.20.
