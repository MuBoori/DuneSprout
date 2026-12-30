# Service Desk maintenance pilot

**30 December 2026 · One round · 20 completed submissions**

Does one typed workflow help an agent keep the same ticket rule in the
page, the handler and the database as the requirements change?

Both DuneSprout versions preserved the tested data rules. Both also lost
individual Close forms at full capacity. Adding the application-level
`Workflow` module cost 333,088 more tokens (22.4%), eight more tool calls
and 44.663 more seconds across five changes. This pilot gives us no evidence
that the module reduced escaped defects. It does show exactly where the
single rule split again.

## Results

| App | Compiler | Tests | Escaped | Red builds | Red tests | Calls | Tokens | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 0 | 0 | 1 | 1 | 2 | 52 | 1,489,515 | 476.177 |
| DuneSprout + Workflow | 1 | 0 | 1 | 0 | 1 | 60 | 1,822,603 | 520.840 |
| Laravel Go | 1 | 1 | 0 | 0 | 2 | 44 | 1,351,639 | 505.110 |
| Laravel Rust | 0 | 2 | 0 | 0 | 3 | 63 | 2,079,607 | 501.192 |

**Compiler**, **Tests** and **Escaped** count distinct unexpected problems
by first detector. A single faulty comparison that broke two tests counts
once. **Red builds** and **Red tests** count deliberately failing checks of
the old behavior before implementation. A failed tool invocation or a build
socket permission retry contributes time and tokens only.

- **DuneSprout.** A test named `Cancelled` before that constructor existed.
  The expected compiler rejection is one red build. The first two changes
  also began with failing tests.
- **DuneSprout + Workflow.** During reopening, the compiler rejected direct
  construction of a private hidden form field in a test. The agent used
  the framework builder. This was a real API boundary. It did not establish
  that the compiler would reject a stale or unauthorized request.
- **Laravel Go.** During reopening, a query needed an explicit result type.
  Tests then exposed one template bug comparing a nullable reason to a
  string. Both were fixed before submission.
- **Laravel Rust.** Two tests failed when a test fixture enabled the full
  Origin check. A cancellation test later caught acceptance of an ID with
  leading whitespace. Both problems were fixed before submission.

### What escaped

Create one project and 15 open tickets, then count the prefilled action
forms on the desk. Both DuneSprout submissions returned 200 with 15 Cancel
forms and **one shared Close form**. Previously each ticket had a prefilled
Close form. At this size the view needs 32 forms including project and
ticket creation. The protected page allows 24. Closing now requires manual
ID entry, plus the revision after step 4. Go and Rust rendered 15 of each.

Both agents disclosed the fallback. We counted the change in behavior
against the [original per-item form requirement](../../test/service_desk/TASK.md)
once per affected app. This is a usability defect, not an observed data
leak or lost job. The full-desk probe was added during the pilot. We kept
the fallback for later changes and recorded the failure as inherited.
It did not block exercising the ordinary forms, races or job versions.

### Where the rule still lives

At the start, both GET and POST used `Workflow.action`. In step 3 the
view kept that call, while close and cancel began using a separate
`require_open` match. The owner-scoped conditional write still decided
which request won. In step 4 both paths used `Workflow.can_reopen` for
the duplicate rule, with the repository also guarding the stored revision.
The design made sharing convenient. It did not force the agent to keep
one definition.

The next experiment should put action availability and command admission
behind one private interface and introduce a deliberate rule change.
Check whether either path can still drift. Keep the database race test.
Handle full desks with bounded pages or another design that preserves
prefilled targets.

## Token accounting

| App | Cached input | Uncached input | Output | Total |
| --- | ---: | ---: | ---: | ---: |
| DuneSprout | 1,409,762 | 68,354 | 11,399 | 1,489,515 |
| DuneSprout + Workflow | 1,726,475 | 82,318 | 13,810 | 1,822,603 |
| Laravel Go | 1,258,904 | 79,932 | 12,803 | 1,351,639 |
| Laravel Rust | 1,972,434 | 94,493 | 12,680 | 2,079,607 |

The 20 scored sessions used **6,743,364 tokens**, including 6,367,575
cached input tokens. The counters include coding, reasoning and tool
interactions within each coding session. Total is input plus output.
Cached input is already included in input. These figures exclude the
coordinator, starter setup, independent grading and interrupted attempts.
They do not measure monetary cost.

Three cancellation sessions stalled before submission. Their last
reported counters totaled another **482,539 tokens**. We discarded their
working trees and started from the same frozen inputs with fresh agents.
An interrupted Rust reopening startup reported no usage counter. The
replacement Go cancellation session resumed after a runner interruption.
Its 165.283 seconds include a 103.433-second gap between usage events.
We kept that gap in the reported totals.

## Five changes

1. **Closing.** Replace the old pending label. Restart before processing
   and reject another close both before and after worker confirmation.
   All baselines already distinguished pending work internally.
2. **Reason.** Require resolved or duplicate, reject missing and invalid
   reasons, keep the choice across restarts, and load older tickets with
   no invented reason.
3. **Cancel.** Race close against cancel from one account, require a 303
   and a 403, then check the actual winner and absence of cancelled work.
4. **Reopen.** Reopen a confirmed duplicate, deny stale close, cancel and
   reopen requests, close the new revision, then check stored history and
   the visible receipt.
5. **Job v2.** Start the preceding binary, complete one ticket and leave
   another pending. Upgrade in place, enqueue new work and run both
   versions twice. Repeat on a fresh cluster with reversed worker order.
   All four apps kept the versions separate and replayed safely.

| App | Step | Compiler | Tests | Escaped | Red builds | Red tests | Calls | Tokens | Seconds |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| DuneSprout | 1 | 0 | 0 | 0 | 0 | 1 | 7 | 177,570 | 66.628 |
| DuneSprout + Workflow | 1 | 0 | 0 | 0 | 0 | 0 | 7 | 178,804 | 59.379 |
| Laravel Go | 1 | 0 | 0 | 0 | 0 | 1 | 6 | 160,820 | 46.734 |
| Laravel Rust | 1 | 0 | 0 | 0 | 0 | 0 | 6 | 173,699 | 44.875 |
| DuneSprout | 2 | 0 | 0 | 0 | 0 | 1 | 13 | 392,920 | 104.683 |
| DuneSprout + Workflow | 2 | 0 | 0 | 0 | 0 | 0 | 16 | 474,495 | 119.913 |
| Laravel Go | 2 | 0 | 0 | 0 | 0 | 0 | 7 | 203,439 | 60.421 |
| Laravel Rust | 2 | 0 | 1 | 0 | 0 | 1 | 18 | 561,041 | 116.434 |
| DuneSprout | 3 | 0 | 0 | 1 | 1 | 0 | 11 | 302,071 | 100.784 |
| DuneSprout + Workflow | 3 | 0 | 0 | 1 | 0 | 1 | 13 | 367,035 | 124.512 |
| Laravel Go | 3 | 0 | 0 | 0 | 0 | 1 | 8 | 241,053 | 165.283 |
| Laravel Rust | 3 | 0 | 1 | 0 | 0 | 1 | 12 | 403,796 | 122.963 |
| DuneSprout | 4 | 0 | 0 | 0 | 0 | 0 | 11 | 332,492 | 131.348 |
| DuneSprout + Workflow | 4 | 1 | 0 | 0 | 0 | 0 | 14 | 461,616 | 145.330 |
| Laravel Go | 4 | 1 | 1 | 0 | 0 | 0 | 13 | 436,273 | 153.689 |
| Laravel Rust | 4 | 0 | 0 | 0 | 0 | 1 | 18 | 678,616 | 143.830 |
| DuneSprout | 5 | 0 | 0 | 0 | 0 | 0 | 10 | 284,462 | 72.734 |
| DuneSprout + Workflow | 5 | 0 | 0 | 0 | 0 | 0 | 10 | 340,653 | 71.706 |
| Laravel Go | 5 | 0 | 0 | 0 | 0 | 0 | 10 | 310,054 | 78.983 |
| Laravel Rust | 5 | 0 | 0 | 0 | 0 | 0 | 9 | 262,455 | 73.090 |

## Method and limits

- Started from the [three-framework pilot](../benchmarks.md#three-framework-pilot)
  on macOS arm64 with the same toolchains, local caches and disposable
  PostgreSQL 15.20. We narrowed the Rust worker grant before starting and
  restored the original labels in the separate DuneSprout workflow copy.
  Each starting app passed the baseline checks.
- Each step had a fresh agent per app, the same model identifier and medium
  reasoning effort. Each received the same step brief and framework-specific
  offline build instructions. Each submission was frozen before grading.
  Agents had no access to the grader or database by instruction. We retained
  each submission as the next input. Later implementations diverged in schema,
  tests and job storage, so this comparison cannot isolate a language effect.
- The evaluator used separate web, worker and migration roles in disposable
  clusters. It checked the [original rubric](../../test/service_desk/rubric.txt)
  with revised expectations, the new behavior and, from step 2, an upgrade
  from the preceding binary. DuneSprout ran development and release checks,
  Go ran tests and the normal optimized build, and Rust ran tests and checks
  against development and optimized binaries. The evaluator adapted to each
  runbook, including the grants and worker names. A race samples one schedule.
- Agents ran in overlapping waves, with up to three coding sessions on the
  same machine. Each time measures task start to submission, including agent
  builds. The totals sum session durations. They are not end-to-end wall time.
  No fixed resource cap or randomized order was imposed. Do not infer a
  speed ranking from these times.
- This is one exploratory round of the [maintenance design](../typed-workflows.md#five-changes-to-compare).
  Before making comparative claims, fix the capacity contract, prevalidate
  the adapters, and repeat with matched resources and rotated order.

The [record](../../test/service_desk/maintenance.json) includes the exact
briefs, source manifest hashes, changed paths, counters and findings.
The recorded common checks are cumulative from the original rubric.
Source snapshots, grading scripts and raw diagnostics stay in the local
research workspace. To recompute the tables from the record, run
`python3 -B test/service_desk/maintenance.py`. This checks the arithmetic
and source chain only. It cannot rerun a coding session.
