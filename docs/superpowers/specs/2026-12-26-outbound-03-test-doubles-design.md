# outbound-03: test doubles for outbound calls and reviewed programs — design

Date: 2026-12-26. Status: accepted after three rounds of an independent review (first draft FAIL: 2 Critical, 11 Important, 9 Minor; first revision FAIL: 1 Critical, 8 Important, 7 Minor; second revision PASS with 3 Minor; all accepted).
Acceptance item: `outbound-03` (config/laravel-acceptance.json): "Provide test doubles with recorded calls and failure/timeout simulation, paired with qualified real local server and process fixtures."
Governing documents: AGENTS.md; docs/superpowers/specs/2026-12-03-ocaml-framework-security-contract.md; the designs of [outbound-01](2026-12-20-outbound-01-http-client-design.md) and [outbound-02](2026-12-25-outbound-02-process-runner-design.md) with their amendments; docs/test-clients.md.

This design makes no Laravel parity or production-readiness claim. The user asked for design choices to be made without further questions, so every decision below is a **controller decision**, not a user decision.

## 1. Decisions

| # | Question | Decision and reason |
|---|---|---|
| T1 | Where the double sits | In the process manager that both engines already receive in `env`. It starts no process. A fiber speaks the protocol of the TLS helper or of the guard over real pipes. Registration, scope, admission, caps, slots, addresses, redirects, retries, the response parser, the delivery rules and the judgement of a record are the production code. |
| T2 | What the application sees | The production types `Framework_outbound.client` and `Framework_process.runner`. Application code does not change and cannot ask whether it runs on a double. |
| T3 | Who can make one | Only the restricted libraries `framework-outbound.fake` and `framework-process.fake`. The policy checker refuses both to ordinary code, and no production executable links them. These two controls are the boundary. |
| T4 | Environment | A fake reads `FRAMEWORK_ENV` once, with the function that the bootstraps use, refuses everything but `test` (unset is production) and gives the engine the constant `Test`. This guards against mistakes and is no security boundary, because whoever starts the process sets the variable. |
| T5 | Scripting | One queue of steps for each endpoint or program. One step answers **one connection** (an attempt or a redirect hop) or **one run**. A connection without a step and a step left over are both errors of the test. Nothing is matched on method or path: the record shows what was asked. |
| T6 | Faults | Named by what happens outside the engine, never by the error the caller gets: the engine derives the error. So silence is `Timeout Idle` for a GET and `Outcome_unknown` for an unkeyed POST. |
| T7 | Time | Each call or run has its own virtual monotonic clock, written for this purpose and not `Eio_mock`. It stands still. Only a step that says that a limit passes, a hanging lookup or a backoff moves it (section 3.2). The wall clock, used only for the expiry of a grant, stays real. |
| T8 | Records | One entry for each connection or run, after admission, so a call that is refused before leaves none. Entries are abstract. A `Secret` header value is not in them at all (section 2.3). |
| T9 | Drift | A closed table says for each step whether it has a real counterpart. Those that have one run on the double and on the real thing and must give the same result (section 5). |
| T10 | Fixtures | They stay in the repository. Outbound-01 Amendment 1, U6 (the TLS fixture server never ships) remains in force. An application gets documentation of what works today, not a supplied server or program (section 4). |

## 2. Interfaces

Names are binding; the plan may refine labels and order.

### 2.1 Outbound

```ocaml
type step
val respond : ?headers:(string * string) list -> ?body:string -> status:int -> Endpoint.t -> step
val raw : string -> Endpoint.t -> step       (* response bytes as they are, then a clean end *)

type fault =
  | Connect_fails | Connect_times_out | Handshake_times_out
  | Tls_refuses of Error.tls_reason
  | Helper_breaks_before_request | Helper_breaks_after_request
  | Ends_before_response                     (* retried when the request may be *)
  | Silent_before_response
  | Silent_after of string                   (* these response bytes, then silence *)
  | Ends_uncleanly_after of string
  | Drips                                    (* a body that goes on until the total limit *)
val fail : fault -> Endpoint.t -> step

type lookup = Addresses of string list | Lookup_fails | Lookup_hangs

type error = Not_test_environment | Invalid_script
  | Unexpected_call of string | Steps_left of string list
val with_client : Eio_unix.Stdenv.base -> ?lookups:(Endpoint.t * lookup) list ->
  ?disabled:(Endpoint.t * Error.disabled_reason) list ->
  Registry.t -> step list -> (client -> 'a) -> ('a * call list, error) result
```

- `respond` writes `Content-Length` when the status and the method allow a body. `content-length` and `transfer-encoding` among its headers are `Invalid_script`. For HEAD, 204 and 304 it sends no body, and a body given for 204 or 304 is `Invalid_script`. A body over the endpoint's cap is sent, and the engine refuses it.
- Without an entry in `lookups` a lookup gives one address that the endpoint's class admits. No address is ever contacted.
- `Lookup_hangs` waits until the engine waits for the resolve limit and moves the clock to it, or to the total limit when that is earlier or equal. The lookup then ends, in both cases. It also ends when the scope closes, so nothing keeps `with_client` open.
- The engine keeps the answer of a lookup for each host. Two endpoints with the same host and different `lookups` are `Invalid_script`. An entry holds for its host: another endpoint with that host and no entry gets the same answer.
- `?disabled` starts an endpoint with that reason.
- `Silent_after` a whole response is still silence, because the engine waits for the end of the stream: `Timeout Idle`. `Ends_uncleanly_after` a part of a response or a whole one is `Malformed_response`; with an empty text it is `Invalid_script`, and `Ends_before_response` is the step for that. Both ends are the helper's exit status 2.

### 2.2 Processes

```ocaml
type step
val finish : ?stdout:string -> ?stderr:string -> status:int -> 'f Program.t -> step

type fault =
  | Guard_breaks_before_start | Guard_breaks_after_start
  | Start_fails | Killed_by of int
  | Silent_after of string                   (* this standard output, then silence *)
  | Drips                                    (* output until the total limit *)
  | Leaves_children
val fail : fault -> 'f Program.t -> step

type error = (* as above *)
val with_runner : Eio_unix.Stdenv.base -> ?disabled:(Program.packed * Error.disabled_reason) list ->
  ?on_end:(run_end -> unit) -> Registry.t -> step list -> (runner -> 'a) -> ('a * run list, error) result
```

- `Guard_breaks_after_start` gives `Cleanup_unconfirmed` and disables the program, as in production. There is no other step for that error.
- `Leaves_children` ends with the first accepted status of the declaration. With another status `Exit_refused` would come first.
- The double needs no native guard and does not depend on the startup or bootstrap library. It makes one owner-only directory with an empty file for the guard, an empty working directory and one empty file for each program, because `Installation.admit` checks real files. It removes them on every way out.
- The containment is that of the system it runs on: `Tree_clean` on Linux, `Group_clean` on macOS.
- The first word of the argument vector is only a placeholder when the declaration has no `argv0`, so a record shows the arguments after it.

### 2.3 Records

`call` and `run` are abstract. Accessors give: the name; for a call the method, the target, whether an idempotency key was sent, the header names with `Plain of string` or `Redacted`, and the body; for a run the arguments after the first word and the input. The printer shows names and sizes only. Bodies, arguments and input are the caller's data and may hold secrets, because the process guide tells applications to send secrets through standard input: only their named accessors return them, and a structural dump of a record does not contain them.

The double sees wire bytes, in which a secret is plain text and cannot be recognised. So the engine gives it the description before the spawn (3.1), and the double drops the request bytes without keeping them.

### 2.4 Rules of a scope

- At most 256 steps. More than that, a name that is not registered (also in `lookups` and `disabled`), a response status outside 200 to 599 (others go through `raw`), an exit status outside 0 to 255 or a signal outside 1 to 127 is `Invalid_script`, before the callback runs.
- A connection without a step is answered as a helper that broke, a run as a guard that broke before the start, and it is noted.
- When the callback returns, `Unexpected_call` comes before `Steps_left`. Both name endpoints or programs and nothing else. The callback's value is not returned with an error.
- When the callback raises or is cancelled, that exception leaves unchanged, as with the existing fakes. The documentation says that it can be the consequence of an unexpected call.
- On every way out the client or runner is closed: a later call is `Cancelled`, a later run is `Program_disabled Guard_refused`.
- Queues and records are behind a mutex. Different concurrent calls to one endpoint take steps in the order in which they connect; the documentation recommends equal steps for such a test.
- The client can be used from one domain only, like the real one. The runner can be used from several.

## 3. Changes to the engines

All are optional arguments or additions in the restricted internal libraries. Their defaults are today's behaviour, and the facades do not change.

### 3.1 The seam

- `Client.create ?world`. A `world` is what one call uses from outside the engine: `env`, the resolver, the wait of a backoff, the draw of its jitter, and a function that is told the endpoint and `Request.recorded` of each connection. The default is what the engine uses today, and a function that does nothing.
- `Runner.with_runner ?world`, the same for each run, without the resolver and the backoff. Its function is told the declaration and the admitted invocation just before the guard is started. It cannot be taken from the frame: a guard that breaks before the start gets none, and the input is never in it.
- That function runs after the last check before the helper or guard is started, in the domain of the call or run. It must not raise.
- `Runner.with_runner ?process_slots`, the counter for the cap of the process. A run with an unconfirmed cleanup keeps its slot for ever; that is right for a real program and would exhaust a test process. Each `with_runner` of the fake makes a new counter.
- `Request.recorded`, the description in 2.3. It returns no byte of a secret.

`?observer` is not offered by the fake. The outbound engine asks for the process number on every connection, so that must not raise: it is the constant `0x7fffffff`, which no process can have on Linux or macOS. It is never 0, negative or `max_int`, which the system could take for a group or for every process.

### 3.2 The clock

- **Silence.** The step writes its bytes. In the runner it then reads the input to its end and lets Eio look at real descriptors several times, so that the engine has taken everything. It waits for an *idle* wait of the engine that began after the last move of the clock, and moves the clock to the due time of that wait, or to the total limit when that is earlier or equal. If the engine took bytes meanwhile and began a new idle wait, the step repeats this. After the total limit it moves nothing. In the runner the step answers a stop of the engine at any time, also after a cancellation or a close, as the guard does: a record with `signaled 9` and `stopped`, then exit status 0.
- The due time is read from the engine's own wait and never computed, because the engine rounds through floating point: a computed one can miss.
- **`Drips`** sends part of a valid response or output, within the caps, and then ends as the helper or guard does at its own total deadline (exit status 3; a record with `deadline`). It does not move the clock.
- **`Connect_times_out` and `Handshake_times_out`** move the clock by that limit and then report it as the helper does. When the total limit is earlier or equal, the clock moves to it and the step reports nothing. Otherwise several attempts would take no time, and a test could pass where the real call runs into its total limit.
- **A backoff** moves the clock by its length and wakes whatever is due by then, so the total limit still ends a call during a backoff. A double always draws the longest backoff, because the real one is random.
- Moving the clock of one call does not touch another call.
- The engine of the runner looks at real descriptors before it judges a limit. With a clock that stands still those looks end by the descriptor.

`duration_ms`, `handshake_ms` and every other measured time mean nothing on a double.

## 4. Real local fixtures

"Paired with qualified real local fixtures" means here: the framework's own contract suite runs the same cases on the double and

- for calls, on the real client and helper against `pq_fixture_server` or `crafted_peer.py` on loopback;
- for runs, on the real runner and guard with `guard_fixture`.

For an application the documentation says what already works, and its conditions:

- **A program:** map the declared name to a native test executable of the application in the operator's program file, and use the installed guard.
- **A server:** only for an endpoint declared `Internal` with a loopback range and a port that is known beforehand, with a server of the application's own that has the TLS profile. An `External` endpoint refuses loopback. The framework supplies no such server.

A shipped fixture server would need an amendment of U6, its own provenance and an installed-consumer test. It is not part of this item.

## 5. What each step stands for

*Real*: a case of the contract suite on both sides. *Stand-in*: the real engine with a stand-in helper or guard executable. *Double only*: no counterpart.

| Step | Counterpart |
|---|---|
| `respond`, `raw`, `Silent_before_response`, `Silent_after`, `Ends_uncleanly_after`, `Ends_before_response`, `Drips` | Real |
| `Connect_fails` | Real (a closed port) |
| `Handshake_times_out` | Real (a server that accepts and says nothing) |
| `Tls_refuses` | Real for each reason that the TLS matrix gets from a peer. Stand-in for `Resumption` and `Early_data`, which no peer in the tests produces. `Root_validity` and `Crl_stale` are real (material that expires while the client runs); their error is `Endpoint_disabled` |
| `Connect_times_out` | Real (a listener whose accept queue is full, as in `test/outbound/test_client.py`) |
| `Helper_breaks_*` | Stand-in |
| `lookups` | Stand-in: the real client with the static resolver of the restricted test seam. System DNS has no local counterpart |
| Any step of an `External` endpoint | Double only: loopback is refused |
| `finish` | Real, with what the modes of `guard_fixture` can give (`cat`, `fill`, `exit`), or with a mode added for this |
| `Killed_by`, `Silent_after`, `Drips`, `Start_fails`, `Leaves_children` | Real |
| `Guard_breaks_*` | Stand-in (the stand-in guards and the killed guard of `test/process/test_run.py`; the guard variants) |

A test reads this table from one list in the code and fails when a constructor is missing. If the implementation finds that an entry is wrong, the table is corrected here with the reason; an entry is never silently dropped.

These errors come from no step. `Grant_required` cannot occur, because only production gives it. `Grant_refused` comes from a declared scope. `Endpoint_unknown`, `Program_unknown`, `Overloaded`, the refusals of a request or an argument, `Response_too_large`, `Output_too_large`, `Exit_refused`, `Redirect_refused`, `Retry_exhausted` and `Outcome_unknown` come from the production rules.

## 6. Tests

| Control | Evidence |
|---|---|
| The real path is unchanged | The complete suites of outbound-01 and outbound-02 on both Eio backends before and after, and a check that neither bootstrap names a new optional argument |
| Errors | Every constructor of both `Error` types: the step or rule that gives it, or the reason why it cannot occur |
| Contract | Section 5: same result, code, attempts, redirects and recorded request. On the real side the suite passes a `world` with the real `env`, whose function notes the same description |
| Clock | A retry with backoff; silence that gives `Timeout Idle` when idle is below total, and `Timeout Total` when it is not; an answering call beside a silent one; a total limit during a backoff; three connect timeouts that exceed the total limit; silence after output and beside a large input; a silent run beside an answering one, also from another domain. Limits of 30 s, in under 1 s of real time. The clock cases run 50 times, on both Eio backends |
| Script | Unexpected connection, steps left, each `Invalid_script`, an exception and a cancellation of the callback, use after the scope |
| Environment | `FRAMEWORK_ENV` unset, `production`, `development` and an invalid value are refused, before the callback runs |
| Redaction | Sentinels in a secret header, body, idempotency key, argument and input: in no error, printed record or structural dump. A secret header value is reachable through no accessor. Added to `test/fake_redaction` |
| Slots | 20 scopes with `Guard_breaks_after_start`, then a good run; the counter of the process is unchanged |
| Scope end | A hanging lookup and a silent step do not keep `with_client` or `with_runner` open; the placeholder files are gone |
| Concurrency | Several fibers for both; a second domain for the runner; for the client the refusal of the real one |
| Policy | Ordinary code cannot name the fakes, directly, by alias or by functor; production executables do not link them; `config/trusted-modules.md`, the package inventory, `test/doubles/test_linkage.py` and the installed-consumer check list them (Amendment 5) |

Each control has a mutant that its test kills.

## 7. Limits to document

A test can pass on a double and fail for real because of: the TLS profile, the name or the trust material; DNS; an address that the network refuses; a digest, path or owner refused at startup; a program that does not read its input, or reads its arguments differently; the limits on processor time, memory and files; `Tree` or `Group`; the length of a real backoff, which is random; and real time. No result of a double is evidence of delivery or cleanup.

The caps of the process are those that the first client fixes, so a double uses the default values, and a test process cannot mix it with a real client that has others.

## 8. Out of scope

Recording real traffic for replay; steps computed from the request; a shipped fixture server or program; doubles for mail, queues and events, which exist; AI adapters.

## Amendment 1 (2026-12-26): the mark of a limit

Controller decisions on the additions that Task 2 proposed; the Task 2 review judges them.

- `world` has one more field in both engines: `limiting`, which is given the limit (resolve, idle or total for a call; idle or total for a run) and the clock on which the engine is about to wait for it, and returns the clock to wait on. By default it returns the clock it was given. Section 3.2 needs it: a step must know the engine's idle wait from its other waits, and a due time must not be computed. The facades and bootstraps do not name it.
- Eio rounds lengths down by one or two nanoseconds, so due times are compared with a tolerance of one microsecond everywhere. Moving the clock by a length also ends a wait that is due less than that after the end of the move. The total limit is "earlier or equal" when it is due less than that after the idle or resolve limit.
- A step that moves the clock by a connect or handshake limit longer than what is left of the total limit moves it past the total limit. The call still ends with `Timeout Total`, because the total wait is woken by the same move and the step reports nothing.
- Every case of the doubles' tests has a bound in real time that does not depend on Eio or on the engine, because a run that is shielded from cancellation would outlast `with_timeout` on a clock that stands still. The runner's double itself lets every step end at a stop.
- A hanging lookup is ended by the double when its scope closes, and an exception inside a step is noted by the double itself, because the runner's engine shows it only as a broken guard or an unconfirmed cleanup.

## Amendment 2 (2026-12-26): points of the outbound double

Controller decisions after the Task 3 review.

- `Invalid_script` also covers a response header that cannot be one header line, an entry of `Addresses` that is empty or unreadable, and two `disabled` reasons for one endpoint.
- The default address of a host is one that its endpoints commonly admit. Where the double finds none that all of them admit, the call fails visibly and the test gives a `lookups` entry.
- `Steps_left` names an endpoint or program once for each step left.
- An exception inside the double itself, in the start of a scripted helper as well as in a step or a lookup, is raised by `with_client` or `with_runner` after the callback, because the error type has no constructor for it. It never appears only as an error of the engine, unless the callback itself raises: then its exception leaves and the fault of the double is not shown.
- A hanging lookup whose caller gave up holds its place among the process's lookups until the scope ends.
- The double applies the response cap that the engine gives the helper, in the way of the helper: what the real helper would cut, the double cuts, with the same end.
- The caps of the double's client are compared with the defaults of the startup library by a test.

## Amendment 3 (2026-12-26): points of the process double

Controller decisions after the Task 4 review.

- The runner's `world` has one more field, `refused`, which is told the error when the engine's second look, between the guard's start and the program's start, refuses the run. By default it does nothing, so the real path does not change. The facade and the bootstrap do not name it, and it must not raise. The process double keeps `Guard_broken` from it, and `with_runner` raises that after the callback: a lost descriptor at that moment is no longer an unscripted error in a scope that ends `Ok`. Other refusals of the second look, such as a program that a sibling run disabled, stay errors of the runner.
- The double's working directory is compared as completely as its files before it is removed. Anything a test left there or put in its place is kept and raised.
- Checking a placeholder and removing it are two system calls. The directory is private to the user, so the gap is accepted and stated in the interface. `exit` inside the callback leaves the directory behind; that is stated too.
- A record shows no argument, input or output to printing, comparison, hashing or `Marshal` without `Closures`. `Marshal` with `Closures` writes them, as it does for the engine's own objects, and the interface says so.
- No test can show that a scripted program read its input, or which signal killed it, because the engine gives a caller neither. Both are recorded as not observable.

## Amendment 4 (2026-12-26): points of the contract suite

From the Task 5 review. All four are controller decisions.

- `Killed_by` accepts every number from 1 to 127 and does not check whether the system would end a program with that signal. One that the system ignores or does not have gives the same result as one that kills. A caller is never told the number.
- `raw ""` and `Ends_before_response` stand for two different ends of a connection, but no result tells them apart: the code and the retry are the same on the double and on the real client.
- The real side of every outbound case uses the static resolver of the restricted test seam, not only the cases of `lookups`. *Real* in section 5 speaks of the client, the helper and the peer.
- A step of an `External` endpoint stays double only in this suite. The real client is tested with an external address in `test/outbound/test_client.py`: a script stands in for the helper, the static resolver gives a public address, and nothing connects to it.

## Amendment 5 (2026-12-27): the evidence for the linkage

Controller decision during Task 6.

- The package inventory (`test/test_package_inventory.py`) looks at the demo only. That no production executable links a double is shown by `test/doubles/test_linkage.py`, from the symbols of every executable that the repository builds outside `test/`. It fails when an executable is missing from its list. The row "Policy" of section 6 names it.
- The executables of an application are outside both tests. The guide says so.
