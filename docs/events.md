# Typed events and listeners

The `framework-events` package provides typed synchronous dispatch. Ordinary services call `Framework_events.publish` using a publisher supplied for one particular declaration. A reviewed composition root registers listeners and issues publishers. Synchronous dispatch needs no database. The default kit also provides a separate durable PostgreSQL publication path for report requests.

An ordinary listener can use the public facade alone.

```ocaml
let index_requested mode : Framework_events.decision =
  match mode with `Summary | `Count -> Accept
```

The composition root explicitly names each event, listener and binding. This example constructs a registry and its event-specific publisher.

```ocaml
module B = Event_bootstrap
let ( let* ) = Result.bind

let assemble () =
  let* event = B.enum ~name:"report.requested" ~version:1
    [`Summary, "summary"; `Count, "count"] ~equal:( = ) in
  let* index = B.listener event ~name:"report.index" ~version:1 ~slot:0 ~order:10 in
  let* registry = B.registry [Event event] [Listener index] [B.bind index index_requested] in
  B.publisher registry event
```

Publish validates and canonicalizes the immutable enum value. Accepted listeners run sequentially by ascending declared order. A refusal or ordinary exception ends invocation and returns the steps already attempted, including the failing listener and its closed disposition. A duplicate publish is a new invocation. Previously applied effects belong to their listener. Cancellation, stack exhaustion, out-of-memory and user interruption propagate, including when Eio reports them in an aggregate exception. A reviewed synchronous handler can block the caller. Registry-wide recursive or concurrent publish returns `Busy`. A separate registry has its own admission state.

Each registry accepts up to 64 distinct event name/version pairs and eight listeners per event. Each event needs an explicitly bound listener. Event and listener names use 1–64 bytes of lowercase ASCII identifiers, with an initial letter and subsequent lowercase letters, digits, underscore, dot or hyphen. Versions span 1–65,535. Listener slots span 0–7 and order spans 0–65,535. Within one event, names, slots and order values are distinct. A codec accepts 1–32 immutable enum values with distinct printable ASCII codes of 1–32 bytes. Supply a stable, total equality function for those values. Assembly checks the original typed event and listener identities. Recreating the same labels produces a distinct declaration.

`Event_bootstrap.descriptions` exposes immutable event and subscriber metadata in deterministic order. The default kit’s offline inspector lists the version 1 account-notice and report events. The account-notice plan has one queued listener and the report plan has two. Each listener descriptor comes from the same checked plan that supplies its worker job. Applications that assemble their own catalog can link the optional `framework-events.discovery` library and use `Event_discovery.entries catalog` for the same inspect entries. Entries are ordered by event name and version, then by declared subscriber order within each event. Each entry includes the declared payload codes. Queued subscribers also declare the slot, job name and job version. Slots identify deliveries across retries independently of subscriber ordering. Inspection runs entirely against the registered declarations.

External test roots can explicitly link `framework-events.testing`. `Event_testing.with_fake ~capacity event f` supplies a publisher to `f`, records up to 1–256 successful canonical codes, and returns the callback result and codes in acceptance order. Accepted fake calls yield an empty listener-step list. The fake releases its declaration and captured list on scope exit, including exception and cancellation. A full recorder returns `Full`, and a publisher retained beyond its callback returns `Closed`.

Compile ordinary listeners with an explicit dependency on `framework-events`. Keep registration, capability issuance and the testing library in separate reviewed compilation units. During a framework HTTP request, synchronous dispatch, dispatch after a confirmed commit, and same-process queued event delivery run listeners in a joined child fiber under the caller’s cancellation context. Framework dispatch removes the active HTTP request scope before entering that fiber. A listener and its descendants cannot resolve the caller’s request services, access its request logger or trace, or reuse its fiber-owned storage or cache borrows. The caller regains its request scope on normal return, exception and cancellation. A queued listener can still use its own explicitly granted worker provider, receipt and stored origin trace.

Plain data already handed to application code can be captured and read. Review other captured capabilities and apply compiler policy to the actual application listener units. The policy/installed checks exercise hidden owner modules, aliases, typed publisher misuse, an ordinary listener and independent native and bytecode consumers. [Public API](../lib/events/framework_events.mli) · [Bootstrap API](../lib/events/bootstrap/event_bootstrap.mli) · [Scoped fake](../lib/events/testing/event_testing.mli) · [Installed request-scope checks](../test/events/request_isolation.ml)

Run `python3 -B test/events/check_installed.py --profile release --with-postgres` in the pinned switch to exercise independent native and bytecode consumers, compile-time restrictions and after-commit listeners on owned PostgreSQL clusters.

## Best-effort notifications after a confirmed commit

A reviewed application service can authorize a local synchronous event for use after a PostgreSQL commit. Bind a checked event through `Event_after_commit.bind registry event`. Use `Event_after_commit.run` to own the service transaction and give ordinary application code a typed deferred publisher. The example accepts the bound target and a repository operation that writes in the supplied work unit.

```ocaml
let save_and_notify ~pool ~target ~write payload =
  let ( let* ) = Result.bind in
  Event_after_commit.run ~pool (fun work scope ->
    let* saved = write work in
    let publisher = Event_after_commit.publisher scope target in
    let* () = Framework_events.defer publisher payload
      |> Result.map_error (fun _ -> Framework_db.Error.Invalid_data) in
    Ok saved)
```

The transaction accepts up to eight notifications across its targets. Each defer validates the payload and stores its canonical enum code. Call it on the work's original fiber between repository joins. Invalid input, excess capacity and concurrent staging veto active work even if caught. A publisher retained after its callback returns reports `Closed`. Rollback and an uncertain commit discard the whole list. Reconcile uncertain business state independently before any fresh action.

After confirmed commit and checkout release, notifications launch in staging order. The confirmed value and each event's dispatch outcome are returned together. A refusal, ordinary listener exception or busy publisher has its own synchronous report. Later notifications can still run. Cancellation detected before launch leaves remaining notifications `Not_started`. Cancellation during dispatch records `Interrupted`. Aggregate exceptions that contain a shutdown cause propagate. Earlier listener effects may have occurred. A process exit or fatal runtime exception after commit can lose a notification or its report. Cancellation during commit can prevent confirmation from reaching the caller. The caller's cancellation context remains active. Use durable report publication when local worker recovery is required. [After-confirmation API](../lib/events/after_commit/event_after_commit.mli) · [Real PostgreSQL checks](../test/event_after_commit/test_confirmation.py)

## Durable report requests

Use `framework-demo schema --operation event:status --json` to retrieve the shared output contract offline. It specifies the two ordered listener records, the status-only `not_observed` outcome and the operation-specific diagnostics. [Event command schema](event-output-v2.schema.json) (adds `audit_unavailable`; [v1](event-output-v1.schema.json) for older binaries)

A fresh `event:publish` commits one report request, its occurrence, a two-listener plan and both queue jobs in one transaction. The producer locks the queue gate first and then the occurrence gate. Status locks any present delivery jobs before checking processing state and receipts. The report service validates the original slots, listener versions, job identities, projections and prune markers before returning an observation. Processing can continue independently for either listener.

The caller retains the 24-character lowercase hexadecimal occurrence ID and original report mode. Repeated publication observes the committed plan. A changed mode returns conflict. An uncertain commit requires a fresh status observation. The queue holds at most 4,096 physical jobs, and the report service retains up to 4,096 occurrences. Pruning returns queue capacity and preserves the occurrence, delivery markers and receipts for subsequent reconciliation. The retained-occurrence limit still applies after pruning.

Each worker uses a checked local adapter. A successful receipt and its matching index or audit projection share one transaction. Redelivery verifies the existing pair. A listener can explicitly return `Retry` for a known retryable outcome. The dispatcher reschedules that delivery and continues admitting eligible work. A lost receipt commit acknowledgement stops new admissions in that run with an indeterminate outcome. Inspect the occurrence on a fresh connection to distinguish a committed receipt from work that remains unconfirmed. A fresh healthy dispatcher can process unrelated eligible work. Once its original lease expires, the reviewed report adapter can verify the committed receipt and settle the existing delivery without applying the effect twice. An ordinary listener exception is contained to its delivery: the attempt is recorded as `failed`, its lease is abandoned and later retried or exhausted under the existing attempt accounting, and the dispatcher keeps serving other deliveries until the eighth such failure in one run stops admissions with `handler_failures`. Cancellation, interruption, out-of-memory and stack overflow, including their wrapped forms, still abort the dispatcher. Queue handler registration alone cannot prove that arbitrary side effects can be replayed safely. The version 1 plan supports exactly the two named local effects. Remote broker delivery and later plan-version decoders remain open. [Commands and roles](postgresql.md#local-report-event-publication-and-status) · [Service tests](../test/event_publication/test_service.py) · [End-to-end workflow](../test/event_publication/test_publication.py)
