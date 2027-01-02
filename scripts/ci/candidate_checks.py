"""Collect successful GitHub Actions checks for one reviewed DuneSprout revision."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[2]
REPO = "MuBoori/DuneSprout"
LINUX = "check (ubuntu-latest)"
MAC = "check (macos-latest)"
INSTALL = "Clean Linux install"
PRIVACY = "GitHub no-reply emails"
JOBS = {"ci.yml": (LINUX, MAC), "pull-request.yml": (INSTALL,), "commit-email.yml": (PRIVACY,)}
EVENTS = {"ci.yml": {"workflow_dispatch", "push"}, "pull-request.yml": {"workflow_dispatch"},
          "commit-email.yml": {"push"}}
ADVISORIES = "Audit pinned OpenSSL and PostgreSQL sources"
MAC_LIBPQ = "Verify macOS PostgreSQL binding linkage"
STARTER = "Installed default starter and typed configuration on Linux"
ACCOUNT = (
    "Native account browser and installed note forms (dev)",
    "Native account browser and installed note forms (release)",
    "Installed account and HTTP consumers (dev)",
    "Installed account and HTTP consumers (release)",
)
RESTORE = (
    "Restore starter, reject stale sessions and verify private workflow recovery (dev)",
    "Restore starter, reject stale sessions and verify private workflow recovery (release)",
)
COMMON = (
    "Verify final demo native images (dev)",
    "Verify final demo native images (release)",
    "Verify compiled discovery (dev)",
    "Verify compiled discovery (release)",
    "Inventory provisioned native files",
    "Audit the installed switch and the upstream binding version",
    "Verify installed mutual PQ HTTP transport and PostgreSQL quotas",
    "Verify controlled PQ client cutover and bounded admission (dev)",
    "Verify controlled PQ client cutover and bounded admission (release)",
    "Run opam exec -- dune build @all",
    "Run opam exec -- dune runtest --force",
    "Resolve generated starter package dependencies",
    "Native discovery and package paths",
    "Run opam exec -- dune build --profile release @all",
    "Run opam exec -- dune runtest --profile release --force",
    "Standalone C crypto vectors and wrapper checks under ASan and UBSan",
    "Generate, register and exercise a migration on disposable PostgreSQL",
    "Generate and exercise a least-privilege PostgreSQL repository",
    "Installed compiler for typed templates in the ordinary starter",
    "Installed scoped feature flags",
    "Installed generated starter with named queue discovery",
    "Installed starter online index registration and recovery",
    "Installed PostgreSQL private-pair enrollment and WAL and SQL reader revocation floors",
    "Installed native and bytecode read-after-write fences on physical PostgreSQL",
    "Installed native and bytecode listeners share verified account quotas",
    "Rebuild an unchanged view extension from the first public import",
    "Installed bounded compute and reviewed kernel composition",
    "Installed command authoring, interruption and prompts on generated applications",
    "Installed event publishers, request isolation and PostgreSQL after-commit delivery",
    "Installed single-use signed links on owned PostgreSQL and ordinary-code policy checks",
    "Installed audit chain and store consumer",
    "Installed notification consumers and issuance boundaries",
    "Installed queue consumers, policy and public baseline workers",
    "Installed Kit HTTP, queue and event command checks in independent build directories",
    "Run opam exec -- dune exec framework-demo -- routes",
)
REQUIRED = {
    PRIVACY: ("Check the submitted history without displaying addresses",
              "Exercise local hooks in disposable repositories"),
    LINUX: (*COMMON, ADVISORIES, STARTER, *ACCOUNT, *RESTORE),
    MAC: (*COMMON, MAC_LIBPQ),
    INSTALL: (ADVISORIES, "Build and verify the tracked candidate in a fresh x86-64 container",
              "Record Linux installation digests"),
}
OPTIONAL_SKIPS = {
    PRIVACY: set(),
    LINUX: {"Native build prerequisites (macOS)", MAC_LIBPQ},
    MAC: {ADVISORIES, STARTER, *ACCOUNT, *RESTORE, "Native build prerequisites (Linux)"},
    INSTALL: set(),
}


def passed(item):
    return item["status"] == "completed" and item["conclusion"] == "success"


def verify(revision, workflow, run_id, run, page):
    # The PR event checks out a synthetic merge even when the run reports
    # the PR head. The PR privacy job also uses the base commit's policy.
    if (run["id"] != run_id or run["head_sha"] != revision or run["event"] not in EVENTS[workflow]
            or run["path"] != ".github/workflows/" + workflow
            or run["head_repository"]["full_name"] != REPO):
        raise ValueError(f"run {run_id} does not identify the requested source and workflow")
    if not passed(run):
        raise ValueError(f"run {run_id} has not completed successfully")
    jobs = page["jobs"]
    if len(jobs) != page["total_count"] or sorted(job["name"] for job in jobs) != sorted(JOBS[workflow]):
        raise ValueError(f"run {run_id} has an unexpected or incomplete job list")
    evidence = {}
    for job in jobs:
        name = job["name"]
        if (job["run_id"] != run_id or job["head_sha"] != revision or not passed(job)
                or not 1 <= job["run_attempt"] <= run["run_attempt"]):
            raise ValueError(f"{name} lacks a successful result for this revision")
        names = []
        for step in job["steps"]:
            if passed(step):
                names.append(step["name"])
            elif (step["status"] != "completed" or step["conclusion"] != "skipped"
                  or step["name"] not in OPTIONAL_SKIPS[name]):
                raise ValueError(f"{name} contains an unsuccessful step")
        for label in REQUIRED[name]:
            if names.count(label) != 1:
                raise ValueError(f"{name} needs exactly one successful step for {label}")
        # Successful jobs can be retained from an earlier attempt on the same SHA.
        evidence[name] = {
            "run_id": run_id, "attempt": job["run_attempt"], "job_id": job["id"],
            "url": f"https://github.com/{REPO}/actions/runs/{run_id}/job/{job['id']}",
        }
    return evidence


def api(path):
    result = subprocess.run(
        ["gh", "api", "--hostname", "github.com", f"repos/{REPO}/actions/runs/{path}"],
        capture_output=True, check=True, timeout=60,
    )
    return json.loads(result.stdout)


def verified_jobs(revision, workflow, run_id):
    run = api(str(run_id))
    jobs = api(f"{run_id}/jobs?filter=latest&per_page=100")
    return verify(revision, workflow, run_id, run, jobs)


def archive_hash(revision):
    env = dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1")
    with subprocess.Popen(["git", "archive", "--format=tar", revision], cwd=ROOT,
                          stdout=subprocess.PIPE, env=env) as archive:
        digest = hashlib.file_digest(archive.stdout, "sha256").hexdigest()
        if archive.wait():
            raise ValueError("cannot archive the requested commit")
    return digest


def job_log(job_id, limit_mib):
    # Read only from the verified job. Never write the raw log to disk or
    # propagate its contents into the evidence JSON or an error message.
    if type(job_id) is not int or job_id <= 0:
        raise ValueError("invalid job ID")
    path = f"repos/{REPO}/actions/jobs/{job_id}/logs"
    deadline = time.monotonic() + 60
    data = bytearray()
    with selectors.DefaultSelector() as selector, subprocess.Popen(
        ["gh", "api", "--hostname", "github.com", path],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as child:
        try:
            selector.register(child.stdout, selectors.EVENT_READ)
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise ValueError("job log timed out")
                chunk = os.read(child.stdout.fileno(), 65536)
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > limit_mib * 1024 * 1024:
                    raise ValueError("job log exceeds the review limit")
            if child.wait(timeout=max(0, deadline - time.monotonic())):
                raise ValueError("job log unavailable")
        finally:
            if child.poll() is None:
                child.kill()
    return bytes(data)


def step_output(log, marker):
    content = re.sub(rb"^\d{4}-\d\d-\d\dT[0-9:.]+Z ", b"", log, flags=re.MULTILINE)
    content = b"\n" + content.replace(b"\r\n", b"\n")
    section = b"\n" + marker + b"\n"
    if content.count(marker) != 1 or section not in content:
        raise ValueError("expected a unique CI step")
    header, end, output = content.partition(marker)[2].partition(b"\n##[endgroup]\n")
    if not end or b"\n##[group]" in header:
        raise ValueError("incomplete CI step header")
    # A step with no output can be followed immediately by another group.
    return re.split(rb"^##\[group\]", output, maxsplit=1, flags=re.MULTILINE)[0]


def verify_source_log(log, revision, digest):
    # Text later in the container build cannot supply a missing checksum.
    output = step_output(log, b'##[group]Run archive="$RUNNER_TEMP/framework.tar"')
    commit, _, rest = output.partition(b"\n")
    checksum, newline, _ = rest.partition(b"\n")
    if (not newline or commit != revision.encode("ascii")
            or not re.fullmatch(digest.encode("ascii") + rb"  /[^\r\n]+/framework\.tar", checksum)):
        raise ValueError("clean install source does not match the local Git archive")


def switch_record(lines):
    reports = [line for line in lines if line.startswith(b"opam-audit-")]
    if len(reports) != 1 or not re.fullmatch(
            rb"opam-audit-v1 [1-9][0-9]{0,5}(?: [a-f0-9]{64}){2} [a-f0-9]{40}", reports[0]):
        raise ValueError("missing or ambiguous OCaml advisory checks")
    _, count, installed, upstream, revision = reports[0].decode("ascii").split()
    if installed == upstream:
        raise ValueError("missing upstream binding projection")
    return dict(packages=int(count), installed_sha256=installed, upstream_sha256=upstream,
                advisory_revision=revision)


def verify_switch_log(log):
    marker = b"##[group]Run python3 -I scripts/ci/audit_switch.py"
    output = step_output(log, marker)
    return switch_record(output.splitlines())


def native_record(lines, platform, profile):
    records = [line for line in lines if line.startswith(b"native-images-")]
    prefix = f"native-images-v1 {platform} {profile}".encode()
    if len(records) != 1 or not re.fullmatch(prefix + rb"(?: [a-f0-9]{64}){5}", records[0]):
        raise ValueError("missing or ambiguous native image verification")
    names = ("bin/framework-demo", "native.cdx.json", "libcrypto", "libpq", "libargon2")
    return dict(zip(names, records[0].decode("ascii").split()[3:], strict=True))


def verify_native_log(log, platform):
    profiles = {}
    for profile in ("dev", "release"):
        marker = (f'##[group]Run opam exec -- python3 -IB scripts/ci/native_images.py {profile} '
                  '"$RUNNER_TEMP/framework-native.cdx.json"')
        profiles[profile] = native_record(step_output(log, marker.encode()).splitlines(), platform, profile)
    for key in ("native.cdx.json", "libcrypto", "libpq", "libargon2"):
        if profiles["dev"][key] != profiles["release"][key]:
            raise ValueError("native images changed between build profiles")
    return profiles


def verify_inventory_log(log, notices):
    marker = b'##[group]Run python3 -I scripts/ci/install_inventory.py summary "$RUNNER_TEMP/inventory"'
    return verify_inventory_lines(step_output(log, marker).splitlines(), notices)


def verify_inventory_lines(lines, notices):
    expected = ("starter-notices-v1 " + notices["DuneSprout-Apache-2.0.txt"] + " " +
                notices["DuneSprout.md"]).encode("ascii")
    if (len(lines) < 4 or not re.fullmatch(rb"linux-install-v3(?: [a-f0-9]{64}){6}", lines[0])
            or not lines[1].startswith(b"opam-audit-")
            or not lines[2].startswith(b"native-images-")
            or lines[3] != expected
            or any(line.startswith((b"linux-install-", b"starter-notices-")) for line in lines[4:])):
        raise ValueError("invalid Linux inventory digests")
    names = ("bin/dsprout", "bin/framework-demo", "bin/framework-new",
             "installed.json", "native.cdx.json", "opam.txt")
    inventory = dict(zip(names, lines[0].decode("ascii").split()[1:], strict=True))
    if inventory["bin/dsprout"] != inventory["bin/framework-new"]:
        raise ValueError("Linux CLI alias differs from dsprout")
    audit = switch_record(lines)
    if inventory["opam.txt"] != audit["installed_sha256"]:
        raise ValueError("Linux inventory differs from audited switch")
    images = native_record(lines, "linux", "installed")
    if any(images[key] != inventory[key] for key in ("bin/framework-demo", "native.cdx.json")):
        raise ValueError("Linux demo linkage differs from tested installation")
    return inventory, audit, images


def collect_installs(revision, digest, notices, first, repeat_run):
    def read(job):
        log = job_log(job["job_id"], 4)
        verify_source_log(log, revision, digest)
        return verify_inventory_log(log, notices)

    if repeat_run is None:
        return read(first), {}
    if repeat_run < 1 or repeat_run == first["run_id"]:
        raise ValueError("comparison requires two distinct clean install runs")
    repeat = verified_jobs(revision, "pull-request.yml", repeat_run)[INSTALL]
    if first["job_id"] == repeat["job_id"]:
        raise ValueError("comparison requires two distinct clean install jobs")
    primary = read(first)
    second = read(repeat)
    # The advisory database may advance between dispatches. Preserve both
    # revisions for review, while requiring identical package projections.
    changed = {key for left, right in zip(primary, second, strict=True)
               for key in left if key != "advisory_revision" and left[key] != right[key]}
    if changed:
        raise ValueError("clean Linux installations differ in " + ", ".join(sorted(changed)))
    return primary, {"linux_install_repeat": {**repeat, "advisory_revision": second[1]["advisory_revision"]}}


def candidate_file(revision, path):
    result = subprocess.run(
        ["git", "cat-file", "blob", revision + ":" + path],
        cwd=ROOT, capture_output=True, check=True, timeout=10,
        env=dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1"))
    return result.stdout


def postgres_pin(revision):
    version = json.loads(candidate_file(revision, "config/native-dependencies.json"))["postgresql"]["version"]
    if not re.fullmatch(r"[1-9][0-9]?\.(?:0|[1-9][0-9]{0,2})", version):
        raise ValueError("invalid PostgreSQL version in candidate")
    return version


def recovery_summary(line):
    def unique(pairs):
        result = dict(pairs)
        if len(pairs) != len(result):
            raise ValueError("duplicate recovery field")
        return result

    if len(line) > 4096:
        raise ValueError("oversized recovery summary")
    try:
        data = json.loads(line, object_pairs_hook=unique)
    except (ValueError, RecursionError):
        raise ValueError("invalid recovery summary") from None
    counts = {"fw_accounts": 2, "fw_owner_notes": 2, "fw_jobs": 2, "fw_native_items": 2,
              "fw_native_receipts": 1, "effects": 1, "framework_internal.framework_migrations": 4}
    expected = {"denied_session_replays": 3, "rejected_access_changes": 31,
                "denied_disabled_logins": 1, "rejected_account_changes": 9,
                "final_receipts": 2, "final_effects": 2}
    if not isinstance(data, dict) or set(data) != set(expected) | {
            "manifest", "restored_counts", "restore_and_replay_seconds"}:
        raise ValueError("incomplete or unexpected recovery fields")
    # The isolated cluster harness has a hard 180-second lifetime. This
    # rejects invalid measurements without defining a production objective.
    elapsed = data["restore_and_replay_seconds"]
    if (not isinstance(data["manifest"], str) or not re.fullmatch("[a-f0-9]{64}", data["manifest"])
            or type(elapsed) not in (float, int) or not 0 < elapsed < 180
            or data["restored_counts"] != counts
            or any(type(n) is not int for n in data["restored_counts"].values())
            or any(type(data[k]) is not int or data[k] != n for k, n in expected.items())):
        raise ValueError("unexpected recovery results")
    return data


def verify_recovery_log(log, postgres):
    cluster = f"postgres (PostgreSQL) {postgres} — isolated test cluster".encode()
    completed = b"Two accounts, one accepted edit, one recovered receipt and revoked session checks passed."
    physical = (b"Physical recovery rejected the stale backup and recovered one acknowledged edit, "
                b"receipt and logout from WAL.")
    reconciled = (b"Private submission reconciled one deferred rejection and one lost acknowledgement "
                  b"with one job, effect and receipt.")
    restarted = b"Worker restart after receipt commit settled one job in two attempts with one effect insert."
    edited = (b"Workflow edit retired the previous writer, verified a withheld form, denied unchanged POST "
              b"and one last safe revision with receipt.")
    records = {}
    for profile in ("dev", "release"):
        marker = f"##[group]Run opam exec -- python3 -B test/job_scaffold/check_private.py --profile {profile}"
        output = step_output(log, marker.encode())
        lines = output.strip().splitlines()
        installed = f"Installed {profile} scaffolder and generated application passed.".encode()
        if (len(lines) != 13 or lines[:2] != [cluster, cluster]
                or lines[3:] != [cluster, completed, cluster, physical, cluster, reconciled, restarted,
                                 cluster, edited, installed]):
            raise ValueError(f"missing or ambiguous Linux recovery evidence for {profile}")
        records[profile] = recovery_summary(lines[2])
        records[profile]["physical_recovery"] = dict(stale_backups_rejected=1, edits=1, receipts=1, logouts=1)
        records[profile]["private_submission"] = dict(deferred_rejections=1, lost_acknowledgements=1,
                                                      jobs=1, effects=1, receipts=1)
        records[profile]["worker_restart"] = dict(attempts=2, effect_inserts=1, settled_jobs=1)
        records[profile]["workflow_edit"] = dict(previous_writer_retired=True, withheld_forms=1,
                                                 denied_unchanged_posts=1, receipts=1)
    if records["dev"]["manifest"] != records["release"]["manifest"]:
        raise ValueError("different restored migration manifests")
    return records


def verify_admission_log(log):
    expected = [
        b"Controlled admission verified 14 peer helpers, peak 2, 3 reads and clean shutdown.",
        b"Controlled client verified cutover, revocation, handler counts and restart with a retained floor.",
        b"Controlled restore rejected stale state, denied 2 retired clients and served 1 recovery read.",
        b"Controlled client verified two pinned generations, refused other peers before HTTP and bounded a stalled handshake.",
    ]
    records = {}
    for profile in ("dev", "release"):
        marker = (f"##[group]Run opam exec -- dune build -j 1 --profile {profile} --force "
                  "@test/http_pq/qualification @test/http_pq/operator")
        output = step_output(log, marker.encode())
        observed = [line for line in output.splitlines() if line.startswith(b"Controlled ")]
        if observed != expected:
            raise ValueError(f"missing or ambiguous controlled client evidence for {profile}")
        records[profile] = dict(helpers=14, peak=2, reads=3,
                                restore=dict(stale_state_rejected=True, retired_clients_denied=2, recovery_reads=1))
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision", help="full Git commit ID")
    parser.add_argument("--framework-run", type=int, required=True)
    parser.add_argument("--install-run", type=int, required=True)
    parser.add_argument("--repeat-install-run", type=int, help="Compare a second clean dispatch on this commit")
    parser.add_argument("--privacy-run", type=int, required=True, help="Commit privacy run from a branch push")
    args = parser.parse_args()
    runs = {"ci.yml": args.framework_run, "pull-request.yml": args.install_run,
            "commit-email.yml": args.privacy_run}
    if not re.fullmatch("[0-9a-f]{40}", args.revision) or min(runs.values()) < 1:
        parser.error("expected a full commit ID and positive run IDs")
    checks = {}
    for workflow, run_id in runs.items():
        checks.update(verified_jobs(args.revision, workflow, run_id))
    digest = archive_hash(args.revision)
    postgres = postgres_pin(args.revision)
    notices = {name: hashlib.sha256(candidate_file(args.revision, path)).hexdigest()
               for name, path in (("DuneSprout-Apache-2.0.txt", "LICENSE"),
                                  ("DuneSprout.md", "bin/scaffold_licensing.md"))}
    (inventory, install_audit, installed_images), extra = collect_installs(
        args.revision, digest, notices, checks[INSTALL], args.repeat_install_run)
    native_images = {INSTALL: {"installed": installed_images}}
    audits = {INSTALL: install_audit}
    admission = {}
    for name in (LINUX, MAC):
        matrix_log = job_log(checks[name]["job_id"], 16)
        native_images[name] = verify_native_log(matrix_log, "linux" if name == LINUX else "darwin")
        audits[name] = verify_switch_log(matrix_log)
        admission[name] = verify_admission_log(matrix_log)
        if name == LINUX:
            recovery = verify_recovery_log(matrix_log, postgres)
    print(json.dumps({"schema_version": 1, "revision": args.revision, "repository": REPO,
                      "controlled_admission": admission,
                      "linux_recovery": recovery, "postgresql": postgres,
                      "native_image_sha256": native_images,
                      "linux_install_sha256": inventory, "opam_audits": audits,
                      "starter_notice_sha256": notices,
                      "source_tar_sha256": digest, "checks": checks, **extra}, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, KeyError, TypeError):
        sys.exit("Could not verify GitHub check metadata or local source archive")
    except ValueError as error:
        sys.exit(str(error))
