# PostgreSQL queue uniqueness

Applications can opt in through `Queue_declaration.declare_unique_job` for a
finite typed payload codec. The declaration maps each allowed payload to a
checked `Queue_declaration.Uniqueness_scope.t`. A scope contains 1–64 bytes from
lowercase ASCII letters, digits, colon, period, underscore and hyphen. Use
stable application identifiers and keep secrets out of scopes. Distinct payloads
can share a scope.

Uniqueness covers one standalone active job per job name, version and scope in
a PostgreSQL database. The reservation begins in the enqueue transaction,
including for delayed jobs, and survives queue retries, lease expiration and
process restarts. The worker releases it in the same transaction that confirms
success, rejection, exhaustion or quarantine. Lease ownership and receipt
checks still fence worker mutations. This feature covers uniqueness throughout
the active lifecycle. It has no independent TTL or release at processing start.
Event and schedule delivery batches use their existing occurrence and slot
contracts, including any separately provisioned scheduling mutex.

Use `Queue_producer.submit_with_uniqueness` (or
`submit_traced_with_uniqueness`) to distinguish `Active_duplicate` from the
usual `Submission` outcome. Suppression consumes neither queue capacity nor an
operation ID and creates no domain evidence. A prior operation ID follows its
own exact intent, status and reconciliation rules. Existing submission
functions and transaction-composed `enqueue` return conflict on suppression.
For `enqueue`, that refusal vetoes all writes in the surrounding transaction.
After an uncertain commit, use the exact operation ID, payload and delay in a
fresh status check.

## Installation and operator retry

Register `Queue_storage.Unique.install` in an explicit application migration
and apply it before enabling a unique declaration. Use a forward-only migration
so rollback cannot discard active reservations. Give the producer and any
separately credentialed retry operator SELECT and INSERT on
`public.fw_job_uniqueness_v1`. Give workers SELECT and DELETE. Each login also
requires its existing queue and domain grants. See
[the producer and worker grants](../config/postgresql/queue-unique-grants.sql).
If you provision a retry login, also apply the
[separate retry grants](../config/postgresql/queue-unique-retry-grants.sql)
after granting its ordinary queue access. The installed queue package ships
both scripts and this runbook in its data directory, typically
`share/framework-queue`. The application owns its migration manifest and
domain-level grants.
Ordinary registrations write no uniqueness rows. The database unique
constraint guards admission and the restrictive foreign key blocks pruning a
job that still owns a reservation.

Deploy a new job name or version when opting an existing registration in or
changing a scope mapping. Keep the previous declaration available while it has
active jobs or needs reconciliation. Different names and versions have
independent reservations, so drain the old registration first if the
application requires exclusion during a version transition. All producers and
workers sharing a job name and version must use the same compiled declaration.
Missing or inconsistent reservations for a known active job fail closed.
Inspect stalled jobs through reviewed queue maintenance before deciding how to
recover. An active reservation remains until terminal settlement.

A reviewed operator service may call `Queue_producer.retry_exhausted` inside
`with_admission` with the retained source job ID, its original operation ID and
a fresh replacement operation ID. The service checks the source is exhausted
and receipt-free, derives its original typed payload from the bound domain
adapter and enqueues the replacement with zero delay under the same
uniqueness policy. Application-specific retry lineage or source retirement
belongs to that same reviewed service. If policy permits only one replacement
per original job, persist that lineage under admission before committing. When a commit is uncertain, reconcile
the replacement operation ID before taking fresh action. No business effect
outside the existing receipt transaction gains stronger delivery guarantees.

Run `dune build @test/queue/queue_uniqueness` through the pinned switch. The
fixture owns its PostgreSQL cluster and runs independently credentialed
producer, worker and retry processes. The installed-consumer gate
`opam exec --root .opam-root --switch . -- python3 test/queue/check_installed.py --profile release`
stages the packages and runs the same database checks with external native and
bytecode executables.

The pooled producer/worker benchmark measures enqueue and settlement separately
with a matching business receipt for each accepted job. [PostgreSQL 19 measurements](verification/benchmark-queue-uniqueness.md)
