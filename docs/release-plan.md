# Open-source and production release plan

**Decision proposed for maintainers.** Publish a development preview once
the public repository is safe to share. Keep production serving disabled
until a specific deployment profile passes the production checks below.
Full Laravel parity is outside the first release.

## Starting point

DuneSprout is a development preview. Check [current CI](continuous-integration.md) and [security status](security-status.md). Historical upgrade tests need prior revisions unavailable in this initial import.

The milestone names, platform and review roles below are proposals. Record
each decision in the release issue. For every completed item, attach the
commit, platform, reviewer, date and evidence. Keep sensitive evidence private.
Recheck affected items after a change. An unverified requirement remains open.

See the [publication inventory](publication-inventory.md) and [controlled HTTP client results](verification/pq-http-preview.md) for current evidence.

## 1. Public developer preview · proposed v0.1.0

**Release owner** oversees publication. **Security reviewer** approves the
exposure review. Keep the repository private during this work.

- [ ] **P0.1 Choose a public identity and license.** Confirm the project name,
  package namespace, maintainer contact and ownership of contributions.
  The owner selected [Apache-2.0](../LICENSE) for original framework code,
  documentation and framework-authored starter templates. Review the
  [retained terms](../THIRD_PARTY_NOTICES.md) against actual source archives,
  generated applications and binaries. Verify contributor rights and notices.
- [ ] **P0.2 Review everything that would become public.** Scan all branches,
  tags, history and release archives for secrets and private data. Review
  Actions logs and artifacts, issues, PRs and attachments. Ten tracked
  verification files contained a personal home path in the reviewed tree.
  The tracked paths were cleaned in PR #12. Review older copies separately. Triage test certificates, fixtures and operator records.
  Revoke exposed credentials before publication. If the history cannot be
  shared safely, seek approval for a clean public import with attribution.
  Do not rewrite shared history as part of routine cleanup.
- [ ] **P0.3 Verify external reporting.** Review the [security policy](../SECURITY.md),
  [contributor guide](../CONTRIBUTING.md), [conduct policy](../CODE_OF_CONDUCT.md),
  [changelog](../CHANGELOG.md) and templates on the destination repository.
  Publish private conduct contacts and a fallback security contact. Once
  public, enable private vulnerability reporting and verify a harmless
  submission, receipt and private reply before announcing the preview.
- [ ] **P0.4 Require automated checks.** Add a short, read-only, secret-free
  PR workflow for builds, discovery, compiler policy, migrations on disposable
  PostgreSQL and generated starter verification. Use isolated hosted runners
  for untrusted changes. Pin third-party actions by reviewed commit. Keep
  publishing credentials out of PR jobs. Run the full existing matrix on
  trusted revisions and before tags. Verify a failing check blocks merge and
  an untrusted PR cannot publish. Require review and passing checks on main.
- [ ] **P0.5 Prove installation from scratch.** Start with Linux x86-64 as
  the proposed reference target. Run the [setup](development.md) in an empty
  environment with no private switch, caches or local paths. Verify the
  native pins and patched binding, library closure and generated locks.
  Set accurate license, maintainer and project links on packages. Run
  `opam lint`, install the candidate from its archive and exercise both
  generated profiles with `dune build @verify`. Record the exact supported
  versions, checksums and uninstall steps. Resolve package name availability
  before submitting to the public opam repository.
- [ ] **P0.6 Authorize publication.** Obtain explicit owner approval for the
  reviewed repository and release commit. Publish the approved source and
  preview notes, then verify an anonymous clone and clean install. Record the
  public tag, archive digest, known limitations and private reporting link.
  Keep production refusal covered by tests.

Publication references include GitHub's [license guidance](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/licensing-a-repository),
[visibility consequences](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/managing-repository-settings/setting-repository-visibility)
and the [opam packaging guide](https://opam.ocaml.org/doc/Packaging.html).

## 2. Production engineering · before the first release candidate

**Proposed first scope.** One Linux deployment with a controlled client,
qualified private ingress, a single application host, PostgreSQL via private
Unix socket, separate runtime and migration roles, preprovisioned accounts,
server-rendered forms and one local worker. No general browser compatibility
claim until real client negotiation is demonstrated. Exclude remote database
access, multi-host failover, mail and optional integrations from this support
statement. Keep excluded paths disabled or outside the release artifact and
review every linked dependency. Publish the support matrix.

Start the transport feasibility test in parallel with preview preparation.
It is the first production engineering priority.

| Priority and owner | Required result | Evidence to close |
|---|---|---|
| P0.7 Transport lead | Select a real supported client and termination boundary that satisfy the [PQ contract](superpowers/specs/2026-12-03-post-quantum-security.md). Require TLS 1.3, verified peer identity, approved PQ key establishment and signatures, RSA-free trust and no classical fallback. | Record an actual end-to-end negotiation, chain checks, authenticated local handoff, rejection of wrong identity, expiry, disallowed algorithms and downgrade, plus bounded handshake resources. If no client qualifies, stop at preview. |
| P0.8 HTTP and auth lead | Introduce a distinct production bootstrap. Validate configuration before binding, trust only the designated ingress and enforce host, origin, cookies, CSRF, session revocation, account quotas and request limits. | Negative configuration and proxy tests, real supported-client login and logout, cross-account denials, session rotation and revocation under concurrency. Development mode must never serve as the production entry point. |
| P0.9 Security lead | Document key custody, provisioning, rotation, revocation, emergency replacement, redaction and recovery. Close applicable [security contract](superpowers/specs/2026-12-03-ocaml-framework-security-contract.md) gaps and review every privileged module. | Demonstrate rotation and revocation under traffic, audit evidence, compiler rejection tests, native review and protocol fuzzing. Map applicable [OWASP ASVS](https://owasp.org/www-project-application-security-verification-standard/) requirements to tests and document unsupported features. |
| P0.10 Release engineer | Qualify the complete release supply chain using the [audit record](dependency-audit.md). | Clean reproducible build, verified inputs before and after build, software bill of materials covering OCaml, native and system components, advisory triage and verifiable signed provenance under the approved policy. Test that failed checks prevent publishing. |
| P0.11 Database and operations leads | Rehearse upgrade, rollback, backup restoration and worker recovery using disposable infrastructure. | Restore onto a clean host, check data and migration ledger, replay interrupted jobs and verify idempotent receipts. Reconcile uncertain commits without blind retries. Document irreversible migrations and tested recovery steps. |
| P0.12 Reliability lead | Define a target workload and numerical thresholds before testing. Include tail latency, errors, CPU, memory, connection and queue budgets, shutdown deadlines and recovery time and data-loss limits. | Reproducible load and soak results on the target platform, overload rejection and recovery, worker and database interruption tests, graceful shutdown, redacted telemetry and a demonstrated alert and rollback drill. |

**Separate deployment gate.** Before supporting remote PostgreSQL or high
availability, provision approved independent disposable hosts and run the
[deployment probe](verification/pq-postgres-deployment-probe.md), including
rotation, revocation, lag and recovery. The container tests on one Mac do
not establish independent-host behavior. No such deployment is currently
available. Keep this claim out of the initial local-socket profile.

## 3. Release candidate to v1.0

- [ ] Freeze the supported API and configuration surface, dependency versions,
  release artifact and migration compatibility rules. Publish upgrade and
  rollback guides, security support duration and the patch release procedure.
- [ ] Exercise an installed application from the exact candidate on staging.
  Require a real end-to-end workflow from sign-in through owner-private
  changes and worker receipt to sign-out. Retain integration test reports.
  AI coding scores measure developer experience only.
- [ ] Obtain independent security review and retest fixes. Block promotion
  for open critical or high findings, missing mandatory evidence, unverifiable
  artifacts or failed recovery. Document owners and deadlines for other risks.
- [ ] Have the release owner and security reviewer record a go or no-go
  decision against the exact digest. Publish v1.0 only for the qualified
  profile. Require operator approval separately for live deployment.

## First three pull requests (planned sequence)

1. **Public inventory and cleanup.** Produce a private exposure report, a
   public-safe file list and a third-party rights inventory. Resolve the
   identity and license decisions before adding license headers.
2. **Contributor and security entry points.** Add the approved license,
   notices, private disclosure instructions, support scope and clean-start
   instructions. Test the reporting path without sending sensitive material.
3. **Automated release checks.** Add the isolated PR workflow and clean
   install smoke test. Record the first green run and a deliberate failure
   on a test branch. Keep any repository settings changes separately approved.

Defer Laravel feature expansion and further AI token optimization until the
preview gates and transport feasibility decision are complete.
