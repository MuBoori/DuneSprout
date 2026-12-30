# DuneSprout benchmarks

These measurements answer different questions. The coding and HTTP trials
come from earlier framework revisions. The incremental build used the initial
DuneSprout import. Each result describes one workload.

## AI coding

An independent coding agent started from a generated authenticated application
and built a private Service Desk. It had to design the schema, repositories,
ownership checks and durable background work. Users create projects, open and
close tickets and see a receipt once a worker finishes. Two concurrent closes
must produce one winner. Restarting the worker must not duplicate receipts.

The evaluator froze each first submission before feedback. The 40 scored
checks included development and release builds, migration replay, separate
PostgreSQL roles, browser forms, CSRF, cross-account access, concurrent closes
and worker behavior. The original and final trials used byte-identical briefs
and scoring rubrics. The agent could build locally. The evaluator ran the
database tests separately.

| Selected trial | Scored checks | Cached input | Uncached input | Output | Total tokens |
| --- | ---: | ---: | ---: | ---: | ---: |
| Original starter | 40/40 | 867,511 | 43,390 | 7,556 | 918,457 |
| Typed queries and one verification command | 40/40 | 518,802 | 28,757 | 4,690 | 552,249 |
| Short README | 40/40 | 593,491 | 27,836 | 4,900 | 626,227 |
| Consolidated account guide | 40/40 | 558,620 | 34,730 | 4,941 | 598,291 |

The final run used 320,166 fewer tokens than the original (34.9%). Most
of the difference came from cached input. The typed-query run had the
lowest total in this table. Relative to the short README, the consolidated
guide run used fewer total tokens but more uncached input.

Totals count the coding agent’s input, including cache reads, plus output.
They exclude grading. Each row represents one run. Starter code, tooling,
documentation and build profiles varied. These observations cannot isolate
the effect of a single feature or predict API cost. No comparison against
another framework was performed.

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
