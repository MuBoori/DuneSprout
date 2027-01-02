# DuneSprout production roadmap

**Public development preview · production serving disabled · 1 January 2027**

The [source preview](https://github.com/MuBoori/DuneSprout/commit/f3e13a596fdecc91b32cd3e0cc70b07a9a4b2ffa)
is public under [Apache-2.0](../LICENSE) with [retained third-party terms](../THIRD_PARTY_NOTICES.md).
The first release target is one Linux server with local PostgreSQL and a
controlled post-quantum client. Keep production serving disabled until all
gates below pass for the same reviewed candidate. See the
[revision-specific results](verification/production-preflight.md).

## Application rules and maintainability

1. **Write the rule once.** Use the [ticket workflow](typed-workflows.md)
   to check whether the page and POST handler agree on the available action.
   Keep the conditional PostgreSQL write and durable job in one transaction.
   Count every place the rule still needs repeating, including migrations.
2. **Measure how changes fail.** In the [maintenance pilot](verification/service-desk-maintenance.md),
   the page and handler gained separate checks when cancellation arrived.
   The [workflow rerun](verification/service-desk-replay.md) kept both
   paths on one rule and preserved all prefilled actions on a full desk.
   The [installed rule edit](verification/restore-drill.md#changing-one-submission-rule)
   checks a saved form against a tightened rule with the same session and row.
   Repeat the
   [five changes](typed-workflows.md#five-changes-to-compare) with matched
   resources and rotated order. Record which errors reach the grader.
3. **Verify larger forms and named queries.** The [opt-in declaration](validation.md#larger-protected-forms)
   accepts up to eight fields of 256 UTF-8 bytes each. Compact forms retain
   the original three-field and 64-byte limits. The [owner notes repository](../examples/owner_notes/owner_notes.ml)
   now binds named typed parameters. Repeat the wire, compiler and PostgreSQL
   checks before measuring the cost of editing a larger desk.

The [PHP feature inventory](laravel-acceptance.md) remains a historical
reference. Pause parity work, throughput tuning and new post-quantum
features. Leave browser compilation and experimental compiler modes for
later. The supported compiler must be enough for the first experiment.

- Keep the existing post-quantum requirement and RSA prohibition. Ordinary
  payment and delivery endpoints that cannot negotiate the required profile
  remain unavailable through the [outbound client](outbound.md). A separate
  compatibility profile would need an explicit policy decision and review.
  Do not silently retry with a different profile.
- Keep one serving domain as the baseline. With two independent sessions,
  [signed-in reads](verification/http-multicore-2026-12-05.md) fell from
  1,034 to 996 to 932 successful requests/s at one, two and four domains.
  Revisit only after the workflow experiment. Hold the total pool size fixed
  and measure lock waits, pool waits and tail latency before attributing cause.

## First deployment to qualify

This is a proposed support boundary. Each row needs evidence from the same
release candidate before it can become a support commitment. Every protected
network connection must enforce the approved post-quantum profile. RSA and
classical-only fallback are prohibited across all deployment profiles.

| Component | First target | Outside the first target |
| --- | --- | --- |
| Host | One Linux x86-64 application host, one ingress and one worker | Multi-host failover, autoscaling and other operating systems |
| Transport | A named, controlled client and ingress enforcing the [PQ contract](superpowers/specs/2026-12-03-post-quantum-security.md) in both directions | General browser compatibility |
| Database | Local PostgreSQL over a private Unix socket with separate runtime, migration and worker roles | Database TCP, replication and remote PostgreSQL |
| Application | Preprovisioned sign-in, owner-private server-rendered forms and a durable local job | Public signup, recovery mail, external brokers and optional integrations |

On staging, a tester must be able to sign in, create a private record, submit
a change, restart the worker, see a single receipt and sign out. A second
account must be denied access to that record throughout. Verify the revoked
session cannot read the record after sign-out. Live operations require
separate authorization.

## Priorities and exit criteria

Production promotion requires every row. Local transport work is limited
to synthetic identities, public reads and disposable loopback fixtures.
The P0 references preserve the original release checklist identifiers.

| Order | Owner and status | Next change | Evidence required to finish |
| --- | --- | --- | --- |
| 1A | Release engineering (P0.4, P0.5, P0.10) · **blocked** | Verify [merge protection](continuous-integration.md#verify-merge-protection) and qualify a reviewed OpenSSL update. | Both native advisory scans and both OCaml audits pass. Save the Linux installation run, full Linux and macOS results, component inventory and artifact digest. Demonstrate a failing check blocks merge. |
| 1B | Transport (P0.7) · **loopback only** | Qualify a supported client against the existing test listener, then a deployed ingress and authenticated local handoff. | Verify TLS 1.3, ML-KEM-768, ML-DSA-65, peer identities, presented certificates and trust anchors. Reject wrong identity, expiry, revocation, extra RSA material and fallback before dispatch. Show handshake limits and cleanup under load. |
| 2 | HTTP and authentication (P0.8) · **blocked on 1B** | Add a distinct production bootstrap with typed configuration, authenticated ingress identity and protected form submissions. | Reject invalid configuration before bind. Exercise host, origin, cookie, CSRF, session rotation, revocation, account isolation, quotas and request bounds with the qualified client. Preserve production refusal on development entry points. |
| 3 | Database and operations (P0.11) · **open** | Rehearse a migration, backup restore, worker crash and key rotation using disposable instances. | Restore to an empty database, compare ledger and rows, prove least privilege, verify one durable receipt after replay and reconcile uncertain commits. Document rollback or forward repair for each irreversible change. |
| 4 | Reliability and security (P0.9, P0.12) · **open** | Agree workload and recovery budgets, then run soak, overload, failure and independent security reviews. | Record p95/p99 latency, errors, CPU, memory, pool and queue saturation, shutdown deadlines, alert delivery, recovery time and maximum data loss against thresholds set before the run. Retest fixes and exercise rollback. |

## Qualification work

1. **Public checkout compatibility · verified on the CI revision.** The first public
   import is the fixed ancestor. The same view extension rebuilt with both
   installed generators. Separately built worker probes and current native
   and bytecode consumers passed on disposable PostgreSQL. The hosted
   [matrix and install](verification/production-preflight.md#verified-ci-revision)
   passed on `44582d6`. Repeat on the release candidate, including the
   [final native image checks](dependency-audit.md#verify-the-native-sources)
   in both profiles and the clean installation.
   [Procedure and limits](continuous-integration.md#public-compatibility-checks)
2. **Qualify a controlled application client.** The [loopback experiment](verification/pq-http-preview.md#cutover-with-active-reads)
   checks enrolled peers and retires active reads during client and server
   rotation. A [two-slot check](verification/pq-http-preview.md#two-occupied-handshake-slots)
   also exercises handshake expiry, waiting clients and helper cleanup.
   Review client key custody, qualify the [retained revocation
   floor](http-pq.md#retained-floor-on-one-host) against an independent
   checkpoint after host restore and exercise rotation at the agreed load.
   Then prove the deployed ingress
   and authenticated handoff. Keep private
   form routes closed on the [test listener](http-pq.md).
3. **Rehearse restoration and worker recovery.** Run the
   [disposable restore drill](verification/restore-drill.md) on a generated authenticated
   starter, synthetic accounts, separate roles and a fresh database. Capture
   pre-failure and restored counts, the manifest checksum, job status and
   receipt uniqueness. Require [session reconciliation](verification/restore-drill.md#offline-session-reconciliation)
   and the [account state check](verification/restore-drill.md#restored-account-state)
   before reopening. Test denial of credentials revoked after backup.
   Repeat the [private submission](verification/restore-drill.md#private-submission-through-sign-out)
   with competing edits and a second account through sign-out. Reconcile
   [both submission outcomes](verification/restore-drill.md#when-confirmation-is-lost)
   by reading the owner's current state after a 503. Verify that a
   [post-backup edit and sign-out](verification/restore-drill.md#acknowledged-writes-after-the-base-backup)
   survive physical recovery and a stale base image cannot reopen. Rehearse the
   [migration recovery decisions](verification/restore-drill.md#migration-recovery-decisions) without
   automatically retrying `commit_unknown`.
4. **Agree on staging targets before running traffic.** Use the
   [single-host measurement plan](verification/staging-metrics.md) to record
   workload and artifact identity, latency and capacity budgets, recovery
   targets and the approved plan digest. Compare observations offline and
   review the raw evidence independently. Staging requires separate authorization.
5. **Refresh the native dependency as soon as a reviewed release is available.**
   Keep the [interim backports](dependency-audit.md) until the replacement passes qualification.
   The [OpenSSL advisory](https://openssl-library.org/news/secadv/20261229.txt)
   schedules releases for 26 January 2027. Recheck availability and the
   [pin](../config/native-dependencies.json) then. Verify the archive and
   provenance, update discovery and build inputs together, and rerun native,
   TLS, database, sanitizer and installed-package checks on both platforms.
   Treat that date as a checkpoint for reviewing upstream availability.

## Evidence and outstanding decisions

- **Source preview published (P0.1, P0.2, P0.6).** The public history and anonymous clone were
  checked. Review [distribution rights](publication-inventory.md) again for
  compiled artifacts, package names, notices and bundled dependencies.
  Verify contributor permissions and maintainer metadata. Rerun exposure
  checks on each distributable archive. No tag, public opam release or
  production support follows from visibility.
- **Reporting enabled (P0.3).** [Private vulnerability reporting](../SECURITY.md)
  still needs an independent harmless submission, receipt and private reply.
  Confirm private fallback and conduct contacts before wider release.
- **Clean Linux install passed for the public preview.** [Run 52753618765](https://github.com/MuBoori/DuneSprout/actions/runs/52753618765)
  verified public commit `f3e13a5`. Recheck the exact release candidate.
  A successful [hosted matrix](verification/production-preflight.md#verified-ci-revision)
  on a review branch does not establish required reviews, branch protection
  or fork isolation. Verify each separately.
- **Local evidence.** See the [qualification record](verification/production-baseline.md)
  for commands, tested revisions, results and remaining gaps. Repeat affected
  checks whenever the source, native dependencies or deployment changes.
- **Deployment scope.** Remote PostgreSQL and high availability require
  approved independent disposable hosts and the
  [deployment probe](verification/pq-postgres-deployment-probe.md), including
  rotation, revocation, lag and recovery. No such deployment is available.
  This is a separate decision from the single-host profile.

## Release candidate and v1.0

Record the source SHA, artifact digest, platform, run links, date, reviewer
and decision for each item. Keep private infrastructure and secrets out of
published evidence.

- [ ] Freeze the supported API, configuration and dependency versions.
  Publish migration compatibility, maintenance, upgrade and rollback rules.
- [ ] Verify reproducible inputs, a software bill of materials and signed
  provenance under the approved policy. Test that failed checks prevent
  promotion. Follow the [dependency audit](dependency-audit.md).
- [ ] Review the [privileged modules](../config/trusted-modules.md), compiler
  rejection tests, protocol fuzzing, redaction and key custody. Exercise
  emergency rotation and revocation under traffic. Complete the
  [ASVS test map](verification/security-review.md) for the candidate.
  Obtain an independent review and retest findings.
- [ ] Install the exact candidate on staging and complete the two-account
  scenario, failure drills and recovery targets above. Developer benchmarks
  do not qualify a production workload.
- [ ] Record release-owner and security-reviewer approval for the exact
  digest. Block promotion for open critical or high findings, missing
  evidence, unverifiable artifacts or a failed restore. Assign owners and
  deadlines for all remaining risks. Obtain separate operator approval for
  any live deployment.
