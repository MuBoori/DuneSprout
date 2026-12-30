# DuneSprout benchmarks

The coding trials measured first submissions. The HTTP trials measured
requests served. The incremental build used the initial DuneSprout import.
Each result describes one workload and revision.

## AI coding

An independent coding agent started from a generated authenticated application
and built a private Service Desk. It had to design the schema, repositories,
ownership checks and durable background work. Users create projects, open and
close tickets and see a receipt once a worker finishes. Two concurrent closes
must produce one winner. Restarting the worker must not duplicate receipts.

The evaluator froze each first submission before feedback. The 40 scored
checks included development and release builds, migration replay, separate
PostgreSQL roles, browser forms, CSRF, cross-account access, concurrent closes
and worker behavior. The original and consolidated-guide trials used byte-identical briefs
and scoring rubrics. The agent could build locally. The evaluator ran the
database tests separately.

| Selected trial | Scored checks | Cached input | Uncached input | Output | Total tokens |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original starter | 40/40 | 867,511 | 43,390 | 7,556 | 918,457 |
| Typed queries and one verification command | 40/40 | 518,802 | 28,757 | 4,690 | 552,249 |
| Short README | 40/40 | 593,491 | 27,836 | 4,900 | 626,227 |
| Consolidated account guide | 40/40 | 558,620 | 34,730 | 4,941 | 598,291 |

The consolidated guide used 320,166 fewer tokens than the original (34.9%).
Most of the difference came from cached input.

### CLI follow-up

The two medium-effort runs below used the same model, brief and scored
rubric. The new trial used the public source revision `4199501`. The earlier
CLI trial used extra-high effort, so its time and token totals have an
additional confounding factor.

| DuneSprout run | Effort | Scored | Tool calls | Total tokens | Elapsed seconds |
| --- | --- | ---: | ---: | ---: | ---: |
| Consolidated account guide | Medium | 40/40 | 16 | 598,291 | 202.728 |
| Unified CLI | Extra high | 40/40 | 29 | 1,455,949 | 300.021 |
| Context and verify | Medium | 40/40 | 14 | 456,208 | 140.823 |

The last total includes 429,336 cached input tokens, 22,507 uncached input
tokens and 4,365 output tokens. With two simultaneous closes, one succeeded
and the other received 403. The evaluator also observed PostgreSQL refuse a
cross-account reassignment. A passing submission does not establish that
arbitrary generated code is safe.

Totals count the coding agent’s input, including cache reads, plus output.
They exclude grading. Each row represents one run. Starter code, tooling,
documentation and build profiles varied. These observations cannot isolate
the effect of a single feature or predict API cost.

### Three-framework pilot

Three fresh agents received the [same Service Desk brief](../test/service_desk/TASK.md).
Each used the same model build at medium effort, worked offline on a warm
starter and submitted once. All three apps enforced owner separation over
HTTP, allowed one of two simultaneous closes, survived a restart and showed
one receipt after the worker ran twice.

| First submission | Passed | Defects | Calls | Cached input | Uncached input | Output | Total tokens | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 40/40 | 0 | 18 | 609,422 | 25,307 | 4,785 | 639,514 | 152.354 |
| Laravel Go | 40/40 | 0 | 18 | 696,028 | 32,925 | 5,654 | 734,607 | 178.942 |
| Laravel Rust | 39/40 | 1 | 32 | 1,415,623 | 41,172 | 7,472 | 1,464,267 | 271.321 |

The Rust submission's setup guide granted its worker read access to all
ticket columns. PostgreSQL confirmed that this included private titles.
The worker succeeded again with reads limited to ID and state. The
`restricted_roles` check counts that excess grant as one defect in the
submission. All three passed the 32 user-facing checks.

All three solutions used a conditional update. DuneSprout stored a native
job in the same transaction. Both Laravel apps used a pending ticket as
a durable work item. Each desk has a different capacity and failure model.
The rubric measures the requested behavior, including replay after restart.

In DuneSprout, an additional insert through the runtime role succeeded for
a matching owner and failed with PostgreSQL code `23503` for another
owner's project. Both Laravel apps derive ownership from the project.
There is no second owner column to contradict, so that specific probe
does not apply. This probe does not contribute to the 40 checks.

**One run per framework cannot establish a ranking.** Cached input made
up most of each total. Tool calls include waits. Elapsed time includes
the agent's builds and excludes preparation, database grading and reviewer
work. The DuneSprout repeat alone used 183,306 more tokens than the earlier
context-and-verify run. This is larger than the 95,093-token gap between
DuneSprout and Go here.

[Laravel Go](https://laravel.com/blog/introducing-laravel-for-go) and
[Laravel Rust](https://laravel.com/rust) also include agent skills.
See the [pilot conditions](../test/service_desk/README.md#pilot-conditions)
and [recorded outcomes](../test/service_desk/pilot.json).

## Five maintenance changes

In a [separate pilot](verification/service-desk-maintenance.md), 20 fresh
agents changed the three apps and a second DuneSprout app with a typed
workflow. All four passed the tested races and job upgrades. Both
DuneSprout apps lost per-ticket Close forms on a full desk. The workflow
version used 22.4% more tokens than the original DuneSprout app across
these five changes.

The [rerun with shared workflow rules](verification/service-desk-replay.md)
kept all 15 Close and 15 Cancel targets on the full desk. All four apps
passed the independent checks. The typed app used 1,550,635 tokens, down
14.9% from its first run. Long gaps in the timing records and differences
between submissions limit comparisons.

## Incremental native build

On an Apple M1 Pro running macOS 27.2 with OCaml 5.5.2 and Dune 3.25.0,
a one-line change to the English homepage title took a median **1.19 s**
to rebuild the demo executable. A separate release test suite was running
on the same machine.

To repeat with the development switch, warm the target once, then change
the title in [the demo controller](../examples/demo/controllers/app.ml)
to a different string before each build. From the repository root, time
the following command within the switch environment.

```sh
dune build --root . -j 3 examples/demo/main.exe
```

Wall times in seconds, in order, were 3.330, 1.190, 1.188, 1.173, 1.177,
1.362 and 1.311. They include Dune startup and linking. Clean builds,
dependency installation and changes to widely used interfaces have
different costs.

## HTTP serving

The [multicore benchmark](verification/http-multicore-2026-12-05.md#final-release-qualification)
used a release build on an Apple M1 Pro. These are median loopback results
for public endpoints with 32 clients across three rounds.

| Response | One domain | Four domains | Four-domain p95 latency |
| --- | ---: | ---: | ---: |
| Text | 27,274 req/s | 49,660 req/s | 1.01 ms |
| JSON | 22,739 req/s | 47,102 req/s | 1.07 ms |

The database-backed account workload behaved differently. With two
independent sessions, successful reads fell from 1,034 per second on one
domain to 932 on four. Start with the default of one domain and measure
your own routes before increasing the count. Production serving is disabled.
