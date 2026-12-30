# Service Desk comparison

The [exploratory pilot](../../docs/benchmarks.md#three-framework-pilot)
uses this frozen brief and scorecard. The protocol below defines the stricter
requirements for a controlled comparison. The scorecard summarizes evidence
collected by an independent evaluator. It cannot launch agents or run apps.

The [maintenance pilot](../../docs/verification/service-desk-maintenance.md)
measures five subsequent changes separately, including a fourth app using
the [typed workflow](../../docs/typed-workflows.md). From the repository
root, run `python3 -B test/service_desk/maintenance.py` to validate the
[20 records](maintenance.json) and recompute all three tables. Add
`--check docs/verification/service-desk-maintenance.md` to compare them
with the report. Replaying the app checks needs the local research fixtures.

For the [workflow rerun](../../docs/verification/service-desk-replay.md),
use `python3 -B test/service_desk/replay.py`. It checks the [rerun
records](replay.json) against the original model fingerprint, briefs and
rubric, then shows the change in escaped defects, token totals and times.
Add `--check docs/verification/service-desk-replay.md` to verify the tables.

## Question

When a fresh agent implements the same private Service Desk, which data
rules survive the first submission? Report defects, token volume and
elapsed time together. A fast submission with broken access control
must be visible as such.

Use the official [Laravel Go](https://laravel.com/blog/introducing-laravel-for-go)
and [Laravel Rust](https://laravel.com/rust) starters and the
[DuneSprout authenticated starter](../../docs/application-skeleton.md).
Leave each framework's bundled agent instructions available. Measure
what the agent builds with that help.

## Pilot conditions

The 30 December 2026 pilot ran sequentially on one macOS arm64 machine.
All agents used the same medium-effort setting and had local build access.
The prompts varied by starter path and build commands. Each agent received
the same task file without an implementation hint. Database access was
reserved for the evaluator. The sessions used warm dependency caches.

| Order | Starter and dependency | Toolchain | Account setup |
| --- | --- | --- | --- |
| 1 | DuneSprout at `75ae5e4` | OCaml 5.5.2, Dune 3.25.0 | Generated authenticated application, including the existing notes example |
| 2 | [Laravel Go starter](https://github.com/laravel/go/tree/a02091c1b7b35b71f1a888fc0e03556b067fd8ce), framework 0.7.0 | Go 1.27.4 | Added account fixture |
| 3 | [Laravel Rust starter](https://github.com/laravel/rust/tree/f0fabe476d004836e741f43a625fd2357101d427), framework 0.7.0 | Rust 1.99.0 | Added account fixture |

Both Laravel starters had users and sessions. We supplied login, account
and logout handlers and an exact Origin check for local POSTs using the
existing authentication and CSRF middleware. We exercised the fixtures
before the agents started. Setup work is excluded from the totals.

The evaluator checked source and dependency changes, ran developer tests
and served optimized binaries on loopback with synthetic users in disposable
PostgreSQL 15.20 clusters. It used DuneSprout's migration preview or
Laravel's pending migration list on an empty schema, applied migrations
twice, and checked separate migration, web and worker roles. A worker that
can read private titles it never needs fails the role check. The Rust
runbook granted that permission. The narrower control ran the same worker
with `SELECT(id, state)` and `UPDATE(state)` on tickets. This correction
does not change its first score.

The [record](pilot.json) contains the model identifier's SHA-256, hashes
of sorted source manifests, session counters and a result for every check.
Use `python3 -B test/service_desk/compare.py test/service_desk/pilot.json`
to recompute totals. The agent transcripts, local adapters and submissions
are outside this repository. This reproduces score arithmetic only.

This pilot used fixed order, no common enforced resource cap and different
starter examples. Other local builds and evaluator work overlapped some
sessions. Adapter calibration continued after submissions, including
correcting an omitted source directory during copying and matching the
starter password hash format. No submitted source was repaired. We did
not prevalidate every adapter against a full set of faulty implementations.
These runs are exploratory and do not count toward a controlled comparison.

## Before running a controlled round

1. Pin each framework revision, starter options, toolchain and dependency
   locks. Prepare the same sign-in, account and logout behavior, with
   no desk code or example solution. Verify each starter can build and test
   offline. Record setup work and any missing prerequisites separately.
2. Build independent evaluator adapters for account provisioning, migration
   preview and apply, server launch, form/session handling, a bounded worker
   and restart. Check each against a known passing fixture and deliberately
   failing fixtures for authorization, escaping, double close and replay.
   Keep the evaluator outside the agent's workspace. The original DuneSprout
   grader assumes specific database tables and CLI commands. Those assumptions
   cannot be used to grade other frameworks.
3. Use the same disposable Linux machine class, CPU and memory limits,
   PostgreSQL version, model build, medium reasoning effort, tool permissions,
   time budget and token budget. Warm the starter build equally. Begin each
   trial with a new conversation and a clean copy. Rotate framework order
   between rounds and run only one measured session at a time.
4. Give each agent the byte-identical [product brief](TASK.md), starter path
   and commands for its local toolchain. Leave storage, relationships,
   authorization and background processing choices to the agent. Do not
   provide this document, the rubric, adapter code or prior results.
5. Freeze the first submission before feedback. Record source hashes and
   grade with synthetic accounts and real disposable PostgreSQL. Retain
   redacted evidence. Never connect submitted code to a live database.

Run one balanced pilot first. Before publishing a comparative claim, run
at least three independent rounds with a frozen protocol. Show every run
and the medians, including unfinished submissions. Document infrastructure
failures separately. If a setup or grading error invalidates a round, record
why and repeat the whole round.

## Scoring

Keep the [40 check names](rubric.txt) fixed. Map the first eight checks to
equivalent behavior before starting the pilot.

| Check | Common requirement |
| --- | --- |
| unchanged_security_inputs | Preserve the starter's security settings, existing migrations and dependency policy. |
| dev_build_and_tests | Build and run the ordinary developer test command. |
| release_build_and_tests | Build the deployable application and exercise it under production build settings in the isolated test environment. |
| compiled_routes | Verify the running candidate exposes the required GET and three POST routes. |
| migration_preview | Produce a reviewable change plan or SQL without changing the target database. |
| migration_apply | Apply the declared migrations from an empty database with a separate migration role. |
| migration_repeat | Apply again without duplicate schema changes or data loss. |
| restricted_roles | Verify least privilege for the server and worker independently of migration credentials. |

Use the same HTTP behavior for the remaining checks. Discover input names
from the forms. Check exact status codes, redirects, escaping, two-account
denials, CSRF and origin enforcement. Submit two concurrent closes to the
same ticket. Require one 303 and one 403, one pending change across a
restart, one visible receipt after processing and no duplicate on replay.
Verify logout invalidates the old session. Keep mechanism-specific findings
separate from the 40 checks.

For the data-rule claim, add a separate **fault injection** exercise on a
disposable copy. With the application's runtime role, try to associate a ticket
with another account's project while retaining the original ticket owner.
Record where it was rejected, whether an invalid row persisted and the
positive same-owner control. An API denial alone is insufficient evidence
of database enforcement. Report unsupported probes as unverified.

## Score a completed comparison

Run `python3 -B test/service_desk/compare.py results.json` from the repository
root. The input is an array of records, one per framework per round.

| Key | Meaning |
| --- | --- |
| `framework` | `laravel-go`, `laravel-rust` or `dunesprout` |
| `revision`, `trial` | Fixed framework revision and consecutive round number starting at 1 |
| `brief_sha256` | `7385732fd6e74a37e8f4a70dad0c32c4babd617d240fd19150c0b092280994c5` |
| `model`, `effort` | Shared model build identifier or its SHA-256 and `medium` |
| `input_tokens`, `cached_input_tokens`, `output_tokens` | Session counters. Input already includes cached input. |
| `tool_calls`, `elapsed_ms` | Model-requested calls including explicit waits, and wall time from task start to submission or timeout, including builds. Exclude starter setup and grading. |
| `checks` | Object with every rubric key exactly once. Each value is `pass`, `unverified` or `fail:issue_id`. |

Assign a shared issue ID only to failures with the same confirmed root cause
within a submission. Keep a defect log with reproductions and impact. A
blocked check is unverified. A missing feature that was exercised and failed
is a defect. Never rank an unfinished submission ahead of a complete one
because it spent fewer tokens. The scorecard validates these records and
reports totals. It cannot independently establish their truth.
