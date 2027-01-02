# Production preparation evidence

**1 January 2027 UTC · Development preview · Promotion blocked**

This record covers the [initial CI repair](https://github.com/MuBoori/DuneSprout/pull/3),
the [test fixes](https://github.com/MuBoori/DuneSprout/pull/4) and the
subsequent work on review branches. Each result applies only to the revision
tested. No release artifact has been selected or signed.

## Verified CI revision

[Main at 44582d6](https://github.com/MuBoori/DuneSprout/commit/44582d6e14123ca63a5023481b7d24b65ca3966e)
passed the [Linux and macOS matrix](https://github.com/MuBoori/DuneSprout/actions/runs/53155074290),
[clean Linux installation](https://github.com/MuBoori/DuneSprout/actions/runs/53155177761)
and [commit privacy check](https://github.com/MuBoori/DuneSprout/actions/runs/53155074265)
on the first attempt. The privacy job checked the pushed history and
exercised the local hooks. The [verified record](ci-44582d6.json) includes the
source archive digest, six installation digests, native image and switch
checks and controlled client results for both profiles. Both Linux recovery
drills rejected three stale session replays and one disabled login. Each
private submission drill observed one job, one effect and one receipt.

The earlier [Linux failure](https://github.com/MuBoori/DuneSprout/actions/runs/53139726137/job/164554507812)
exposed a race in the test counter after slot handoff. [PR #8](https://github.com/MuBoori/DuneSprout/pull/8)
counts socket lifetimes through close. Both platforms passed the stricter
five-connection test in development and release. The listener is unchanged.

On 1 January the active rulesets for main required only the no-reply check.
The [merge protection exercise](../continuous-integration.md#verify-merge-protection)
remains open. This record predates automatic PR matrix runs.

## Previous CI revision

[Main at bba3bac](https://github.com/MuBoori/DuneSprout/commit/bba3bac20ee41cbb4fbaf939dab0e8fb25cf3bfd)
passed the [post-merge Linux and macOS matrix](https://github.com/MuBoori/DuneSprout/actions/runs/53041213572)
and [clean Linux installation](https://github.com/MuBoori/DuneSprout/actions/runs/53023478265).
The [captured record](ci-bba3bac.json) ties both workflows to the same
source archive. Both platforms passed the dependency checks and development
and release suites. Linux also ran the native account browser, installed
consumers and private workflow recovery in each profile. This revision
predates the post-restore session replay check. Requalify the revised
drill on the candidate before relying on it.

## Retained revocation and recovery

The [retained revocation revision](https://github.com/MuBoori/DuneSprout/commit/24958b1c83edb5c4e2c97c7e64b35044081061ff)
passed the [framework checks](https://github.com/MuBoori/DuneSprout/actions/runs/52906319371)
and [clean Linux installation](https://github.com/MuBoori/DuneSprout/actions/runs/52906324868).
The [captured evidence](ci-24958b1.json) includes the source and preview
installation digests. Both platforms passed development and release,
including the interrupted revocation update and controlled-client restart
fixtures. Linux also repeated the private workflow recovery drill in both
profiles. This revision predates the browser listener binding, explicit
native browser gate and separate installed account and HTTP CI steps.
Its evidence only covers the checks configured at that revision.

## Earlier verified CI revision

The [combined source](https://github.com/MuBoori/DuneSprout/commit/6ea78b6541e55fb8fa58b461ba3358b3a2300e1d)
passed the [revision checker](../continuous-integration.md#collect-evidence-for-one-revision)
on 31 December 2026 UTC. All three jobs passed on their first attempt.
The [machine-readable record](ci-6ea78b6.json) contains the exact workflow
and job IDs, source archive digest and six preview installation digests.

| Job | Successful steps | Checks |
| --- | ---: | --- |
| [Linux](https://github.com/MuBoori/DuneSprout/actions/runs/52892214961/job/163746726825) | 45 | Both builds and forced suites, advisory and OCaml audits, sanitizer and installed checks, controlled cutover and both recovery drills. |
| [macOS](https://github.com/MuBoori/DuneSprout/actions/runs/52892214961/job/163746727278) | 41 | Both builds and forced suites, OCaml audits, sanitizer, installed checks and controlled cutover. |
| [Clean Linux installation](https://github.com/MuBoori/DuneSprout/actions/runs/52892220534/job/163746746918) | 7 | Source archive matched. Both generated starters passed in development and release. The job recorded hashes for the installed commands and inventories. |

Linux restored the expected seven relations. After replay both profiles
had two receipts and two effects. The interval from restore through replay,
including lease expiry, was 29.857 seconds in development and 29.847 seconds
in release. Both profiles also passed the [two-account submission](restore-drill.md#private-submission-through-sign-out).
These intervals exclude provisioning and backup creation.

On the preceding revision `c68d2dc`, both suites rejected an unregistered
test client in the protocol audit. The [repair](https://github.com/MuBoori/DuneSprout/commit/f59e7f6899f12e9db0bde4f37cfa99406ffe576d)
requires HTTP/1.1 for this source in both the textual and preprocessed checks.
The later retained journal changes are outside the verified `6ea78b6` revision.
Its loopback restart still supplied the retirement floor externally.

## Earlier console repair revision

The original checker at `dc8edcc` verified
`bb6be126d6b76b424bd0c7077980a7878f86c1f9` on 31 December 2026 UTC.
All three jobs completed on attempt one for this revision.

| Job | Result |
| --- | --- |
| [Linux](https://github.com/MuBoori/DuneSprout/actions/runs/52873621443/job/163684942069) | 41 successful steps, including both full builds and forced suites, OpenSSL and PostgreSQL advisories, both OCaml audits, sanitizer and installed-package checks. |
| [macOS](https://github.com/MuBoori/DuneSprout/actions/runs/52873621443/job/163684942471) | 39 successful steps, including both full builds and forced suites, both OCaml audits, sanitizer and installed-package checks. The console step took 106 seconds. |
| [Clean Linux installation](https://github.com/MuBoori/DuneSprout/actions/runs/52873641785/job/163685012137) | The archive digest in the runner log matched the local Git archive. |

The source archive SHA-256 was
`9a509c1a684400e9ada414692d2448943268d5837cc93e1427e247b1916984f5`.
The [PR event](https://github.com/MuBoori/DuneSprout/actions/runs/52882259716)
separately passed the install check on GitHub's synthetic merge. Check the
final release commit independently.

The [current checker](../continuous-integration.md#collect-evidence-for-one-revision)
requires additional steps for cutover and worker recovery. The earlier
workflow does not satisfy these requirements. The automatic archive check
matched the earlier clean install log and rejected a different checkout.

## Initial CI repair

The source commit is `54a9eb706742c8c9f4c5f6f8c4a613e867a725d7`.
The [clean Linux install](https://github.com/MuBoori/DuneSprout/actions/runs/52836741750)
passed on that commit. Its uncompressed Git archive matched the local
SHA-256 `5f65d9bcc9892e6d63ba7454044c9a935e170a38569c93d7d782e32932ea280f`.
This is a source digest. The [automatic PR check](https://github.com/MuBoori/DuneSprout/actions/runs/52834052888)
used GitHub's synthetic merge and has a separate archive.

The [Linux job](https://github.com/MuBoori/DuneSprout/actions/runs/52834046023/job/163550801958)
passed both full profiles, the advisory and dependency checks, sanitizers
and installed consumers. Local macOS builds and both forced suites passed.
The [hosted macOS retry](https://github.com/MuBoori/DuneSprout/actions/runs/52834046023/job/163582878886)
passed both full suites. The manual run was cancelled after its installed
console step stalled for 43 minutes.

The [merge](https://github.com/MuBoori/DuneSprout/commit/1225fbb10647a89b1e26964c0a8404aca8dfcb35)
has the identical Git tree `7a7b71689fc626d221fa1dc0dc151924ef672e3e`.
Its [post-merge checks](https://github.com/MuBoori/DuneSprout/actions/runs/52837169452)
passed Linux and both full macOS suites. The installed console step stalled
again on macOS. Neither run qualifies the complete matrix.

## Follow-up on the installed console test

The [first diagnostic run](https://github.com/MuBoori/DuneSprout/actions/runs/52861421135/job/163643651869)
found Python waiting indefinitely in subprocess cleanup on the first
interactive bytecode case. The next run [reported ENOTTY](https://github.com/MuBoori/DuneSprout/actions/runs/52867763451/job/163678223836)
when checking terminal attributes after child exit. Three local regressions
reproduced stale readiness, a full 8,192-byte terminal transcript and loss
of the slave after the child reopened its terminal. The test now uses an
isolated process group without making the child a session leader, drains
the master while the process exits and bounds cleanup. It still checks
both descriptor flags and terminal attributes.

Two Linux test issues arose on intermediate revisions.

- Forcing a minor collection while the instrumented worker waited at its
  cleanup barrier reproduced the isolated `rng-drain` timeout. The fixture
  now releases the OCaml runtime around the test-only wait. All eleven
  local fault cases passed, including the new collection regression.
- The PostgreSQL retained reader missed the five-second startup marker
  deadline once. Delaying the opening marker by 5.2 seconds reproduced
  the failure locally. The fixture now uses the existing twelve-second
  client allowance for startup and keeps the five-second deadline for
  subsequent markers, including partial lines. The original runner did
  not establish why startup was delayed. No production timeout changed.

## Local changes based on the initial CI repair

| Revision | Verified scope on macOS arm64 |
| --- | --- |
| `d827ce8d993d255190cb312a3a1746a17bedc2ef` | Installed authenticated starter and [restore drill](restore-drill.md) in development and release against disposable PostgreSQL 15.20. Two accounts and notes, two jobs, one prior receipt and one prior effect survived restore. Lease recovery produced the second receipt and effect. Repeating the completed operation changed no tracked rows. |
| `182cae2670d4bad62cf87b61bfac5a70bcbef586` | Integrated form, query, recovery and CI tooling changes. Discovery, both full builds and both forced suites passed serially with four Dune jobs. Each suite started 121 disposable clusters. Both passed 163 database compilation rejection cases. |
| `93b10da7ecd4ab89a561b18cfe0710622d39185e` | Adds only test fixtures and documentation. [Controlled client](pq-http-preview.md#controlled-application-client) passed in both profiles and under ASan and UBSan. Single-job release checks passed discovery, CI smoke, Service Desk, form wire, owner-note browser, HTTP transport and typed dispatch targets. The generated CLI preflight and the existing maintenance and replay table checks passed. |
| `83b7072a41f357f09839743e6b273a2f85fae1c8` | Includes the CI fixes and the [controlled cutover drill](pq-http-preview.md#cutover-with-active-reads). The HTTP PQ qualification and operator targets passed in both profiles with one Dune job. Two simultaneous requests exercised rotation, revocation and handler cleanup. Restart used an explicitly supplied floor. |

The restored application migration manifest digest was
`3137d0d3a30ffd8400939e96b265ee54df1e19ef279a4e0550eaf08354d66632`
in both profiles. The recovery exercise used synthetic records and no
operator data. The Service Desk table checks validated existing evidence.
Fresh independent comparisons remain open. The local changes in this table
are outside the hosted test-fix revision. Rerun all checks on the combined
source before selecting a release candidate.

Two earlier runs under concurrent local load exposed process-test failures.
One observer could miss a child with a 500 ms idle limit. Delaying the
observer by 900 ms reproduced the failure. Checking the guard's cleanup
window passed both delayed and normal runs. A separate error-table case
reported a guard refusal before the expected idle timeout. It passed in
isolation and in both integrated suites. Its original cause remains
unconfirmed. Retain both cases in future runs.

## Requirements before promotion

- Select an exact Linux candidate and repeat the complete matrix, clean
  installation and dependency audits. Verify upstream OpenSSL availability
  and provenance, requalify the replacement for the interim backports,
  and record the final artifact digest, inventory and signed provenance.
- A no-reply commit check alone does not enforce the CI gates. Confirm the
  required review and check rules with an authorized failing-merge exercise.
  Validate the private security-reporting channel independently.
- Qualify controlled ingress, the supported client and authenticated
  handoff under load. Keep development listeners closed to production.
  Test the two-account scenario and session revocation on approved staging.
- Agree workload, shutdown, recovery time and data loss limits before
  testing. Rehearse overload, alerting, restore, rotation, reconciliation
  and rollback. Start the independent review with the [security test map](security-review.md)
  and retest the findings.
- Record release-owner and security-reviewer approval against the exact
  artifact. Deployment and publication each require operator authorization.
  See the [roadmap](../release-plan.md) for all exit criteria.
