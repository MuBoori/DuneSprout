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
JOBS = {"ci.yml": (LINUX, MAC), "pull-request.yml": (INSTALL,)}
ADVISORIES = "Audit pinned OpenSSL and PostgreSQL sources"
MAC_LIBPQ = "Verify macOS PostgreSQL binding linkage"
STARTER = "Installed default starter and typed configuration on Linux"
ACCOUNT = (
    "Native account browser (dev)",
    "Native account browser (release)",
    "Installed account and HTTP consumers (dev)",
    "Installed account and HTTP consumers (release)",
)
RESTORE = (
    "Restore starter, reject stale sessions and verify private workflow recovery (dev)",
    "Restore starter, reject stale sessions and verify private workflow recovery (release)",
)
COMMON = (
    "Verify compiled discovery (dev)",
    "Verify compiled discovery (release)",
    "Inventory provisioned native files",
    "Audit the installed switch and the upstream binding version",
    "Verify installed mutual PQ HTTP transport and PostgreSQL quotas",
    "Verify controlled PQ client cutover (dev)",
    "Verify controlled PQ client cutover (release)",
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
    LINUX: (*COMMON, ADVISORIES, STARTER, *ACCOUNT, *RESTORE),
    MAC: (*COMMON, MAC_LIBPQ),
    INSTALL: (ADVISORIES, "Build and verify the tracked candidate in a fresh x86-64 container",
              "Record Linux installation digests"),
}
OPTIONAL_SKIPS = {
    LINUX: {"Native build prerequisites (macOS)", MAC_LIBPQ},
    MAC: {ADVISORIES, STARTER, *ACCOUNT, *RESTORE, "Native build prerequisites (Linux)"},
    INSTALL: set(),
}


def passed(item):
    return item["status"] == "completed" and item["conclusion"] == "success"


def verify(revision, workflow, run_id, run, page):
    # The PR event checks out a synthetic merge even when the run reports
    # the PR head. Only accept an explicit dispatch for the clean install.
    events = {"workflow_dispatch", "push"} if workflow == "ci.yml" else {"workflow_dispatch"}
    if (run["id"] != run_id or run["head_sha"] != revision or run["event"] not in events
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


def archive_hash(revision):
    env = dict(os.environ, GIT_NO_REPLACE_OBJECTS="1", GIT_NO_LAZY_FETCH="1")
    with subprocess.Popen(["git", "archive", "--format=tar", revision], cwd=ROOT,
                          stdout=subprocess.PIPE, env=env) as archive:
        digest = hashlib.file_digest(archive.stdout, "sha256").hexdigest()
        if archive.wait():
            raise ValueError("cannot archive the requested commit")
    return digest


def install_log(job_id):
    # Read only from the verified job. Never write the raw log to disk or
    # propagate its contents into the evidence JSON or an error message.
    if type(job_id) is not int or job_id <= 0:
        raise ValueError("invalid clean install job ID")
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
                    raise ValueError("clean install log timed out")
                chunk = os.read(child.stdout.fileno(), 65536)
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > 4 * 1024 * 1024:
                    raise ValueError("clean install log exceeds the review limit")
            if child.wait(timeout=max(0, deadline - time.monotonic())):
                raise ValueError("clean install log unavailable")
        finally:
            if child.poll() is None:
                child.kill()
    return bytes(data)


def step_output(log, marker):
    content = re.sub(rb"^\d{4}-\d\d-\d\dT[0-9:.]+Z ", b"", log, flags=re.MULTILINE)
    content = b"\n" + content.replace(b"\r\n", b"\n")
    section = b"\n" + marker + b"\n"
    if content.count(marker) != 1 or section not in content:
        raise ValueError("expected a unique clean installation step")
    _, end, output = content.partition(marker)[2].partition(b"\n##[endgroup]\n")
    if not end:
        raise ValueError("incomplete installation step header")
    return output


def verify_source_log(log, revision, digest):
    # Text later in the container build cannot supply a missing checksum.
    output = step_output(log, b'##[group]Run archive="$RUNNER_TEMP/framework.tar"')
    commit, _, rest = output.partition(b"\n")
    checksum, newline, _ = rest.partition(b"\n")
    if (not newline or commit != revision.encode("ascii")
            or not re.fullmatch(digest.encode("ascii") + rb"  /[^\r\n]+/framework\.tar", checksum)):
        raise ValueError("clean install source does not match the local Git archive")


def verify_inventory_log(log):
    marker = b'##[group]Run python3 -I scripts/ci/install_inventory.py summary "$RUNNER_TEMP/inventory"'
    record = step_output(log, marker).partition(b"\n")[0]
    if not re.fullmatch(rb"linux-install-v1(?: [a-f0-9]{64}){6}", record):
        raise ValueError("invalid Linux inventory digests")
    names = ("bin/dsprout", "bin/framework-demo", "bin/framework-new",
             "installed.json", "native.cdx.json", "opam.txt")
    return dict(zip(names, record.decode("ascii").split()[1:], strict=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision", help="full Git commit ID")
    parser.add_argument("--framework-run", type=int, required=True)
    parser.add_argument("--install-run", type=int, required=True)
    args = parser.parse_args()
    if not re.fullmatch("[0-9a-f]{40}", args.revision) or min(args.framework_run, args.install_run) < 1:
        parser.error("expected a full commit ID and positive run IDs")
    checks = {}
    for workflow, run_id in (("ci.yml", args.framework_run), ("pull-request.yml", args.install_run)):
        run = api(str(run_id))
        jobs = api(f"{run_id}/jobs?filter=latest&per_page=100")
        checks.update(verify(args.revision, workflow, run_id, run, jobs))
    digest = archive_hash(args.revision)
    log = install_log(checks[INSTALL]["job_id"])
    verify_source_log(log, args.revision, digest)
    print(json.dumps({"schema_version": 1, "revision": args.revision, "repository": REPO,
                      "linux_install_sha256": verify_inventory_log(log),
                      "source_tar_sha256": digest, "checks": checks}, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, KeyError, TypeError):
        sys.exit("Could not verify GitHub check metadata or local source archive")
    except ValueError as error:
        sys.exit(str(error))
