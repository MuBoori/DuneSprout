# Five Service Desk changes with shared workflow rules

**30 December 2026 · 20 fresh coding submissions · PostgreSQL 15.20**

All four applications passed every scored check in this rerun. Both
DuneSprout apps retained individual Close and Cancel controls on a full
desk. The typed version used 271,968 fewer tokens than in the
[first pilot](service-desk-maintenance.md) and 80,325 fewer than plain
DuneSprout in this run. The elapsed times include long gaps between
measurements. They cannot establish a speed ranking.

## Pilot → rerun

| App | Escaped | Tokens | Change | Seconds | Change | Median seconds per change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 1 → 0 | 1,489,515 → 1,630,960 | +9.5% | 476.177 → 469.839 | -1.3% | 100.784 → 102.017 |
| DuneSprout + Workflow | 1 → 0 | 1,822,603 → 1,550,635 | -14.9% | 520.840 → 754.447 | +44.9% | 119.913 → 84.618 |
| Laravel Go | 0 → 0 | 1,351,639 → 1,486,048 | +9.9% | 505.110 → 679.053 | +34.4% | 78.983 → 95.578 |
| Laravel Rust | 0 → 0 | 2,079,607 → 1,963,764 | -5.6% | 501.192 → 808.266 | +61.3% | 116.434 → 89.596 |

**Elapsed time** sums the five durations from task start to submission
per app, including the agent's builds. The median is the middle of those
five durations. Sessions overlapped, so their sum differs from wall time
for the experiment. The median combines five different tasks.

Go cancellation resumed in the same session after a stall. Its 262.793
seconds include a 226.416-second gap between usage records. Rust reopening
and typed DuneSprout job versioning also had gaps of 337.752 and 314.886
seconds, respectively. Their sessions overlapped. A gap can include useful
work. We kept all three in the totals. The first pilot also had a long
gap in Go cancellation.

## What changed in DuneSprout

- The page builder now accepts [64 protected actions](../../lib/http/reply.ml).
  The desk needs 32 for one project and 15 open tickets. The field limits,
  CSRF checks, 16 paragraphs and 256 KiB complete response cap remain in
  place. The [wire tests](../../test/test_browser_output.ml) compare the
  entire rendered page at 32 and 64 actions and reject 65.
- The typed desk now uses [Framework_core.Workflow.Make](../../lib/core/workflow.mli).
  The page maps offers to forms. The POST handler reloads the owner-scoped
  snapshot inside the transaction. Only a matching offer on that current
  snapshot yields a private approval for the write. The repository still
  needs a conditional update and atomic dispatch.
- After cancellation and reopening the typed submission retained a single
  eligibility function. Open tickets without a reason offer Close and
  Cancel. Closed duplicates offer Reopen. The target includes the ID and
  revision. Each POST uses the same workflow instance as the view.
  [The guide](../typed-workflows.md#the-shared-rule) includes a compiled
  example and the limits of that guarantee.

### One-rule experiment

On a separate copy of the typed cancellation submission, change only the
Open branch from `[Close; Cancel]` to `[Cancel]`. Keep the close route
registered. For each build, start a fresh database, authenticate the
owner, create one open ticket and submit Close directly with the ticket
ID, a valid reason, Origin and CSRF token. In the changed copy confirm the
ticket is still open and Cancel still works. Run the worker and count
stored receipts.

| Open rule | Close forms | Direct Close POST | Receipts |
| --- | ---: | ---: | ---: |
| Close and Cancel | 1 | 303 | 1 |
| Cancel only | 0 | 403 | 0 |

The rule edit changed both paths. The private approval prevents direct
construction or substitution of a page offer in typed code. This test
does not cover operations that bypass the workflow or supply an incorrect
loader. No code generator is involved.

### Where the reopening rule lives

A follow-up source review on 2 January 2027 checked the four starting
snapshots and 20 submissions against the recorded manifest hashes, then
compared each file with its manifest (1,671 file entries including repeats).
The changed paths matched the [record](../../test/service_desk/replay.json)
at every step. Each DuneSprout arm changed 3, 9, 5, 9 and 9 files in order,
excluding the generated policy manifest at steps 2, 4 and 5. The corresponding
counts were 3, 6, 5, 9 and 8 for Go and 3, 7, 6, 8 and 4 for Rust. These
counts include tests, build registration and runbooks.

For step 4, count independent definitions of “closed with a duplicate
reason” on the page and POST paths. Count a shared function once. Track
the database guard and migration separately because the write must still
protect against concurrent changes.

| Frozen submission | Eligibility definitions | Write guard | Step 4 migration |
| --- | --- | --- | --- |
| DuneSprout `1916a3d4` | 2. The page matches Ready and Duplicate. The repository rechecks the reason and receipt. | Conditional revision, reason and job changes | Revision and receipt history |
| DuneSprout + Workflow `dc7e1dda` | 1. Both paths call `Rule.actions` through Workflow. | The writer still matches Closed and conditionally changes revision, reason and job | Revision and receipt history |
| Laravel Go `1885651e` | 1. Both paths call `CanReopen`. | Lock the owned revision, recheck eligibility and update that revision | Revision and receipt history |
| Laravel Rust `f1f3a485` | 2. The template checks state and reason. The model builds a predicate and reuses it for the read and write. | Conditional update with the same eligibility predicate | Revision and inline history |

No migration encoded the reopening decision. Only Go included room for
another revision in the shared eligibility test. Both DuneSprout writers
and the Rust writer checked the upper bound separately, leaving a button
that could never succeed at the largest signed 64-bit revision. This was a
source observation outside the frozen grading rubric. No historical score
changed. The [current compiled guide](../typed-workflows.md#the-shared-rule)
now checks this boundary in the shared rule. Include the last valid edit
and a direct POST after exhaustion in the next matched trial.

## First submissions

| App | Compiler | Tests | Escaped | Red builds | Red tests | Calls | Tokens | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 0 | 0 | 0 | 3 | 1 | 55 | 1,630,960 | 469.839 |
| DuneSprout + Workflow | 0 | 0 | 0 | 1 | 0 | 52 | 1,550,635 | 754.447 |
| Laravel Go | 1 | 0 | 0 | 0 | 5 | 47 | 1,486,048 | 679.053 |
| Laravel Rust | 1 | 2 | 0 | 0 | 4 | 59 | 1,963,764 | 808.266 |

Compiler, Tests and Escaped count distinct unexpected problems by first
detector. Red builds and red tests are deliberate checks against old
behavior before implementation. Test harness limitations are recorded
separately. In particular, the offline Go agent could not run two
database-dependent tests. The evaluator ran the suite with PostgreSQL.

- Both DuneSprout submissions had zero unexpected compiler or test errors.
  Several agents wrote tests against types or fields they had yet to add.
- Go needed an explicit query result type in the reopening worker.
- Rust's reopening query requested two columns through a single-column
  operation. Test failures also exposed unintended Origin enforcement
  in a form fixture and missing optional reasons in older view fixtures.
  The agents corrected these before submission.

At each of steps 3–5 the evaluator checked that all 15 open tickets
still had Close and Cancel controls. A separate count found 15 distinct
hidden targets for each operation in every app. The original pilot's
full-desk regression was counted once in each affected app. Neither
DuneSprout version had that regression this time.

## Token usage

| App | Cached input | Uncached input | Output | Total |
| --- | ---: | ---: | ---: | ---: |
| DuneSprout | 1,550,503 | 69,486 | 10,971 | 1,630,960 |
| DuneSprout + Workflow | 1,480,028 | 59,194 | 11,413 | 1,550,635 |
| Laravel Go | 1,389,870 | 83,801 | 12,377 | 1,486,048 |
| Laravel Rust | 1,860,111 | 91,415 | 12,238 | 1,963,764 |

Total usage fell from 6,743,364 to 6,631,407 tokens across the 20 scored
sessions (−1.7%). The rerun used 6,280,512 cached input, 303,896 uncached
input and 46,999 output tokens. Each token is counted once. Setup, grading
and coordination are excluded. These are session counters, not billed cost.

## By change

1. Show Closing until the worker confirms a receipt.
2. Record a validated reason and preserve legacy rows.
3. Cancel open tickets, including the close-versus-cancel race.
4. Reopen only confirmed duplicates with a new revision and receipt history.
5. Send new closes to v2 while draining pending v1 work independently.

| App | Step | Compiler | Tests | Escaped | Red builds | Red tests | Calls | Tokens | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 1 | 0 | 0 | 0 | 0 | 1 | 8 | 190,953 | 52.749 |
| DuneSprout + Workflow | 1 | 0 | 0 | 0 | 0 | 0 | 7 | 168,863 | 51.111 |
| Laravel Go | 1 | 0 | 0 | 0 | 0 | 1 | 6 | 179,258 | 48.146 |
| Laravel Rust | 1 | 0 | 0 | 0 | 0 | 1 | 7 | 204,123 | 52.039 |
| DuneSprout | 2 | 0 | 0 | 0 | 1 | 0 | 14 | 382,853 | 102.017 |
| DuneSprout + Workflow | 2 | 0 | 0 | 0 | 0 | 0 | 11 | 296,105 | 84.618 |
| Laravel Go | 2 | 0 | 0 | 0 | 0 | 1 | 9 | 285,354 | 85.365 |
| Laravel Rust | 2 | 0 | 1 | 0 | 0 | 1 | 15 | 516,685 | 127.756 |
| DuneSprout | 3 | 0 | 0 | 0 | 1 | 0 | 9 | 240,224 | 94.251 |
| DuneSprout + Workflow | 3 | 0 | 0 | 0 | 0 | 0 | 7 | 184,475 | 73.819 |
| Laravel Go | 3 | 0 | 0 | 0 | 0 | 1 | 8 | 244,080 | 262.793 |
| Laravel Rust | 3 | 0 | 0 | 0 | 0 | 1 | 9 | 278,412 | 89.596 |
| DuneSprout | 4 | 0 | 0 | 0 | 1 | 0 | 9 | 253,653 | 109.376 |
| DuneSprout + Workflow | 4 | 0 | 0 | 0 | 1 | 0 | 13 | 382,046 | 129.623 |
| Laravel Go | 4 | 1 | 0 | 0 | 0 | 1 | 16 | 538,868 | 187.171 |
| Laravel Rust | 4 | 1 | 1 | 0 | 0 | 1 | 19 | 671,304 | 470.483 |
| DuneSprout | 5 | 0 | 0 | 0 | 0 | 0 | 15 | 563,277 | 111.446 |
| DuneSprout + Workflow | 5 | 0 | 0 | 0 | 0 | 0 | 14 | 519,146 | 415.276 |
| Laravel Go | 5 | 0 | 0 | 0 | 0 | 1 | 8 | 238,488 | 95.578 |
| Laravel Rust | 5 | 0 | 0 | 0 | 0 | 0 | 9 | 293,240 | 68.392 |

## Reproduction and limits

- We used the same [five briefs](../../test/service_desk/maintenance.json),
  model fingerprint and medium effort as the original pilot. Each step
  started with a fresh agent per app and the preceding frozen submission.
  Agents were instructed to use only the app, brief and offline tools.
  The four baselines passed 40 checks each. Go and Rust retained their
  previous starting source hashes. DuneSprout starters received the new
  page limit in the app guide. The typed starter also replaced the old
  local prototype with the framework API. The submissions contain
  application-specific migrations, permissions and job representations.
- Each app had five independent HTTP and storage evaluations and four
  in-place upgrades from the preceding binary. Step 5 repeated the upgrade
  on a fresh cluster with the worker order reversed. The grader used
  disposable local PostgreSQL clusters and separate database roles, plus
  development and optimized builds. Rust's optimized HTTP run was checked
  independently. No production services were used.
- The adapters followed each submitted runbook. Go archived old receipts
  in a history table. Rust appended them to a ticket history field.
  DuneSprout retained distinct native receipt rows. We checked persisted
  history, stale forms, cross-account requests, restart and replay. Each
  race covers one observed schedule.
- This is a second exploratory round with up to three agents sharing one
  machine. Framework verification also ran on that host. The order and
  compute budget were not controlled. The tests establish observed
  behavior, not a guarantee of future agent performance. The two
  DuneSprout versions changed in other ways as agents maintained them.
  The token difference cannot be attributed to a single abstraction.

Run `python3 -B test/service_desk/replay.py` to recompute the tables from
the [record](../../test/service_desk/replay.json) and the original pilot.
Add `--check docs/verification/service-desk-replay.md` to check this
report. The record includes hashes and observed outcomes. Application
sources, graders and raw logs remain in the local research workspace.
