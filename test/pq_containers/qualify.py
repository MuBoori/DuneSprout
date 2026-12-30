"""The opt-in container-hosts alias: preflight, isolation, P0-P6 and R1-R10, in that order.

Run as `dune build @test/pq_containers/container_hosts --force` through the pinned switch; the
dune profile selects the stage (it arrives as FW_QUALIFY_PROFILE from the directory's env stanza). The hosts are Linux containers on one internal bridge inside
one colima VM, sharing its kernel, engine and disk; they are not independent machines.

Each step is the reviewed script run from the checkout dune was started in (DUNE_SOURCEROOT,
which must be the git top level and hold this file byte for byte), so the stage binding
compares the real working tree with HEAD. A step's last stdout line decides its outcome; any
other last line, exit status or row file is a failure.

The result is written to container-hosts-result.json in the working directory (the build
directory under dune) and validated against
docs/pq-postgres-container-hosts-result-v1.schema.json. The last stdout line is exactly one of
(Amendment 11, with Amendment 4's ` residual=<names>` suffix when the engine carries one):

  PASS container-hosts <n>/<n>                        every row full; exit 0
  PARTIAL container-hosts <full>/<n> partial=<rows>   every row ran, some partial; exit 0, or 1
                                                      with FRAMEWORK_CONTAINER_HOSTS=required
  SKIPPED container-hosts: <reason>                   exit 0, or 1 with ...=required
  FAILED container-hosts: <reason>                    exit 1 in every mode

Evidence records may cite only PASS lines; a PARTIAL run is recorded as partial (Amendment 11a:
the residual suffix stays on the PARTIAL line, and a PARTIAL run exits 0 by default).

The final line is the last line on standard output. The steps' standard error is not captured, so
under dune a step's stderr (for example preflight's `residual: ...` statement) can be printed after
it in the combined output; a wrapper reads standard output only.

Robustness (Task 7 review m-2, m-3): any earlier result file is removed before the run; an
unexpected error ends `FAILED container-hosts: internal_error` (the result is then written if it
can be validated, otherwise no result file remains); the result is written to a temporary file and
renamed into place. Each step has a generous wall-clock bound (STEP_TIMEOUTS, well above the
longest live run); past it the step is interrupted with SIGINT, so its own cleanup of labelled
containers runs, then killed after a grace, and the run ends `FAILED container-hosts: <step>_timeout`.
"""
import argparse
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import engine as engine_module  # noqa: E402

TOOL = "container-hosts"
RESULT_NAME = "container-hosts-result.json"
SCHEMA = "docs/pq-postgres-container-hosts-result-v1.schema.json"
HOSTS = "containers in one colima Linux VM, not independent machines"
# Task 1's isolation image: the cached postgres:16, by exact ID.
ISOLATION_IMAGE = "sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a"
ISOLATION_MAJOR = 16
P_ROWS = tuple(f"P{n}" for n in range(7))
R_ROWS = tuple(f"R{n}" for n in range(1, 11))
ROWS = P_ROWS + R_ROWS
STEPS = ("preflight", "isolation", "postgres04", "postgres02")
STEP_ROWS = {"postgres04": P_ROWS, "postgres02": R_ROWS}
# Wall-clock bounds per step, in seconds (review m-3): generous, several times the longest live run
# (Task 7: the whole alias took well under an hour per profile); a step past its bound fails.
STEP_TIMEOUTS = {"preflight": 1800, "isolation": 900, "postgres04": 7200, "postgres02": 5400}
# After the interrupt, the step has this long to clean up before it is killed.
STEP_GRACE = 180
_RESIDUAL = r"(?: residual=(?P<residual>[a-z0-9-]+(?:,[a-z0-9-]+)*))?"
_REASON = r"[A-Za-z0-9_.:+-]{1,200}"
SKIPPED = re.compile(rf"SKIPPED container-hosts: (?P<reason>{_REASON})")
FAILED = re.compile(rf"FAILED container-hosts: (?P<reason>{_REASON})")


def _row_list(rows):
    one = f"(?:{'|'.join(rows)})"
    return rf"(?P<partial>{one}(?:,{one})*)"


PASSED = {
    "preflight": re.compile(rf"READY{_RESIDUAL}"),
    "isolation": re.compile(rf"PASS private-docker-isolation postgres {ISOLATION_MAJOR}\.[0-9.]+(?: \([^()]*\))?"
                            rf"{_RESIDUAL}"),
    "postgres04": re.compile(rf"(?P<kind>PASS|PARTIAL) postgres04-container-hosts (?P<profile>dev|release) "
                             rf"(?P<full>[0-7])/7 full(?: partial={_row_list(P_ROWS)})?{_RESIDUAL}"),
    "postgres02": re.compile(rf"PASS postgres02-container-hosts (?P<profile>dev|release) 10/10{_RESIDUAL}"),
}


class StepTimeout(Exception):
    """A step ran past its wall-clock bound and was stopped."""


class Failure(Exception):
    def __init__(self, reason, detail=""):
        super().__init__(reason)
        self.reason, self.detail = reason, detail


def source_root(environ):
    """The checkout dune was started in: DUNE_SOURCEROOT, else this file's checkout. It must be the
    git top level and hold this file unchanged, so the steps and the stage binding see that tree."""
    root = Path(environ.get("DUNE_SOURCEROOT") or HERE.parents[1]).resolve()
    env = {key: value for key, value in environ.items() if not key.startswith("GIT_")}
    found = subprocess.run(["git", "-C", str(root), "rev-parse", "--show-toplevel", "HEAD"], capture_output=True,
                           text=True, timeout=30, env=env)
    lines = found.stdout.split()
    if found.returncode or len(lines) != 2 or Path(lines[0]).resolve() != root:
        raise Failure("source_root_unknown", "the source root is not a git top level")
    if not re.fullmatch(r"[0-9a-f]{40}", lines[1]):
        raise Failure("source_root_unknown", "HEAD is not a commit")
    mine = Path(__file__).resolve()
    theirs = root / "test/pq_containers/qualify.py"
    if mine != theirs.resolve() and (not theirs.is_file() or theirs.read_bytes() != mine.read_bytes()):
        raise Failure("source_root_mismatch", "the checkout's qualify.py differs from the one running")
    return root, lines[1]


def pins(root, profile):
    artifacts = json.loads((root / "test/pq_containers/artifacts.json").read_text())
    if "native" not in artifacts or profile not in artifacts.get("stages", {}):
        raise Failure("artifact_pins_missing", "record the native and stage builds before qualification")
    native, stage = artifacts["native"], artifacts["stages"][profile]
    items = [{"name": "native", "volume": native["volume"], "manifest": native["manifest"],
              "sha256": native["sha256"], "sealed": True}, stage]
    return artifacts["build_image"]["id"], items


def step_argv(step, root, profile, image, artifacts_file, result_file, context):
    scripts = root / "test/pq_containers"
    extra = ["--context", context] if context else []
    if step == "preflight":
        return [scripts / "preflight.py", "--image", image, "--artifacts", artifacts_file, "--root", root, *extra]
    if step == "isolation":
        return [root / "test/pq_postgres/check_private_docker_socket.py", "--image", ISOLATION_IMAGE,
                "--expect-major", ISOLATION_MAJOR, *extra]
    script = "hosts_postgres04.py" if step == "postgres04" else "hosts_postgres02.py"
    return [scripts / script, "--profile", profile, "--result", result_file, *extra]


def run_step(argv, environ, out, timeout=None, grace=STEP_GRACE):
    """Run one step with python3 -B, copying its stdout to `out` as it arrives. Returns (exit, last line).

    Past `timeout` seconds the step gets SIGINT (Python runs its cleanup), and SIGKILL `grace` seconds
    later; reading stops then even if a grandchild still holds the pipe. Either way StepTimeout is
    raised. The step stays in this process group, so an interrupt of the whole run still reaches it."""
    child = subprocess.Popen([sys.executable, "-B", *map(str, argv)], stdout=subprocess.PIPE, env=environ)
    fd = child.stdout.fileno()
    deadline = None if timeout is None else time.monotonic() + timeout
    interrupted, signalled, buffer, last, status = False, False, b"", "", None

    def emit(raw):
        nonlocal last
        line = raw.decode(errors="replace")
        out.write(line if line.endswith("\n") else line + "\n")
        out.flush()
        if line.strip():
            last = line.rstrip("\n")

    try:
        while True:
            wait = None if deadline is None else deadline - time.monotonic()
            if wait is not None and wait <= 0:
                if interrupted:
                    break  # the grace is over: stop reading, even if a grandchild holds the pipe
                interrupted = signalled = True
                if child.poll() is None:
                    child.send_signal(signal.SIGINT)
                deadline = time.monotonic() + grace
                continue
            if not select.select([fd], [], [], wait)[0]:
                continue
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                emit(line + b"\n")
        if buffer:
            emit(buffer)
        if not interrupted:
            try:
                status = child.wait(timeout=None if deadline is None else max(0.0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                interrupted = True  # the output closed but the step did not end in time
    finally:
        if child.poll() is None:
            if not signalled:
                child.send_signal(signal.SIGINT)
                try:
                    child.wait(timeout=grace)
                except subprocess.TimeoutExpired:
                    pass
            if child.poll() is None:
                child.kill()
            child.wait()
        child.stdout.close()
    if interrupted:
        raise StepTimeout(f"the step ran past its bound of {timeout} s")
    return status, last


def classify(step, status, last, required, profile, rows_file=None):
    """A step's outcome from its exit status and last line: (outcome, reason, residuals, rows).
    outcome is ready/pass/partial for a step that passed, skipped or failed."""
    skipped, failed = SKIPPED.fullmatch(last), FAILED.fullmatch(last)
    if skipped:
        if status != (1 if required else 0):
            raise Failure(f"{step}_exit_mismatch", f"a skip exited {status}")
        return "skipped", skipped["reason"], (), {}
    if failed:
        if status != 1:
            raise Failure(f"{step}_exit_mismatch", f"a failure exited {status}")
        return "failed", failed["reason"], (), {}
    passed = PASSED[step].fullmatch(last)
    if not passed:
        raise Failure(f"{step}_failed", "the step ended without a closed last line")
    residuals = tuple(passed["residual"].split(",")) if passed["residual"] else ()
    if step in ("preflight", "isolation"):
        if status != 0:
            raise Failure(f"{step}_exit_mismatch", f"a passing step exited {status}")
        return ("ready" if step == "preflight" else "pass"), None, residuals, {}
    if passed["profile"] != profile:
        raise Failure(f"{step}_failed", "the step ran another profile")
    rows = step_rows(step, rows_file, residuals)
    partial = [row for row in STEP_ROWS[step] if rows[row]["outcome"] == "partial"]
    full = [row for row in STEP_ROWS[step] if rows[row]["outcome"] == "pass"]
    if len(full) + len(partial) != len(STEP_ROWS[step]):
        raise Failure(f"{step}_failed", "a row did not run")
    if step == "postgres04":
        stated = passed["partial"].split(",") if passed["partial"] else []
        if (passed["kind"] == "PASS") != (not partial) or stated != partial or int(passed["full"]) != len(full):
            raise Failure(f"{step}_failed", "the last line and the row file disagree")
    elif partial:
        raise Failure(f"{step}_failed", "postgres-02 reported a partial row")
    expected = 1 if required and partial else 0
    if status != expected:
        raise Failure(f"{step}_exit_mismatch", f"exit {status}, expected {expected}")
    return ("partial" if partial else "pass"), None, residuals, rows


def step_rows(step, rows_file, residuals):
    try:
        data = json.loads(Path(rows_file).read_text())
    except (OSError, ValueError, TypeError):
        raise Failure(f"{step}_failed", "the step wrote no row file") from None
    rows = data.get("rows") if isinstance(data, dict) else None
    if (not isinstance(rows, dict) or list(rows) != list(STEP_ROWS[step])
            or data.get("residuals") != list(residuals)):
        raise Failure(f"{step}_failed", "the row file does not match the step")
    for row, entry in rows.items():
        if not (isinstance(entry, dict) and set(entry) == {"outcome", "reason"}
                and ((entry["outcome"] == "pass" and entry["reason"] is None)
                     or (entry["outcome"] == "partial" and isinstance(entry["reason"], str) and entry["reason"])
                     or (entry["outcome"] == "not_run" and entry["reason"] is None))):
            raise Failure(f"{step}_failed", f"row {row} has no closed outcome")
    return rows


def final_line(outcome, reason=None, rows=None, residuals=()):
    suffix = f" residual={','.join(residuals)}" if residuals and outcome in ("pass", "partial") else ""
    if outcome == "pass":
        return f"PASS {TOOL} {len(ROWS)}/{len(ROWS)}{suffix}"
    if outcome == "partial":
        partial = [row for row in ROWS if rows[row]["outcome"] == "partial"]
        full = sum(1 for row in ROWS if rows[row]["outcome"] == "pass")
        return f"PARTIAL {TOOL} {full}/{len(ROWS)} partial={','.join(partial)}{suffix}"
    if outcome == "skipped":
        return f"SKIPPED {TOOL}: {reason}"
    return f"FAILED {TOOL}: {reason}"


def exit_status(outcome, required):
    if outcome == "pass":
        return 0
    if outcome in ("partial", "skipped"):
        return 1 if required else 0
    return 1


def blank_result(profile):
    """A result in which nothing has run yet."""
    return {"schema_version": 1, "hosts": HOSTS, "profile": profile, "mode": "default", "revision": None,
            "image_id": None, "isolation_image_id": ISOLATION_IMAGE, "artifacts": [], "residuals": [],
            "steps": [{"step": step, "outcome": "not_run", "last_line": None} for step in STEPS],
            "rows": {row: {"outcome": "not_run", "reason": None} for row in ROWS},
            "outcome": "failed", "reason": None}


def orchestrate(profile, environ, out, context=None, runner=run_step, root_finder=source_root):
    """Run the steps in order and return the result document (not yet validated or written)."""
    result = blank_result(profile)
    try:
        required = engine_module.mode(environ) == "required"
    except engine_module.Refused as refused:
        result["reason"] = refused.reason
        return result
    result["mode"] = "required" if required else "default"
    if profile is None:
        return result
    try:
        root, revision = root_finder(environ)
        result["revision"] = revision
        image, items = pins(root, profile)
        result["image_id"] = image
        result["artifacts"] = [{"name": item["name"], "volume": item["volume"], "sha256": item["sha256"]}
                               for item in items]
        with tempfile.TemporaryDirectory(prefix="fw-qualify-") as work:
            artifacts_file = Path(work) / "artifacts.json"
            artifacts_file.write_text(json.dumps(items))
            residuals = None
            for entry in result["steps"]:
                step = entry["step"]
                rows_file = Path(work) / f"{step}-rows.json"
                print(f"step {step}", file=out, flush=True)
                try:
                    status, last = runner(step_argv(step, root, profile, image, artifacts_file, rows_file, context),
                                          environ, out, timeout=STEP_TIMEOUTS[step])
                except StepTimeout as timeout:
                    entry["outcome"] = "failed"
                    raise Failure(f"{step}_timeout", str(timeout)) from None
                entry["last_line"] = last
                outcome, reason, found, rows = classify(step, status, last, required, profile, rows_file)
                entry["outcome"] = outcome
                if outcome in ("skipped", "failed"):
                    result["outcome"], result["reason"] = outcome, reason
                    return result
                if residuals is None:
                    residuals = found
                elif found != residuals:
                    raise Failure(f"{step}_failed", "the step's residuals differ from preflight's")
                result["rows"].update(rows)
            result["residuals"] = list(residuals)
    except Failure as failure:
        if failure.detail:
            print(f"failure: {failure.detail}", file=sys.stderr)
        result["outcome"], result["reason"] = "failed", failure.reason
        return result
    partial = any(result["rows"][row]["outcome"] == "partial" for row in ROWS)
    result["outcome"] = "partial" if partial else "pass"
    return result


def write_result(path, result):
    """Write the result to a temporary file beside `path` and rename it into place (review m-2)."""
    path = Path(path)
    handle, temporary = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(handle, "w") as stream:
            stream.write(json.dumps(result, indent=1) + "\n")
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def finish(result, schema_path, out, result_path):
    """Validate the result, write it, print the last line and return the exit status."""
    sys.path.insert(0, str(schema_path.parents[1] / "test"))
    from discovery_schema import DiscoverySchema
    line = final_line(result["outcome"], result["reason"], result["rows"], result["residuals"])
    result["last_line"] = line
    result["exit_status"] = exit_status(result["outcome"], result["mode"] == "required")
    if not DiscoverySchema(json.loads(schema_path.read_text())).accepts(result):
        result.update(outcome="failed", reason="result_invalid", exit_status=1,
                      last_line=final_line("failed", "result_invalid"))
        write_result(result_path, result)
        print(result["last_line"], file=out, flush=True)
        return 1
    write_result(result_path, result)
    for row in ROWS:
        if result["rows"][row]["outcome"] == "partial":
            print(f"partial {row}: {result['rows'][row]['reason']}", file=out)
    print(f"result: {result_path.name} (schema_version 1, {result['outcome']})", file=out)
    print(line, file=out, flush=True)
    return result["exit_status"]


def crashed(error, environ, profile, schema, result_path):
    """An unexpected error (review m-2): FAILED internal_error, with a result file only if one can be
    validated and written; never an earlier result."""
    print(f"failure: internal error ({type(error).__name__})", file=sys.stderr)
    result_path.unlink(missing_ok=True)
    try:
        result = blank_result(profile)
        try:
            result["mode"] = "required" if engine_module.mode(environ) == "required" else "default"
        except engine_module.Refused:
            pass
        result.update(outcome="failed", reason="internal_error")
        return finish(result, schema, sys.stdout, result_path)
    except Exception:  # noqa: BLE001 - the last resort: the closed line, no file
        result_path.unlink(missing_ok=True)
        print(final_line("failed", "internal_error"), flush=True)
        return 1


def unknown_profile(environ):
    """The result of a run whose profile is not dev or release: nothing runs."""
    result = orchestrate(None, environ, None, runner=None, root_finder=None)
    result.update(outcome="failed", reason="profile_unknown")
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    profile = parser.add_mutually_exclusive_group(required=True)
    profile.add_argument("--profile", choices=("dev", "release"))
    profile.add_argument("--profile-from-env", action="store_true",
                         help="read the dune profile from FW_QUALIFY_PROFILE (set by the env stanza)")
    parser.add_argument("--context")
    parser.add_argument("--result", type=Path, default=Path(RESULT_NAME))
    args = parser.parse_args(argv)
    environ = dict(os.environ)
    chosen = args.profile or environ.get("FW_QUALIFY_PROFILE")
    schema = HERE.parents[1] / SCHEMA
    # No earlier result survives this run, whatever happens next (review m-2).
    args.result.unlink(missing_ok=True)
    try:
        if chosen in ("dev", "release"):
            result = orchestrate(chosen, environ, sys.stdout, context=args.context)
        else:
            result = unknown_profile(environ)
        return finish(result, schema, sys.stdout, args.result)
    except Exception as error:  # noqa: BLE001 - every other error is a closed FAILED line
        return crashed(error, environ, chosen if chosen in ("dev", "release") else None, schema, args.result)


if __name__ == "__main__":
    sys.exit(main())
