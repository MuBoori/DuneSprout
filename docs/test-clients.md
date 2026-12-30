# Test clients and test doubles

This page covers clients for HTTP and console fixtures, log capture, doubles of
[outbound calls and program runs](#outbound-calls-and-program-runs), and queue
fakes. Every OCaml example here is compiled and run by `test/guide_examples`.

Use the optional `framework-testing.http`, `framework-testing.console` and
`framework-testing.log` Dune libraries in test executables. Add `framework-testing` as a test
dependency in opam. Ordinary application compiler policy excludes the test
modules. The default Kit runtime has no dependency on either client.

## HTTP fixtures

`Framework_test_http.with_app` starts the real framework HTTP/1.1 listener
on an ephemeral IPv4 loopback port. Run it in Eio with
`FRAMEWORK_ENV=test`. `with_loopback` can instead connect to the port of
an already started fixture owned by the test. Each callback gets an
isolated client. Sessions obtained through `session` carry an opaque
cookie jar for that client and cease making requests after the callback
returns. A session allows one in-flight request. Overlapping calls
return `Busy` without changing its cookies.

Use a typed `Framework_core.Safe_url.t` for GET, HEAD and URL-encoded form
POST. Form posts send the exact loopback Host and Origin. An explicit
`csrf_cookie` adds a root-path HttpOnly session cookie as the `_token` form
value. The application still performs its usual CSRF and authorization
checks. The client does not export cookie values or automatically follow
redirects. Its cookie model handles root-path cookies from its bound
listener, including the framework's paired session issue and clearing.
Cookies carrying Secure stay in the jar for inspection and are withheld
from cleartext loopback. The test model covers these root-scoped cookies.
Browser expiry and cross-site navigation have separate browser tests.

HEAD and responses with status 204 or 304 must have an empty body.
Status 204 forbids `Content-Length`. Other HEAD responses and status 304
allow a single canonical `Content-Length` describing the representation.
The fixture rejects control characters in the status reason phrase.

Use the `expect_*` functions to assert status, response media type, local
redirect target, cookie attributes, exact text and JSON structure. Use
`expect_route` to check the compiled route entry. A failed assertion
returns a closed mismatch kind. The test client never puts received
bodies, form data, cookie values or URL targets in its errors. The wire
client opens one connection per request and reads until the fixture
closes it. It caps the HTTP head at 16,384 bytes and the body at
262,144 bytes and checks Content-Length when a body can be present.
Transfer encoding and ambiguous framing are refused.

## Console fixtures

Create a `Framework_test_console.program` with an absolute executable
path, a reviewed fixture working directory and the explicit Eio process
manager. `run` launches it directly with an empty environment and scoped
stdin/stdout/stderr. It bounds the argument count and bytes and drains
both outputs with independent limits. Assert exit status, exact streams,
JSON structure, or a v1 operation and error code using the public
assertions. Mismatches do not render the captured bytes as diagnostics.

Both clients use a five-second operation deadline and propagate parent
Eio cancellation. The HTTP client closes its outstanding connection.
The console client releases the Eio process switch, which reaps its direct
fixture child.

## Log capture

`Framework_test_log.with_capture ~capacity f` accepts a capacity of 1–4096
records. It passes `f` a `Scoped_log.Adapter.sink` for the test composition,
such as the `log_sink` of a loopback listener or a queue worker. It returns
`f`'s result with the captured records and the number dropped. Each record is
its fixed field list: `source`, `event`, `level` and `marker` for application
records, `job` for queue job-attempt lifecycle records and the optional
`trace_id`. A full or busy capture drops the record, counts it and makes the
logger report `Dropped`. When `f` returns, raises or is cancelled, the sink is
revoked: later records are dropped, uncounted and never returned. Like other
callback sinks, it records the domain that created it, and the multicore HTTP
worker bootstraps enforce that ownership (`Scoped_log.Adapter.owned_here`). The
capture itself is thread-safe (a mutex and atomics) and accepts records written
from other domains.

```ocaml
let (), (records, dropped) = Result.get_ok
  (Framework_test_log.with_capture ~capacity:16 (fun log_sink -> run_fixture ~log_sink)) in
assert (dropped = 0);
assert (Framework_test_log.expect_count records ~source:Http
          (Framework_test_log.Lifecycle Failed) 1 = Ok ())
```

`expect_event records ~at ~source event` checks the source and event of one
record. `expect_count` counts matching records. They return
`Missing_record`, `Event_mismatch` or `Count_mismatch` and compare neither job
nor trace.

## Outbound calls and program runs

`framework-outbound.fake` gives a [client](outbound.md) and
`framework-process.fake` a [runner](processes.md) that contact nothing and start
nothing. Both have the production types, so application code does not change and
cannot tell. Admission, scopes, slots, addresses, redirects, retries, limits and
the rules for unknown outcomes are the production code. Only what is outside
the application is played: the lookup of a name, the TLS helper of a
connection, the guard of a run.

Link them in test executables only. Ordinary application code cannot name them:
the policy checker refuses both, and no flag approves them. The executables of
this framework are checked not to link one; check yours too. The test process
needs `FRAMEWORK_ENV=test`; with anything else, or without it, the scope is
`Error Not_test_environment`. That guards against a mistake and is no security
boundary.

### Test an outbound call

This is application code. It gets its client from the bootstrap in production and
from the double in a test.

```ocaml
module O = Framework_outbound

let charge client endpoint ~token ~order body =
  let request = O.Request.make ~meth:O.Endpoint.Post ~path:"charges"
      ~headers:["authorization", O.Request.Secret token] ~idempotency_key:order ~body () in
  match O.call client O.Scope.ambient endpoint request with
  | Ok { O.Response.status = 201; _ } -> `Charged
  | Ok _ -> `Declined
  | Error (O.Error.Outcome_unknown | O.Error.Timeout _) -> `Unknown
  | Error _ -> `Failed

let notify client endpoint body =
  let request = O.Request.make ~meth:O.Endpoint.Post ~path:"notices" ~body () in
  match O.call client O.Scope.ambient endpoint request with
  | Ok _ -> `Sent
  | Error O.Error.Outcome_unknown -> `Unknown
  | Error _ -> `Not_sent
```

A test gives a list of steps. **One step answers one connection**, not one call:
an attempt or a redirect hop. The endpoint `billing` declares three attempts, so
a refused connection and then an answer are two steps of one call. `registry` is
the application's own registry, and `env` comes from `Eio_main.run`.

```ocaml
module Fake = Framework_outbound_fake

let test_retry env =
  let outcome, calls = Result.get_ok
    (Fake.with_client env registry
       [ Fake.fail Fake.Connect_fails billing;
         Fake.respond ~status:201 ~body:"{}" billing ]
       (fun client -> Billing.charge client billing ~token ~order:"order-1" "{\"cents\":500}")) in
  assert (outcome = `Charged);
  match calls with
  | [_; second] ->
      assert (Fake.target second = "/v1/charges" && Fake.keyed second);
      assert (Fake.body second = "{\"cents\":500}");
      assert (List.assoc "authorization" (Fake.headers second) = Fake.Redacted)
  | _ -> assert false
```

There is one record for each connection, in order. A call that is refused before
it connects leaves none. Nothing is matched on the method or the path: assert on
the record. The value of a `Secret` header and the idempotency key are not kept.
The target, plain headers and the body are your data. Do not print them. Printing,
comparing or hashing a whole record shows none of it, but `Marshal` with
`Closures` writes it all.

You name what happens outside, and the client derives the error. The same
silence is `timeout:idle` for a request that may be repeated and
`outcome_unknown` for one that may not. This application treats both as unknown:

```ocaml
let test_silence env =
  let run call = fst (Result.get_ok
    (Fake.with_client env registry [Fake.fail Fake.Silent_before_response billing] call)) in
  assert (run (fun client -> Billing.charge client billing ~token ~order:"order-1" "{}") = `Unknown);
  assert (run (fun client -> Billing.notify client billing "{}") = `Unknown);
  let code ?idempotency_key client =
    let request = O.Request.make ~meth:O.Endpoint.Post ~path:"charges" ?idempotency_key () in
    Result.map_error O.Error.code (O.call client O.Scope.ambient billing request) in
  assert (run (code ~idempotency_key:"order-1") = Error "timeout:idle");
  assert (run (fun client -> code client) = Error "outcome_unknown")
```

| Step | What happens outside |
| --- | --- |
| `respond ~status endpoint` | A complete response. `Content-Length` is written for you |
| `raw bytes endpoint` | These bytes, then a clean end |
| `Connect_fails`, `Connect_times_out`, `Handshake_times_out` | No connection, or none in time |
| `Tls_refuses reason` | The TLS profile refuses the server |
| `Ends_before_response` | The server hangs up without a byte. Repeated when the request may be |
| `Silent_before_response`, `Silent_after bytes` | Silence until the idle or the total limit |
| `Ends_uncleanly_after bytes` | The connection breaks off |
| `Drips` | A body that goes on until the total limit |
| `Helper_breaks_before_request`, `Helper_breaks_after_request` | The local TLS helper dies |

A lookup gives an address that the endpoint admits. `~lookups` changes that for a
host: `Addresses`, `Lookup_fails` or `Lookup_hangs`. An address that the
endpoint refuses ends the call before it connects, so there is no step and no
record:

```ocaml
let test_lookup env =
  let outcome, calls = Result.get_ok
    (Fake.with_client env registry ~lookups:[billing, Fake.Addresses ["10.0.0.7"]] []
       (fun client -> Billing.notify client billing "{}")) in
  assert (outcome = `Not_sent && calls = [])
```

When endpoints share a host and no one address suits them all, give one in
`~lookups`. `~disabled` starts an endpoint as if the operator's material for it were bad.

### Mistakes in the script

A step that nothing took and a connection without a step are errors of the
scope, whatever the application made of them:

```ocaml
let test_script env =
  let run steps = Fake.with_client env registry steps (fun client -> Billing.notify client billing "{}") in
  assert (run [Fake.respond ~status:200 billing; Fake.respond ~status:200 billing]
          = Error (Fake.Steps_left ["billing"]));
  assert (run [] = Error (Fake.Unexpected_call "billing"))
```

- `Invalid_script` comes before your function runs: more than 256 steps, an
  endpoint or program that is not the registered value itself, or a step that
  cannot be. The interfaces list the rules.
- When your function raises, its exception leaves the scope and the script is not
  judged. An assertion on `helper_broken` or `guard_broken` that fails is often
  the consequence of a connection or run without a step.
- An exception of the double itself is raised when your function has returned. The
  usual cause is that no descriptor is left. When your function raises too, only
  its own exception is seen.
- A file that your test left in the private directory of a runner is kept, and the
  scope raises.
- After the scope a call is `cancelled` and a run is
  `program_disabled:guard_refused`.
- Calls or runs at the same time take the steps of one endpoint or program in the
  order in which they start. Give them equal steps.

### Test a program run

```ocaml
module P = Framework_process

let make runner program image =
  match P.run runner P.Scope.ambient (P.invoke ~stdin:image program 640 true) with
  | Ok result -> Ok result.P.stdout
  | Error (P.Error.Timeout _ | P.Error.Overloaded) -> Error `Try_later
  | Error _ -> Error `Failed
```

Here **one step answers one run**.

```ocaml
module Fake = Framework_process_fake

let test_thumbnail env =
  let outcomes, runs = Result.get_ok
    (Fake.with_runner env registry
       [ Fake.finish ~stdout:"small" ~status:0 thumbnail;
         Fake.fail (Fake.Silent_after "sm") thumbnail;
         Fake.fail (Fake.Killed_by 9) thumbnail ]
       (fun runner -> List.map (Thumbnail.make runner thumbnail) ["one"; "two"; "three"])) in
  assert (outcomes = [Ok "small"; Error `Try_later; Error `Failed]);
  assert (List.map Fake.input runs = ["one"; "two"; "three"]);
  assert (Fake.arguments (List.hd runs) = ["--width=640"; "--strip"])
```

| Step | What happens outside |
| --- | --- |
| `finish ~status program` | The program reads its input, writes both outputs and ends |
| `Start_fails` | The file cannot be executed |
| `Killed_by signal` | A signal ends the program. The number is the system's, 1 to 127, and is not checked: one that a system ignores gives the same result |
| `Silent_after output` | This output, then silence until the idle or the total limit |
| `Drips` | Output until the total limit |
| `Leaves_children` | The program ends well and leaves a process behind |
| `Guard_breaks_before_start` | Nothing ran. The next run may work |
| `Guard_breaks_after_start` | `cleanup_unconfirmed`. The program stays disabled for the rest of the scope, as in production |

For an `Effectful` program every failure after the start is `outcome_unknown`,
as in production. `~on_end` is the observer of the real runner. Exceptions from
it are dropped there too, so note what it is told and assert afterwards.

The runner checks real files. So the double makes a private directory among the
temporary files and removes it at the end. `exit` inside your function, or a
signal, leaves it behind.

### Times are virtual

No limit is waited for. Each call and each run has a clock of its own that stands
still and moves only when a step, a hanging lookup or a backoff says that time
passes. A test of a 30 second limit takes a moment.

- `duration_ms`, `handshake_ms` and every other measured time mean nothing.
- A backoff is always the longest that the endpoint allows, because the real one
  is random.
- The real time decides only whether a grant has expired.
- A call and a run do not move each other's clock, and neither moves the clock of
  your application. A timeout of your own around a call runs in real time, so it
  is not a way to test one.

### Descriptors

A call on the double needs up to 8 free descriptors for a moment, and a run up to
17. The scope of a runner also holds one for each program that is not disabled.
A real run was measured to need 14, or 15 with io_uring. When too few are free, the scope
usually raises instead of ending as if an error had been scripted. Two cases do
not. A call that finds too few before its helper starts is `helper_broken`, and a
run that finds too few before its guard starts is `guard_broken`. Neither leaves
a record or takes a step, so a scope that has no step for it ends without an error.

### What a double does not show

A test can pass on a double and the real call or run can fail, because of:

- the TLS profile, the name in the certificate, the root or the CRL;
- DNS, or an address that the network refuses;
- a digest, path or owner that the startup refuses;
- a program that does not read its input, or reads its arguments differently. No
  result tells whether a scripted program read its input, or which signal ended
  it;
- the limits on processor time, memory and files;
- what the system can prove about a cleanup: every process on Linux, only the
  process group on macOS. A double answers like the system it runs on;
- the length of a real backoff, and real time in general.

**No result of a double is evidence that a request was delivered, or that a
program ran or was cleaned up.** Further limits:

- `raw ""` and `Ends_before_response` are two different ends of a connection, but
  no result tells them apart.
- A step for an `External` endpoint is not compared with a real server, because a
  local one is refused. The framework's own tests use an `Internal` endpoint for
  the same steps.
- A hanging lookup keeps its place among the lookups of the process until the
  scope ends, also when its caller gave up.
- The cap of the native helper, about 65 MiB for a whole response, holds for a
  double too.
- The caps of a process are fixed by its first client. A double uses the default
  ones, so one test process cannot mix it with a real client that has others.
- A client is used from one domain. A runner can be used from several.
- A scope that needs a grant in production needs none here. Test the refusal with
  the real command.

[What was compared with the real client and runner](verification/outbound-03-2026-12-27.md)

### When to use a real local fixture

Use a double for what your application does with an answer or a failure. Use the
real client or runner, once for each endpoint or program, for what the double
cannot show. The framework supplies no server and no program for that.

**A program.** Map the declared name to a native test program of your own in the
operator's [program file](processes.md#configure-the-operator-side), use the
installed guard, and call the same application function:

```ocaml
let test_real_program env =
  let settings = Result.get_ok (Framework_process_startup.settings_of_environment ~read:Sys.getenv_opt) in
  Framework_process_bootstrap.with_runner env settings registry (fun runner _ ->
    assert (Thumbnail.make runner thumbnail "one" = Ok "--width=640 --strip one"))
```

The test program must be a native executable and not a script. The checks of owner,
path and digest are those of production, so put it in a private directory and
write its SHA-256 into the program file for each build. An OCaml program reserves
much address space when it starts: the example declares 1 GiB.

**A server.** This works only for an endpoint that is declared `Internal` with a
loopback range, on a port that is known when the endpoint is declared. The
server is your own and must have the [TLS profile](outbound.md#the-tls-profile),
with a certificate for the endpoint's name under the root in the
[trust manifest](outbound.md#configure-the-operator-side). `localhost` often
needs [both loopback ranges](outbound.md#address-rules). An `External` endpoint
refuses loopback, so it has no local fixture. This page has no compiled example
of a server.

### Check your own test setup

From a checkout of the framework, the first command runs the examples of this
page and the tests of both doubles, the second an application that uses the
installed packages:

```sh
opam exec --root .opam-root --switch . -- \
  dune runtest --force test/guide_examples test/doubles
opam exec --root .opam-root --switch . -- \
  python3 -B test/doubles/check_installed.py --profile release
```

## Redaction sweep

Fake diagnostics never contain captured values. The sweep in
`test/fake_redaction` runs a fixture as a subprocess with fresh token-, URL-
with-password- and password-shaped sentinels. It places them in queue, batch
and chain operation IDs, keys and values, event values, mail subjects, bodies
and links, a log-emitting HTTP route and queue-source logger, HTTP client form fields,
queries and response bodies, and console arguments and stdin. For the doubles of
outbound calls and program runs it places them in a secret header, a plain
header, the query, the body, the idempotency key, a response, a program's
argument, its input and both outputs. It then drives
`Full`, `Closed`, invalid capacities and declarations, failing `expect_*`
assertions, exceptions raised inside each scope and an uncaught assertion
failure. Every error value, recording, log field list and exception text
(`Printexc.to_string`) is printed through a generic structural dump. The
driver finds no sentinel in stdout or stderr in raw, base64, base64url,
percent or hex form. Positive controls check in-process that the raw mail,
HTTP, console, outbound and process captures still return the sentinel to their caller. The raw
captures remain the caller's data. Do not print them in tests.

## Qualification

The HTTP acceptance test uses the existing account provisioning harness
and owns a disposable PostgreSQL cluster. The OCaml client handles real
sign-in denial, paired cookies, CSRF login, authenticated access and
logout. The standalone application exercises routing, redirects, JSON
and errors and cancels a pending request. Console tests exercise actual
typed CLI selection, parse and execution failure, stream limits and
waiting-child cancellation. The installed consumer runs the HTTP,
console and log capture paths without linking the Kit.

```sh
opam exec --root .opam-root --switch . -- \
  dune runtest --force test/public_test_clients test/fake_redaction
opam exec --root .opam-root --switch . -- \
  python3 -B test/public_test_clients/check_installed.py --profile release
```

## Standalone queue submissions

An application function can accept an `'a Queue_submission.submitter` from
`framework-queue.submission`. It submits one typed job to the destination
chosen by its caller. Reviewed live composition obtains that handle with
`Queue_producer.submitter` from an ordinary or routed producer.

```ocaml
let publish submitter operation_id value =
  Queue_submission.submit submitter ~operation_id value ~delay_ms:0L
```

Test composition links `framework-queue.testing` and calls the same function.

```ocaml
let result, records = Result.get_ok
  (Queue_testing.with_fake ~capacity:4 registry job (fun submitter ->
     publish submitter operation_id value)) in
assert (result = Queue_submission.Accepted);
assert (List.length records = 1)
```

Supply `~destination` to test a declared routed override. The fake records
each valid submission in acceptance order, including repeated operation IDs.
Each entry contains the logical job name and version, resolved destination,
declared enum code and delay. Operation IDs are validated and discarded.
The callback may share its submitter across fibers or domains. On return
or exception the scope closes, and later calls return `Closed`.

The fake models submission requests only. Its capacity of 1–256 bounds
the recording, and tests of database uniqueness, retries, handlers or commit
recovery use the PostgreSQL producer. For a live producer, `Accepted` includes
confirmed prior submissions, including pruned jobs. `Commit_unknown` and
`Indeterminate` require reconciliation using the original operation ID.

## Durable job-batch submissions

Application code can take a default or named submitter from
`framework-queue.batch_submission`. For example, this function requests two
named members and designates a failure callback. Its caller passes typed job
declarations, a batch key, an optional origin trace and an allowed queue.

```ocaml
module Batch = Queue_batch_submission.Routed

let publish ?trace submitter id ~member ~fallback ~priority =
  Batch.submit ?trace submitter id
    ~members:[Batch.step member true; Batch.step ~destination:priority member false]
    ~on_failure:(Batch.step fallback ()) ()
```

In reviewed bootstrap code, obtain the handle from
`Queue_producer.Job_batch.Routed.submitter ~pool ~adapter registry`. Give each
service a registry containing the declarations it may submit. For default
batches use `Queue_batch_submission` and `Queue_producer.Job_batch.submitter`.
Live `Observed` confirms a matching aggregate. `Retired` identifies prior
use under the producer's retention rules. Reconcile uncertain live outcomes
using the original ID and plan through the producer.

In tests, call the same application function inside the corresponding scope.

```ocaml
let outcome, records = Result.get_ok
  (Queue_testing.Job_batch.Routed.with_fake ~capacity:1 registry (fun submitter ->
     publish ~trace submitter id ~member ~fallback ~priority)) in
assert (outcome = Queue_batch_submission.Recorded);
match records with
| [{members=[_;second]; on_success=None; on_failure=Some _; trace=Some origin; _}] ->
    assert (second.destination = priority && origin = trace)
| _ -> assert false
```

Both backends validate 2–8 members, both optional callback slots, exact
registry membership, declaration cohort, codec values and allowed routes
through the production planner. Each record retains the ordered member and
callback names, logical versions, resolved destinations and declared codes,
plus the requested batch default and origin. The recorder discards batch keys
and application values. Repeated keys consume separate slots, including a
later call with a different origin. Capacity is 1–256 accepted calls per scope.
Separate scopes have independent snapshots. Returning or raising from the
callback closes its submitter across domains.

Use the PostgreSQL fixture for first-origin retention, commit recovery,
receipts, worker execution and transaction-bound enqueue.

## Ordered queue-chain submissions

Use `framework-queue.chain_submission` in application code. This example
submits an ordered pair and requests a failure callback for a named chain.

```ocaml
module Chain = Queue_chain_submission.Routed

let publish ?trace submitter id ~first ~second ~failure ~priority =
  Chain.submit ?trace submitter id
    ~steps:[Chain.step first true; Chain.step ~destination:priority second false]
    ~on_failure:(Chain.step failure ()) ()
```

For live named submissions, reviewed bootstrap binds
`Queue_producer.Chain.Routed.submitter ~pool ~adapter registry` using the
registry of declarations this service may submit. Test composition calls
the same application function with a scoped submitter.

```ocaml
let outcome, records = Result.get_ok
  (Queue_testing.Chain.Routed.with_fake ~capacity:2 registry (fun submitter ->
     publish ~trace submitter id ~first ~second ~failure ~priority)) in
assert (outcome = Queue_chain_submission.Recorded);
match records with
| [{steps=[head;next]; on_success=None; on_failure=Some fallback; trace=Some origin; _}] ->
    assert (head.job_name = "reports.start" && next.destination = priority &&
            fallback.job_name = "reports.failed" && origin = trace)
| _ -> assert false
```

For default chains use `Queue_chain_submission.submit`,
`Queue_producer.Chain.submitter` and `Queue_testing.Chain.with_fake`.
Both backends validate the same 2–8 ordered steps and optional success and
failure callbacks against the exact registry, admitted destinations and
declared codec. Each valid call consumes one of 1–256 capture slots. Entries
retain the declared job names, logical versions, enum codes, resolved queues,
requested chain default and optional origin. Repeating an
ID with another trace records both requests separately. The snapshot discards
the ID and application values. Returning or raising from the callback closes
all copies, including calls still validating in another domain.

Live `Observed` confirms a matching chain. `Retired` reports durable prior
use under the producer's retention rules. Reconcile `Commit_unknown` and
`Indeterminate` through the producer with the original ID and plan. Use
PostgreSQL for first-origin retention, predecessor settlement, callback
execution, receipts and transaction-bound enqueue.
