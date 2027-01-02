# Continuous integration

## Pull requests

[Framework checks](../.github/workflows/ci.yml) runs the full Linux and
macOS matrix for PRs into `main` and for merge groups. Each platform builds
and tests development and release. Updates to a PR cancel its superseded
matrix run. Pushes and manual runs keep separate concurrency groups.
These checks use GitHub-hosted runners with read-only repository contents.
Review fork changes to workflows, build scripts and dependencies before
approving a run. Keep credentials and deployment environments out of PR jobs.

[Clean Linux install](../.github/workflows/pull-request.yml) runs on pull
requests into main, merge queue checks and manual dispatch. The job checks
the candidate commit selected by GitHub, which can be a synthetic merge.
It runs the same [native advisory gate](../scripts/ci/audit-native.sh) as
main before building. It records the commit and SHA-256 of a Git archive. Only tracked archive
content goes into the [Ubuntu amd64 container](../scripts/ci/linux.Dockerfile).
The job uses a hosted runner, read-only repository contents, a pinned checkout
without persisted credentials, no secrets, no shared build cache and no
publishing step. Keep untrusted PR code off self-hosted runners.

The advisory reader retries an opening timeout or HTTP 500, 502, 503 or
504 once after two seconds. A Retry-After header ends the check so the
operator can retry later. A redirect, denied request, incomplete body,
invalid record or unresolved finding still fails the job. A failed fetch
cannot substitute for an audit result.

The [bootstrap](../scripts/ci/linux-install.sh) checks the platform and clean
tree, creates a fresh switch with opam 2.6.1 and OCaml 5.5.2, and provisions
the checksum-pinned native dependencies. Only the disposable non-root Docker
build uses the opam option to disable nested sandboxing. Keep opam sandboxing
enabled on the host. Ubuntu updates and the opam solver use live repositories,
so record the resolved package list with each run.

The [consumer check](../scripts/ci/verify-install.sh) verifies the repaired
PostgreSQL binding and ABI marker, compiles the distribution, runs discovery,
compiler policy tests and real migrations against a disposable cluster.
It [reconstructs the Caqti sources](../lib/postgresql_driver/README.md#verify-the-driver-source)
from the bundled driver and patch. It installs into a temporary prefix and
compares the licenses, driver source notes and patch byte for byte. On Linux the demo
must load libpq, libcrypto and libargon2 from their provisioned prefixes.
The installed CLI runs outside the source tree. Both plain and authenticated
starters must build `@verify` and install into separate prefixes in development
and release. Each installation must contain both reviewed starter notices.
An installed `dsprout` also exercises
project checks, command discovery, loopback HTTP, job generation and migration
preview and apply against a disposable database. The generated Darwin locks are checked
for compiler and binding pins. Linux does not install from those locks.

## Reproduce locally

Review the candidate and Dockerfile before running. Use a disposable Docker
engine with Linux amd64 support. Emulation on ARM can be substantially slower.
Run from the repository root with a clean commit. Uncommitted changes are
excluded. Use Bash so an archive failure stops the pipeline.

```bash
set -eo pipefail
git rev-parse HEAD
inventory=$(mktemp -d)
git archive --format=tar HEAD | docker build --platform linux/amd64 --no-cache \
  --target inventory --output "type=local,dest=$inventory" \
  --progress=plain --file scripts/ci/linux.Dockerfile -
python3 -I scripts/ci/install_inventory.py summary "$inventory"
printf 'Review files in %s\n' "$inventory"
```

The final Docker stage exports six files. `installed.json` indexes regular
files in the tested release prefix by relative path, size, mode and SHA-256.
`native.cdx.json` describes the three provisioned native dependencies.
`opam.txt` lists the installed names and versions from the audited switch
export, including test dependencies. `opam-audit.txt` records the two
[advisory checks](dependency-audit.md#check-each-ocaml-switch).
`native-images.txt` ties the installed demo to the native inventory and
three library files selected without loader overrides. `starter-notices.txt`
records the framework license and scope note after checking both generated
projects and their four independent development and release installs.
The export excludes binaries, raw scanner logs and switch exports.
The `linux-install-v3` summary lists six SHA-256 values in order for `bin/dsprout`,
`bin/framework-demo`, `bin/framework-new`, then the three inventory files
in the order above, excluding the three verification reports. The second line is the
audit report after both package digests have been checked against `opam.txt`.
The third line is the checked native image report. The fourth line,
`starter-notices-v1`, gives the SHA-256 digests of the license and scope
note in that order. The runner checks
the demo digest, pinned versions, source and patch references, linker
aliases and selected file hashes against the exported inventories.
Hosted checks keep these results in the job log.
Retain the files from the exact reviewed build for a release assessment.
A later build can resolve different packages and produce different binaries.

The hosted job discards the tested prefix. Discard the disposable runner
or engine after the run. No system-wide framework installation is required.
For a faster check after [local setup](development.md), run
`opam exec --root .opam-root --switch . -- bash scripts/ci/verify-install.sh`.
This reuses the host switch and does not demonstrate a clean Linux install.

## Full checks and release evidence

Before testing the applications on macOS, CI puts a competing libpq ahead
of the provisioned client in a disposable discovery test. It then installs
the OCaml dependencies using the [scoped selector](../scripts/macos-libpq.sh).
The [linkage check](../scripts/ci/check-macos-libpq.sh) requires the installed
binding to load the provisioned client and rejects direct SSL or crypto
library dependencies on that client. Missing evidence fails revision
verification. See [local setup and repair](development.md#new-checkout).

Both matrix jobs also check the [final executable](../scripts/ci/native_images.py)
after each full build. The probe recreates the provisioned file inventory
and requires a byte-for-byte match. With loader overrides removed, it runs
offline inspection and checks the paths reported by the macOS dynamic
loader or by Linux `ldd`. Each selected library must resolve to the
provisioned file. The `native-images-v1` report contains the platform,
profile and five SHA-256 digests in order for the demo, native inventory,
libcrypto, libpq and libargon2. Only the demo digest may vary between
profiles in a job. Each job has its own installation.

[Framework checks](../.github/workflows/ci.yml) also runs on pushes to main,
version tags matching `v*` and manual dispatch. It retains the Linux and
macOS matrix, advisory and dependency checks, installed consumers, native
transport checks and both forced test suites. Run it manually on the trusted
candidate before tagging. A tag run by itself cannot prevent tag creation.

## Verify merge protection

Triggering CI does not configure a merge requirement. First observe all four
job names on a PR targeting `main`. For this repository the proposed ruleset
requires the following checks from the GitHub Actions app, an up-to-date
branch and at least one approving review.

- `GitHub no-reply emails`
- `Clean Linux install`
- `check (ubuntu-latest)`
- `check (macos-latest)`

Use a trusted checkout and an authenticated GitHub CLI to inspect the
[active rulesets](https://docs.github.com/en/rest/repos/rules#get-rules-for-a-branch)
on `MuBoori/DuneSprout`. The command reads metadata only. It exits nonzero
if any proposed requirement is missing or the query fails.

```sh
python3 -IB scripts/ci/merge_rules.py
```

This checks rulesets only. Inspect classic branch protection, bypass actors,
fork approval settings and the workflows themselves separately. The app ID
does not identify a particular workflow. Review changes to check names,
triggers, permissions and skipped steps. See GitHub's
[required check guidance](https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks).

With separate authorization, a repository administrator can apply the rules
after confirming another eligible reviewer is available. Then use a disposable
PR to verify enforcement without merging it.

1. Record the base, head, test merge and passing job URLs. Confirm the checks
   are required and missing approval prevents merging.
2. Introduce a failing test in the disposable branch. Keep the workflow and
   rules unchanged. Obtain review for the drill and verify that the failed
   required job blocks merging even after other requirements are met.
3. Revert the test on the same branch. Record the new SHA, successful jobs,
   approvals and eligibility to merge. Close the PR without merging.
   Keep both outcomes and the ruleset observation with the candidate record.

Never accept a skipped or unstarted job as release evidence. These workflows
do not publish packages, change visibility or configure branch protection.

## Collect evidence for one revision

Use the full matrix from a push to main or dispatch it on a reviewed ref.
Dispatch the clean install separately on that exact revision. Use the
Commit privacy run from a branch push at the same SHA. PRs can use the
base branch's privacy policy, and PRs and merge groups may test a
synthetic merge. Neither event qualifies a release.
Use the full commit ID and numeric Actions run IDs from the run URLs.
Run the checker in a clone containing that commit with Python 3.12 or
later and GitHub CLI.

```sh
python3 -I scripts/ci/candidate_checks.py "$REVISION" \
  --framework-run "$FRAMEWORK_RUN" --install-run "$INSTALL_RUN" \
  --privacy-run "$PRIVACY_RUN"
```

The command reads job metadata for all four checks and logs for the clean
installation and both framework jobs. It requires the no-reply history
check and the disposable hook tests to pass. It records the privacy job
link without downloading its log or collecting email addresses.
It prints JSON only on success. It requires both platforms, the development
and release suites, dependency audits, installed consumers and a clean
Linux install. Both platforms must run compiled discovery before each full
build. Linux must also pass the native `@test/account_browser` and
`@test/owner_notes/browser` gates, both installed note applications and
the independently installed account and HTTP consumers in development and
release. The [browser step](../scripts/ci/account-browser.sh) uses the
runner's Chrome, disposable profiles and a separate Python environment
with the [driver wheel pinned by digest](../scripts/ci/browser-requirements.txt).
A missing browser or driver fails the step. The two generated apps share
one generator installation per profile. Each has separate deployment files,
browser profiles and databases. The browser checks submit the full
[160-byte note](owner-notes.md#protected-note-forms) and reject oversized
edits before verifying the saved text. These tests use loopback HTTP
and owned PostgreSQL clusters. They cannot qualify a deployed HTTPS client.

Both platforms must run the [controlled client cutover](verification/pq-http-preview.md#cutover-with-active-reads)
and [two-slot admission check](verification/pq-http-preview.md#two-occupied-handshake-slots)
in both profiles. For each job and profile, the candidate checker requires
one admission report followed by the cutover, [retirement checkpoint restore](verification/pq-http-preview.md#restore-with-an-independent-retirement-checkpoint)
and pinned-client results in the same step. It records 14 peer helpers, a
peak of two and three reads under `controlled_admission`. The separate
`restore` result requires rejection of a stale journal, two denied clients
and exactly one recovery read. Earlier runs without that result cannot
qualify a new candidate. Linux must also pass the [PostgreSQL restore and worker
recovery drill](verification/restore-drill.md) independently in both profiles.
Each run must reject a signed-out cookie, a stale edit and an anonymous
session after restore, then allow a fresh sign-in. A separate two-account
test follows the accepted edit through a worker crash, receipt and session
revocation. The [uncertain submission drill](verification/restore-drill.md#when-confirmation-is-lost)
must then reconcile a rejected commit and a lost confirmation. In that
same cluster a [worker crash after receipt commit](verification/restore-drill.md#worker-crash-after-the-receipt-commits)
must leave one successful job after two attempts with a single effect insert.
The checker requires this result in both profiles under `worker_restart`. The
[workflow edit](verification/restore-drill.md#changing-one-submission-rule)
must hide a previously available action and deny the unchanged saved form.
An earlier successful job retained during a partial retry counts only for the same revision.
The install run must use manual dispatch because the pull request event
can check out a synthetic merge with a different archive digest.

To compare two clean installations, supply `--repeat-install-run "$SECOND_INSTALL_RUN"`
alongside the three run IDs above. Use a second manual dispatch at the
same commit. Retrying an existing run keeps its run ID and cannot count
twice. The checker reads both job logs, verifies both Git archives and
starter notices, and requires identical CLI, demo, installed file inventory,
native inventory, linked libraries, package counts and package projections.
On a mismatch it reports the differing fields and emits no candidate JSON.

On success, `linux_install_repeat` records the second run, job, attempt,
link and advisory revision. The advisory database can change between
builds. Review both revisions before signing off. Without the option,
the report omits this field and gives no evidence of a repeated build.
Matching installation digests do not verify a deployment artifact or its
signed provenance.

Manual clean installs also log `install-file-v1` diagnostics for up to
12,000 files. Each line contains the inventory kind, the SHA-256 of a
UTF-8 path and the SHA-256 of its file record. The `prefix` paths are
relative to the Dune installation. The `native` paths start with the
component name and a slash before the relative file name. Match keys
against a private inventory with
`python3 -I scripts/ci/install_inventory.py fingerprints "$INVENTORY"`.
The output omits paths and contents. Predictable paths can still be
identified by hashing them. These diagnostics never replace either full
inventory digest.

The checker requires a separate `opam_audits` record for each platform job
and the clean container. For the container, the installed package digest
must match the Linux installation inventory. Earlier six-digest summaries
alone cannot qualify this check. Review differences in package digests
and advisory revisions across jobs before selecting a release build.

Review the tested workflows themselves. Check names alone cannot establish
what code ran. The checker compares the revision and digest printed before
the container build against the requested commit and the local
`git archive --format=tar` SHA-256. It refuses missing or ambiguous archive
steps, unavailable logs and reads over 60 seconds. The clean install log
is limited to 4 MiB and each platform’s framework log to 16 MiB. Raw logs stay
in memory. If logs expire, rerun the affected workflow on the exact
candidate before collecting new evidence.

The checker reads the PostgreSQL pin from that commit. For both Linux
profiles it requires six isolated harness clusters at the pinned version, the
expected seven relation counts, three denied session replays, one denied
login after deactivation, nine rejected [account state changes](verification/restore-drill.md#restored-account-state),
31 rejected [access changes](verification/restore-drill.md#restored-role-isolation)
including an additional connection before reopening,
two effects, two receipts and the completed private workflow. On the fourth
cluster, [physical recovery](verification/restore-drill.md#acknowledged-writes-after-the-base-backup)
must reject a stale backup, replay the acknowledged edit, receipt and logout
from WAL and record `physical_recovery` for both profiles. The separate
`private_submission` result records one rejection, one lost acknowledgement
and a single job, effect and receipt on the fifth cluster. The sixth
cluster supplies `workflow_edit` with the previous writer retired, one
withheld form, one denied unchanged POST and one receipt for an allowed
edit. Both profiles
must restore the same migration manifest. The `linux_recovery` field retains
the checked counts, manifest digest and replay interval. These intervals
include lease expiry and cannot establish a staging recovery target.

The required inventory step supplies `linux_install_sha256`. It records
the three tested commands and three inventory digests from the same job.
The `dsprout` and `framework-new` executable digests must match.
`starter_notice_sha256` records both files installed under
`share/APP_PACKAGE/LICENSES/`. The checker reads `LICENSE` and
`bin/scaffold_licensing.md` from the requested Git commit and requires both
digests in the same inventory step. Older checks without this report
cannot qualify a new candidate.
`native_image_sha256` records the selected files for the clean installation
and both matrix profiles on each platform.
They identify a development preview installation.

### Compare a private review copy with the hosted installation

Use a clean, trusted checkout of the reviewed revision. Save the successful
`candidate_checks.py` JSON separately as `$CANDIDATE` and obtain the full
commit ID independently. Never take either from the files being checked.
The optional `review` target exports the six records, the tested framework
installation in `prefix/` and the three selected shared libraries in `native/`.
Keep this copy private and outside the checkout. Use a disposable Linux
amd64 builder. The default `inventory` target exports only the six records.

```bash
set -eo pipefail
umask 077
test "$(git rev-parse HEAD)" = "$REVISION"
review=$(mktemp -d)
git archive --format=tar "$REVISION" | docker build --platform linux/amd64 --no-cache \
  --target review --output "type=local,dest=$review" \
  --progress=plain --file scripts/ci/linux.Dockerfile -
python3 -I scripts/ci/install_inventory.py verify "$review" \
  --candidate "$CANDIDATE" --revision "$REVISION"
```

Verify an isolated, read-only copy with no concurrent writers. The command
reads the files without running installed programs. It recomputes the exact
file inventory, checks the six records and compares the resulting hashes,
package audit, native image report and starter notices with the clean Linux
job for that revision. It also hashes the bytes of `libcrypto.so.3`,
`libpq.so.5` and `libargon2.so.1` against the native inventory. The builder
copies each link target as a regular file. A missing, changed, extra or
linked entry in `native/` fails verification. Rebuild older review copies
that lack this directory. Never fill it from the reviewer's system.

The library check covers the selected files' contents. Loader paths and
permissions on the deployed host need separate review. Directory metadata,
ownership, timestamps and empty directories are outside the framework file
inventory. A separate build may differ
even at the same commit. Investigate a mismatch before proceeding. Keep
the original CI record unchanged.

Matching files cannot authenticate the supplied CI record or a release.
The deployable artifact, complete runtime dependency inventory, signed
provenance, reviewer decisions and staging evidence still need separate
verification. This command has no release or deployment authority.

## Public compatibility checks

Use a full Git checkout including the first public import
`6d6be5fac399f6e0e4728453603d72d6152b05f4` and a later candidate commit.
Follow [development setup](development.md) for the local switch, native
prefixes and PostgreSQL binaries. Scope database access to disposable clusters.

```sh
export EIO_BACKEND=posix
opam exec --root .opam-root --switch . -- python3 -B test/package_scaffold/test_compatibility_provenance.py
opam exec --root .opam-root --switch . -- python3 -B test/package_scaffold/check_compatibility.py
opam exec --root .opam-root --switch . -- python3 -B test/queue/test_upgrade_provenance.py
opam exec --root .opam-root --switch . -- python3 -B test/queue/check_routing_upgrade.py --profile release
```

The scripts archive committed sources and reject a missing, unrelated or
identical baseline. They disable lazy Git fetches and replacement objects.
The extension test compares source bytes across two independent installations.
The queue test builds the three worker probes from the original public tree
and runs the candidate's installed native and bytecode scenarios against
disposable PostgreSQL. Both public revisions already contain routing, chains
and batches. This comparison tests how separately built workers handle the
different kinds of work. It cannot establish compatibility with a worker
released before those features existed.

Use `--historical` on either compatibility command only in a checkout
containing its original pre-import ancestry. Missing historical objects
fail explicitly. Neither command substitutes a different baseline on failure.
