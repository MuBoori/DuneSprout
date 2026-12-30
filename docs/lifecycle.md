# Application and request providers

`Framework_http_bootstrap.Lifecycle` composes typed providers at the reviewed
application boundary. A provider declares how to acquire a value and release
it. Constructing the plan has no startup effects.

```ocaml
module L = Framework_http_bootstrap.Lifecycle
let ( let* ) = L.bind

let plan =
  let* source = L.resource ~name:"source" ~acquire:open_source ~release:close_source in
  L.resource ~name:"adapter" ~acquire:(open_adapter source) ~release:close_adapter

let result = L.run plan serve
```

The acquisition callback receives the owning Eio switch. Register any resources
allocated during acquisition with that switch if acquisition can fail before
returning a value. Startup follows dependency order. Provider names must be
distinct within a run. A refusal stops startup, cancels outstanding children,
and releases previously acquired resources in reverse order. Use daemon fibers
for background work that should stop when the owning operation finishes.
Unexpected exceptions and cancellation propagate after cleanup. Ordinary
cleanup failures are reported with the first failed provider's name after
normal use. Later releases still run.

To give a matched handler a request-owned service, bind a provider to an existing
typed endpoint with `L.route`. Its acquisition begins after the endpoint admits
its input. The handler receives an opaque typed service and calls it with
`Framework_http.Http.call_request`. Each admitted request runs its own provider.
Leaving the handler revokes service access before the provider's children drain
and its resources release. A retained service returns `Closed` across domains,
across subsequent requests and during release. Return application values from a service operation
and keep its underlying resources in the provider closure.

The generated application uses an asset provider for listener startup and a page
provider for each home request. Its offline inspection builds the same typed
route declarations without booting the listener or acquiring either provider.

## Named dependency plans

Use `Lifecycle.Graph` when the composition root should diagnose the entire
provider catalog before startup. A key identifies one typed interface. Define
each key once and share it between declarations and consumers. Tests can
register a different implementation under the same key. Use authored provider
identifiers for key names and keep credentials in the acquisition closure.

```ocaml
module G = Framework_http_bootstrap.Lifecycle.Graph

let source = G.key "source"
let adapter = G.key "adapter"

let plan = G.compile [
  G.binding adapter ~needs:(G.require source)
    ~acquire:open_adapter ~release:close_adapter;
  G.binding source ~needs:(G.constant ())
    ~acquire:(fun () ~sw -> open_source ~sw) ~release:close_source;
] (G.require adapter)
```

`G.compile` returns a provider suitable for `Lifecycle.run` or `Lifecycle.route`
after validation. `Queue_bootstrap.Lifecycle.Graph` returns a provider for the
same attempt factory accepted by `Lifecycle.bind_job`. Use `G.map2` to combine
typed dependencies for a binding or combine the requested outputs. The two
recipes are read left to right and the mapping function runs during startup.
Keep resource allocation in the acquisition callback so it receives the owning
switch. Compiling the graph calls neither mapping functions nor resource callbacks.

The catalog accepts up to 64 bindings. Each recipe, including the requested
outputs, accepts up to 64 key references and 255 expression nodes. A constant,
key reference or `map2` adds one node. Repeated references count toward the
limit. Oversized recipes raise a fixed `Invalid_argument` at construction.

The compiler checks catalog size first, then reports the first duplicate name,
missing dependency or cycle in that precedence. It checks names in ascending
ASCII order, checks binding references before root references and validates
unused bindings as well. A missing reference identifies its dependent binding
when available. A cycle lists its closed path. A reference resolves only to the
original typed key. These diagnostics contain only authored provider names.

A compiled plan acquires only the dependencies reachable from the requested
outputs. Shared dependencies acquire once per run. Independent roots and
dependencies are visited by ascending name. Application, request and job runs
use their existing Eio ownership rules and release in reverse order. Separate
runs have separate acquisitions and values.

[Graph tests](../test/lifecycle/test_graph.ml) ·
[Loopback consumer](../test/lifecycle/test_consumer.py) ·
[Installed durable worker](../test/job_provider/check_installed.py)

## Durable job providers

Register an opt-in handler with `Queue_bootstrap.Lifecycle.bind_job` and its
existing typed job declaration. Supply a provider factory over the decoded
payload. Compose dependencies using `return`, `bind` and `resource`, just as
for the application and HTTP request lifecycle.

```ocaml
module L = Queue_bootstrap.Lifecycle
let ( let* ) = L.bind

let provider input =
  let* source = L.resource ~name:"source" ~acquire:(open_source input)
    ~release:close_source in
  L.resource ~name:"adapter" ~acquire:(open_adapter source) ~release:close_adapter

let binding = L.bind_job job ~provider (fun service context payload ->
  match L.call service payload with
  | Ok output -> finish_job context output
  | Error L.Closed -> Queue_bootstrap.Retry)
```

The worker decodes and claims each job before creating its provider. Each
attempt gets its own switch and typed service. Operations require the live
handler's executing fiber and domain. Keep provider-owned resources in the
service closure and return application values to the handler. The service,
receipt operation and scoped logger close when the handler exits or the worker
abandons its lease. The handler's exit closes access before the switch joins
children and releases successfully acquired resources in reverse order. A retry
acquires new providers on its next attempt. Provider functions receive no
receipt capability during acquisition or release.

If the worker abandons a lease during acquisition, it skips the handler and
cleans up the acquired providers. An unavailable resource requests a fenced
retry after successful cleanup. Duplicate provider names and ordinary release
failures following a returned result or an unavailable resource raise a typed
`L.Provider_failed` through the existing exceptional worker path. A release
failure preserves any earlier lost ownership or indeterminate receipt
outcome. When a receipt was confirmed before a release failure, the original
receipt remains durable and the dispatcher stops without reporting success
or requesting an immediate retry. Existing fenced recovery still applies.
[Live worker checks](../test/job_provider/test_job_provider.py) ·
[Installed queue checks](../test/job_provider/check_installed.py)

Laravel also defines a binding scoped to each request or job lifecycle. In
this framework the reviewed registration supplies typed dependencies and the
handler receives an explicit service. [Laravel scoped bindings](https://laravel.com/php/docs/13.x/container#binding-scoped-singletons)

## Request and job correlation

The demo and generated loopback listener pass the OS secure random source to
`Framework_http_bootstrap.run_validated`. Each request receives a fresh 128-bit
`Framework_core.Trace_id.t`. The listener ignores incoming trace headers,
baggage, cookies and request identifiers when constructing it.
`Framework_http.Http.current_trace ()` makes the identifier available during
live request handling, including child fibers within that request. There is no
ambient trace after the request.

A reviewed application can pass that immutable identifier explicitly to
`Queue_producer.submit_traced` or `enqueue_traced` after authorizing a single-job
operation. Reviewed event publishers can pass the same identifier to
`Queue_producer.Batch.run_traced` alongside the existing validated plan.
Register `Queue_storage.Trace.install` in a new migration after the base queue
migration. Its down action is `Queue_storage.Trace.uninstall`. Run
[the trace grants](../config/postgresql/queue-trace-grants.sql) as the migration
owner with the corresponding producer and worker roles.

Use `Queue_worker.create_traced` to load the trace through the worker role.
`Queue_bootstrap.trace` gives the handler its immutable correlation value. A
retry or idempotent submission preserves the original trace. Deleting a job
prunes its trace in the same transaction. Existing jobs without trace storage
remain eligible. The report publisher exposes `Demo_report_service.publish_traced`
and attaches one shared identifier to both report listeners in the transaction
that records the occurrence and delivery evidence. Its observation path uses the
original occurrence and job evidence when reconciling a retry or an unknown commit.

Log the fixed key and canonical hexadecimal value returned by
`Framework_core.Trace_id.log_field`. This field carries no operation key,
payload, request headers, session credential or receipt authority. Authorization
and worker lease checks are independent of correlation.

[PostgreSQL trace fixture](../test/trace/test_trace.py) ·
[Transactional event trace fixture](../test/event_publication/test_event_trace.py) ·
[Installed trace consumer](../test/trace/test_installed.py)

[Unit tests](../test/lifecycle/test_lifecycle.ml) · [Loopback and installed consumer](../test/lifecycle/test_consumer.py)

## Structured logging

Reviewed bootstrap can pass a `Framework_core.Scoped_log.Adapter.sink` to
the listener as `log_sink` or to `Queue_worker.create_logged`. The sink receives
an opaque record. Use `Scoped_log.fields` to get its canonical key/value fields.
Each scope derives its own lifecycle events and optional trace identifier from
the request or worker attempt. The transport records a generic handler exception
as `failed` and distinguishes timeout, cancellation, framing rejection and client
disconnect. The worker records a returned retry as `retry_requested`. The existing lease transitions determine the durable outcome.

Queue job-attempt lifecycle records add a fixed `job` field after `event`, in
the order `source`, `event`, `job`, then the optional `trace_id`. The value is
the canonical positive decimal job ID. HTTP records and application records
are unchanged. To correlate a `failed` attempt, match its `job` with the `id`
from `queue:failed` and its `trace_id` with the job's stored trace.

`Queue_dispatch.run` contains an ordinary handler exception to its job. The
worker has already recorded `failed` and abandoned the lease, so the existing
expiry and attempt accounting decide whether the job is retried or exhausted.
The run counts the attempt in `failed` and keeps serving other jobs. The
summary counters partition the settled attempts: uncertain commits, failed
ownership checks and lost leases are counted in `unknown`, `errors` and `lost`
even when the handler then raises, so `failed` counts only contained attempts
that still held their lease. The eighth contained failure in one run stops
admissions with `Handler_failures`. A deterministic misconfiguration, such as a
duplicate provider, therefore consumes one attempt on each of up to eight jobs
per run rather than stopping after the first. An ordinary exception raised
before the handler is entered (for example by the `started` report) is
contained the same way but produces no `failed` record.
`Queue_dispatch.is_shutdown` is the single classifier for the exceptions that
still propagate: Eio cancellation, `Sys.Break`, `Out_of_memory` and
`Stack_overflow`, including inside `Eio.Exn.Multiple` and `Fun.Finally_raised`
at any depth. Exception text is not recorded or printed.
[Dispatcher tests](../test/queue_dispatch/test_dispatch.py) ·
[Classifier tests](../test/queue_dispatch/test_shutdown.ml)

Ordinary HTTP handlers use `Http.request_logger ()`. Queue handlers obtain the
optional logger from `Queue_bootstrap.logger context`. `Scoped_log.emit` accepts
a typed level and marker. Each scope allows up to 16 application records and
rejects escaped use after the handler exits. HTTP child fibers inside the request
can log with the same quota. A job's logger is owned by its executing fiber.

Framework events use fixed labels. Application events add a closed level and
marker. A trace is the only variable text field. The record schema keeps
credentials, request metadata, SQL, parameters and exception messages out of
the sink. A sink callback must offer its record synchronously to a bounded
destination. Callback exceptions and attempted effect suspension drop the record.
The reviewed composition owns any buffering, export, and shutdown. The ordinary
compiler policy rejects direct standard stream and channel access. Pure string
and buffer formatting remain available.

For an in-memory destination, reviewed bootstrap can create a
`Scoped_log.Adapter.Buffer` with capacity 1–4096 and pass its `sink` to the
listener, worker or both. Producers try the mutex once. When it is busy or
the buffer is full, the destination drops the incoming record and counts it.
The counter update may retry under contention. Earlier accepted records stay
in insertion order. The request or worker scope's existing quota still applies.

Call `Buffer.drain` from the operator's consumer to retrieve the records and
the number dropped since the previous drain. The drop counter saturates at
OCaml's `max_int`. Drain periodically during service and once after shutdown
if the final batch is needed. Process exit discards undrained records. This
destination opens no files or sockets. Durability and export belong to the
consumer. [Interface](../lib/core/scoped_log.mli)

### Monitoring counters

`Scoped_log.Adapter.Counters` gives reviewed bootstrap fixed-cardinality
counters. `Counters.sink counters ~forward` wraps another sink, such as a
buffer or a callback: each record offered to it is counted, then forwarded
unchanged. A lifecycle record counts under its source (`http` or `queue`) and
event (`started`, `returned`, `retry_requested`, `rejected`, `failed`,
`cancelled`, `timed_out`, `disconnected`, `ownership_lost`); an application
record counts under its level (`debug`, `info`, `warn`, `error`). Every key is
present in every snapshot, and no other key exists. Each count is a
saturating atomic increment that stops at OCaml's `max_int`. It runs before
the forwarded sink and does not depend on it, so a full buffer, a raising
callback or a suspending callback drops its record but leaves it counted. No
caller-provided code runs while counting. Records that a scope refuses before
the sink (after the scope closes, or past its 16-record quota) are not
counted. The counted sink's ownership follows the forwarded sink.

`Counters.snapshot counters ~reset` reads every key. With `reset:true` each
key is read and zeroed in one atomic exchange, so an increment is never lost
or counted twice across snapshots; a snapshot is exact per key but not one
instant across keys. The counters live in the process. Reviewed composition
decides how to publish them; the framework adds no route or exporter. A
loopback listener plus worker fixture checks that a raising route counts
HTTP `failed` once, that a raising job contained by the dispatcher counts
queue `failed` once, and that a one-record buffer reports drops while the
counters still count. [Counter tests](../test/log_buffer/test_buffer.ml) ·
[Fixture](../test/monitoring/test_monitoring.py)

For a database snapshot of queue backlog, leases, retained failures and the
audit head, use [`ops:status`](postgresql.md#operator-status).

### Operator audit and command failures

The demo's production database writes are recorded by the
[operator audit](audit.md) as signed `intent` and `outcome` entries. A fatal
escape in the demo and in `framework-new` prints
`internal_error: Command failed unexpectedly (reference <32 hex>)`; for an
audited demo write the reference is the trace of its `Fatal` outcome entry
([fatal diagnostic](discovery.md)). Generated applications are not audited
yet and keep the original fixed line until
logging-03 Task 4b (historical material omitted).
Lifecycle counters, `ops:status` and the audit stay in the process or the
database; no metric export, alerting or HTTP status route is provided.

Tests can capture records with the optional `framework-testing.log` library.
`Framework_test_log.with_capture ~capacity` (1–4096) passes a sink to the test
composition and returns the records' fixed fields with the drop count. The
sink is revoked when the callback returns, raises or is cancelled.
`expect_event` and `expect_count` return closed categories. See
[test clients](test-clients.md#log-capture).

### Correlated HTTP errors

The matched route's exception boundary renders a generic HTTP 500 when ordinary
preparation or handling raises. The response uses fixed text by default. A bounded
`Accept` header can select typed HTML, `application/json`, or
`application/problem+json`. The parser honors quality weights and exact
exclusions. When no supported representation wins, the response uses fixed
text. JSON exposes the stable `internal_error` code. The framework applies
`Vary: Accept`, `Cache-Control: no-store`, and its defensive headers, including
for HEAD responses. [HTTP Accept](https://www.rfc-editor.org/rfc/rfc9110.html#section-12.5.1) ·
[Problem Details](https://www.rfc-editor.org/rfc/rfc9457.html#section-3)

When bootstrap supplies secure trace entropy, the response `X-Request-ID` equals
the canonical `trace_id` supplied to any configured lifecycle sink. The HTML shows that
reference and the JSON puts it in `trace_id`. A listener without trace entropy
omits the reference. The formatter takes only a representation and the existing
trace value. The admitted request and raised exception supply no rendered
details. A sealed browser denial retains its original response.

The real loopback fixture checks safe development and test responses, parser
bounds, raw HEAD framing, incoming identifier rejection and correlation with the
same request's `failed` lifecycle event. Malformed transport and incomplete
write outcomes retain their existing handling. [HTTP error fixture](../test/http_failure_logging/test_wire.py)

[Installed policy and request fixture](../test/lifecycle/test_consumer.py) ·
[PostgreSQL request-to-worker fixture](../test/trace/test_trace.py)
