"""Offline checks for the container-hosts alias driver (qualify.py). No container engine is contacted.

End to end, qualify.py runs against the fake engine of test_engine.py: every skip the engine can
produce before the stage check exits 0 by default and 1 under FRAMEWORK_CONTAINER_HOSTS=required,
including a context name that does not exist; a non-local context, a digest mismatch, a mismatched
image and an invalid mode exit 1 in both modes. In process, a stub runner stands for the steps:
the fixed order, every closed skip code, PASS, PARTIAL (Amendment 11), and each way a step's last
line, exit status or row file can disagree. Every result is checked against the published schema.

qualify.py refuses a source root that is not a git top level, so the end-to-end cases run against
a throwaway git checkout built here from the files the steps read (FIXTURE). runtest therefore
passes on a source tree that is not a git checkout (a `git archive` copy or a release tarball);
only alias_wiring reads the real tree, and it needs no git.
"""
import contextlib
import json
import os
from pathlib import Path
import io
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "test"))
import engine  # noqa: E402
import qualify  # noqa: E402
import hosts_postgres04 as p04  # noqa: E402
from test_engine import World  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

SCHEMA_PATH = ROOT / qualify.SCHEMA
SCHEMA = DiscoverySchema(json.loads(SCHEMA_PATH.read_text()))
# The real source tree, read only by alias_wiring (no git needed).
TREE = Path(os.environ.get("DUNE_SOURCEROOT") or ROOT).resolve()
PINS = json.loads((HERE / "artifacts.json").read_text())
BUILD_IMAGE = PINS["build_image"]["id"]
# The fake engine should exercise seal checks even before live volumes exist.
NATIVE = {"volume": "fw-pq-native-" + "1" * 16, "manifest": "framework-tree.sha256", "sha256": "11" * 32}
FAILURES = []


def check(condition, description):
    print(("ok   " if condition else "FAIL ") + description)
    if not condition:
        FAILURES.append(description)


def git(repo, *argv):
    env = {"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": str(repo), "LC_ALL": "C",
           "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    return subprocess.run(["git", "-C", str(repo), "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                           *argv], env=env, capture_output=True, text=True, check=True, timeout=60).stdout.strip()


# The files the steps read under the source root, copied from this rule's dependencies.
FIXTURE_FILES = (("test/pq_containers", ("*.py", "*.json", "dune")), ("test/pq_postgres", ("*.py",)),
                 ("test/pq_sql_server", ("*.py",)), ("test", ("discovery_schema.py",)), ("docs", (qualify.SCHEMA.split("/")[-1],)))


def make_fixture():
    """A throwaway git checkout holding the steps' files byte for byte (qualify.py included), so the
    source-root check sees a git top level whatever the enclosing tree is."""
    holder = Path(tempfile.mkdtemp(prefix="fw-qualify-src-")).resolve()
    repo = holder / "src"
    for directory, patterns in FIXTURE_FILES:
        (repo / directory).mkdir(parents=True, exist_ok=True)
        for pattern in patterns:
            for path in sorted((ROOT / directory).glob(pattern)):
                if path.is_file():
                    (repo / directory / path.name).write_bytes(path.read_bytes())
    stages = {
        profile: {"name": f"stage-{profile}", "volume": "fw-pq-stage-" + "a" * 12 + "-" + profile,
                  "manifest": NATIVE["manifest"], "sha256": "33" * 32, "sealed": True}
        for profile in ("dev", "release")
    }
    artifact_file = repo / "test/pq_containers/artifacts.json"
    artifact_file.write_text(json.dumps(dict(PINS, native=NATIVE, stages=stages)))
    git(repo, "init", "-q")
    git(repo, "add", "-A", "-f")
    git(repo, "commit", "-q", "-m", "fixture")
    return holder, repo


FIXTURE_HOLDER, SOURCE = make_fixture()


# ---------------------------------------------------------------------------------------------
# End to end with the fake engine.

def fake_world(**scenario):
    base = {"images": {BUILD_IMAGE: {"Id": BUILD_IMAGE, "Os": "linux", "Architecture": "arm64"}}}
    base.update(scenario)
    world = World(**base)
    # Source verification needs Git even when the fake Docker CLI is absent.
    (world.bin / "git").symlink_to(Path(shutil.which("git")).absolute())
    return world


def run_qualify(world, *argv, **extra):
    result = Path(world.root) / "result.json"
    env = world.env(DUNE_SOURCEROOT=str(SOURCE), **extra)
    done = subprocess.run([sys.executable, "-B", str(HERE / "qualify.py"), "--profile", "dev",
                           "--result", str(result), *argv], env=env, text=True, capture_output=True, timeout=180)
    lines = done.stdout.strip().splitlines()
    document = json.loads(result.read_text()) if result.exists() else None
    return done.returncode, (lines[-1] if lines else ""), document, done


def expect_end_to_end(description, outcome, code, world_factory, argv=(), **extra):
    """Both modes; the world is rebuilt for each so neither run sees the other's changes."""
    prefix = "SKIPPED" if outcome == "skipped" else "FAILED"
    for mode in ("default", "required"):
        world = world_factory()
        try:
            env = dict(extra, **({"FRAMEWORK_CONTAINER_HOSTS": "required"} if mode == "required" else {}))
            status, last, document, done = run_qualify(world, *argv, **env)
            want = 1 if outcome == "failed" or mode == "required" else 0
            check(status == want and last == f"{prefix} container-hosts: {code}",
                  f"{description} [{mode}]: exit {want} with {prefix} {code} ({status}, {last!r}, "
                  f"{done.stderr.strip()[-300:]!r})")
            check(document is not None and SCHEMA.accepts(document) and document["outcome"] == outcome
                  and document["reason"] == code and document["last_line"] == last
                  and document["exit_status"] == status,
                  f"{description} [{mode}]: the result file is schema-valid and says {outcome}")
            if document:
                steps = [entry["outcome"] for entry in document["steps"]]
                check(steps[1:] == ["not_run"] * 3 and all(row["outcome"] == "not_run"
                                                           for row in document["rows"].values()),
                      f"{description} [{mode}]: no later step and no row ran ({steps})")
            check(not any(started(call["argv"]) for call in world.calls()),
                  f"{description} [{mode}]: no fixture container or network was started")
        finally:
            world.close()


def started(argv):
    """A call that would create a fixture object: anything but an offline artifact check."""
    offline = "run" in argv and argv[argv.index("run") + 1:argv.index("run") + 3] == ["--rm", "--pull"] \
        and "--network" in argv and argv[argv.index("--network") + 1] == "none"
    return ("create" in argv or "run" in argv) and not offline


def end_to_end():
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp) / "test/pq_containers"
        directory.mkdir(parents=True)
        (directory / "artifacts.json").write_text("{}")
        try:
            qualify.pins(Path(temp), "dev")
        except qualify.Failure as error:
            check(error.reason == "artifact_pins_missing", "unrecorded native build fails closed")
        else:
            check(False, "unrecorded native build accepted")
    def without_cli():
        world = fake_world()
        world.bin.joinpath("docker").unlink()
        return world

    def without_socket():
        world = fake_world()
        world.sock.unlink()
        return world

    expect_end_to_end("no docker CLI", "skipped", "engine_cli_absent", without_cli)
    # Amendment 11: "no engine reachable" through a context name that does not exist.
    expect_end_to_end("non-existent context name (FRAMEWORK_CONTAINER_CONTEXT)", "skipped", "context_absent",
                      fake_world, FRAMEWORK_CONTAINER_CONTEXT="fw-no-such-context")
    expect_end_to_end("non-existent context name (--context)", "skipped", "context_absent", fake_world,
                      argv=("--context", "fw-no-such-context"))
    expect_end_to_end("socket missing", "skipped", "engine_unreachable", without_socket)
    expect_end_to_end("daemon not answering", "skipped", "engine_unreachable",
                      lambda: fake_world(server_version=None))
    expect_end_to_end("engine 27", "skipped", "engine_too_old", lambda: fake_world(server_version="27.5.1"))
    expect_end_to_end("build image absent", "skipped", f"image_absent:{BUILD_IMAGE}", lambda: fake_world(images={}))
    expect_end_to_end("native volume absent", "skipped", "artifacts_absent:native", lambda: fake_world(volumes=[]))

    def non_local():
        world = fake_world()
        world.scenario.write_text(world.scenario.read_text().replace(f'"unix://{world.sock}"',
                                                                     '"tcp://127.0.0.1:2375"'))
        return world
    expect_end_to_end("tcp:// context", "failed", "context_not_local_unix", non_local)
    expect_end_to_end("native digest mismatch", "failed", "artifact_digest_mismatch:native",
                      lambda: fake_world(volumes=[{"Name": NATIVE["volume"], "Labels": {}}],
                                         artifact_sha256={NATIVE["volume"]: "22" * 32}))
    expect_end_to_end("build image ID mismatch", "failed", f"image_id_mismatch:{BUILD_IMAGE}",
                      lambda: fake_world(images={BUILD_IMAGE: {"Id": "sha256:" + "cd" * 32, "Os": "linux",
                                                               "Architecture": "arm64"}}))
    for value in (None, "other", "", "unknown"):
        world = fake_world()
        try:
            result = Path(world.root) / "result.json"
            env = world.env(DUNE_SOURCEROOT=str(SOURCE), **({"FW_QUALIFY_PROFILE": value} if value is not None else {}))
            done = subprocess.run([sys.executable, "-B", str(HERE / "qualify.py"), "--profile-from-env", "--result",
                                   str(result)], env=env, text=True, capture_output=True, timeout=60)
            document = json.loads(result.read_text())
            check(done.returncode == 1 and done.stdout.strip().splitlines()[-1] == "FAILED container-hosts: profile_unknown"
                  and SCHEMA.accepts(document) and document["profile"] is None and world.calls() == [],
                  f"FW_QUALIFY_PROFILE={value} fails before any step")
        finally:
            world.close()
    world = fake_world()
    try:
        result = Path(world.root) / "result.json"
        env = world.env(DUNE_SOURCEROOT=str(SOURCE), FW_QUALIFY_PROFILE="release", FRAMEWORK_CONTAINER_CONTEXT="fw-x")
        done = subprocess.run([sys.executable, "-B", str(HERE / "qualify.py"), "--profile-from-env", "--result",
                               str(result)], env=env, text=True, capture_output=True, timeout=60)
        document = json.loads(result.read_text())
        check(document["profile"] == "release" and document["artifacts"][1]["name"] == "stage-release"
              and done.stdout.strip().splitlines()[-1] == "SKIPPED container-hosts: context_absent",
              "FW_QUALIFY_PROFILE=release selects the release stage")
    finally:
        world.close()
    world = fake_world()
    try:
        status, last, document, _ = run_qualify(world, FRAMEWORK_CONTAINER_HOSTS="requried")
        check(status == 1 and last == "FAILED container-hosts: invalid_mode" and SCHEMA.accepts(document)
              and document["steps"][0]["outcome"] == "not_run" and world.calls() == [],
              f"an invalid mode fails before any step ({status}, {last!r})")
    finally:
        world.close()


# ---------------------------------------------------------------------------------------------
# In process, with a stub runner.

P04_PARTIAL = "PARTIAL postgres04-container-hosts dev 5/7 full partial=P1,P5 residual=noowners-socket"
LAST = {"preflight": "READY residual=noowners-socket",
        "isolation": "PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket",
        "postgres04": P04_PARTIAL,
        "postgres02": "PASS postgres02-container-hosts dev 10/10 residual=noowners-socket"}


def step_of(argv):
    name = Path(str(argv[0])).name
    return {"preflight.py": "preflight", "check_private_docker_socket.py": "isolation",
            "hosts_postgres04.py": "postgres04", "hosts_postgres02.py": "postgres02"}[name]


def rows_for(step, partial=("P1", "P5")):
    if step == "postgres04":
        return p04.row_results(list(p04.ROWS)) if partial else {row: {"outcome": "pass", "reason": None}
                                                                for row in p04.ROWS}
    return {row: {"outcome": "pass", "reason": None} for row in qualify.R_ROWS}


class Stub:
    """Answers each step with a last line and exit status, and writes the row file a live step writes."""

    def __init__(self, required=False, last=None, status=None, rows=None, residuals=("noowners-socket",)):
        self.required, self.calls, self.argvs, self.timeouts = required, [], [], []
        self.last = dict(LAST, **(last or {}))
        self.status = status or {}
        self.rows = rows or {}
        self.residuals = residuals

    def __call__(self, argv, environ, out, timeout=None):
        step = step_of(argv)
        self.calls.append(step)
        self.timeouts.append(timeout)
        argv = list(map(str, argv))
        self.argvs.append(argv)
        if "--result" in argv and self.rows.get(step, True) is not None:
            rows = self.rows.get(step) or rows_for(step)
            Path(argv[argv.index("--result") + 1]).write_text(json.dumps({"rows": rows,
                                                                          "residuals": list(self.residuals)}))
        last = self.last[step]
        default = (1 if self.required and last.startswith(("PARTIAL", "SKIPPED")) else 0)
        status = self.status.get(step, 1 if last.startswith("FAILED") else default)
        print(last, file=out)
        return status, last


def root_finder(_environ):
    return SOURCE, "0" * 40


def orchestrated(stub, required=False, context=None):
    environ = {"FRAMEWORK_CONTAINER_HOSTS": "required"} if required else {}
    out = io.StringIO()
    result = qualify.orchestrate("dev", environ, out, context=context, runner=stub, root_finder=root_finder)
    with tempfile.TemporaryDirectory() as work:
        path = Path(work) / "result.json"
        status = qualify.finish(result, SCHEMA_PATH, out, path)
        written = json.loads(path.read_text())
    lines = out.getvalue().strip().splitlines()
    return status, lines[-1], written, lines


def order_and_pass():
    stub = Stub(rows={"postgres04": rows_for("postgres04", partial=())},
                last={"postgres04": "PASS postgres04-container-hosts dev 7/7 full residual=noowners-socket"})
    status, last, written, _ = orchestrated(stub)
    check(stub.calls == ["preflight", "isolation", "postgres04", "postgres02"],
          f"fixed order: preflight, isolation, P0-P6, R1-R10 ({stub.calls})")
    check(status == 0 and last == "PASS container-hosts 17/17 residual=noowners-socket",
          f"every row full gives PASS 17/17 ({status}, {last!r})")
    check(SCHEMA.accepts(written) and written["outcome"] == "pass" and written["revision"] == "0" * 40
          and written["image_id"] == BUILD_IMAGE and [a["name"] for a in written["artifacts"]] == ["native", "stage-dev"]
          and written["isolation_image_id"] == qualify.ISOLATION_IMAGE,
          "the PASS result is schema-valid with revision, image and artifact digests")
    stub = Stub(required=True, rows={"postgres04": rows_for("postgres04", partial=())},
                last={"postgres04": "PASS postgres04-container-hosts dev 7/7 full residual=noowners-socket"})
    status, last, _, _ = orchestrated(stub, required=True)
    check(status == 0 and last.startswith("PASS container-hosts 17/17"), "PASS exits 0 in required mode")
    stub = Stub()
    orchestrated(stub, context="colima")
    check(len(stub.argvs) == 4 and all(argv[-2:] == ["--context", "colima"] for argv in stub.argvs),
          "an explicit --context reaches every step")
    check(stub.argvs[0][stub.argvs[0].index("--root") + 1] == str(SOURCE)
          and stub.argvs[2][stub.argvs[2].index("--profile") + 1] == "dev",
          "preflight binds the stage to the source root; the hosts steps get the profile")


def partial_runs():
    """Amendment 11: P1 and P5 partial give PARTIAL 15/17, exit 0 by default and 1 when required."""
    for required in (False, True):
        stub = Stub(required=required)
        status, last, written, lines = orchestrated(stub, required=required)
        check(last == "PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket"
              and status == (1 if required else 0),
              f"PARTIAL line, exit {1 if required else 0} ({'required' if required else 'default'}) "
              f"({status}, {last!r})")
        check(SCHEMA.accepts(written) and written["outcome"] == "partial"
              and {row for row, entry in written["rows"].items() if entry["outcome"] == "partial"} == {"P1", "P5"}
              and written["rows"]["P5"]["reason"] == p04.PARTIAL["P5"]
              and written["rows"]["P1"]["reason"] == p04.PARTIAL["P1"],
              "the result records each partial row and its reason")
        check(not any(line.startswith("PASS container-hosts") for line in lines) and "17/17" not in last,
              "a partial run never prints a PASS line")
        check(any(line.startswith("partial P5: ") for line in lines), "each partial row's reason is printed")


def every_skip():
    codes = ["engine_cli_absent", "context_absent", "engine_unreachable", "engine_too_old", f"image_absent:{BUILD_IMAGE}",
             "artifacts_absent:native", "artifacts_absent:stage-dev", "subnet_in_use", "engine_resources"]
    check({code.split(":")[0] for code in codes} == set(engine.SKIP_CODES), "every closed skip code is covered")
    for code in codes:
        for required in (False, True):
            stub = Stub(required=required, last={"preflight": f"SKIPPED container-hosts: {code}"})
            status, last, written, _ = orchestrated(stub, required=required)
            check(status == (1 if required else 0) and last == f"SKIPPED container-hosts: {code}"
                  and stub.calls == ["preflight"] and SCHEMA.accepts(written) and written["outcome"] == "skipped",
                  f"preflight skip {code} [{'required' if required else 'default'}] ({status}, {last!r})")
    for required in (False, True):
        code = f"image_absent:{qualify.ISOLATION_IMAGE}"
        stub = Stub(required=required, last={"isolation": f"SKIPPED container-hosts: {code}"})
        status, last, written, _ = orchestrated(stub, required=required)
        check(status == (1 if required else 0) and last == f"SKIPPED container-hosts: {code}"
              and stub.calls == ["preflight", "isolation"] and written["steps"][0]["outcome"] == "ready",
              f"isolation skip {code} [{'required' if required else 'default'}]")


def failures():
    for required in (False, True):
        for step, code in (("preflight", "artifact_digest_mismatch:stage-dev"), ("preflight", "context_not_local_unix"),
                           ("preflight", "stage_source_dirty:stage-dev"), ("isolation", "isolation_check_failed")):
            stub = Stub(required=required, last={step: f"FAILED container-hosts: {code}"})
            status, last, written, _ = orchestrated(stub, required=required)
            check(status == 1 and last == f"FAILED container-hosts: {code}" and stub.calls[-1] == step
                  and SCHEMA.accepts(written),
                  f"{step} failure {code} exits 1 [{'required' if required else 'default'}]")
    cases = [
        ("a traceback as the last line", {"last": {"postgres04": "AssertionError: x"}}, "postgres04_failed"),
        ("a sentinel finding", {"last": {"postgres02": "FAILED sentinel: 1 finding(s) in 10 characters of held "
                                                       "output: fragment of x"}}, "postgres02_failed"),
        ("PASS line with partial rows", {"last": {"postgres04": "PASS postgres04-container-hosts dev 7/7 full "
                                                                "residual=noowners-socket"}}, "postgres04_failed"),
        ("PARTIAL line naming other rows", {"last": {"postgres04": P04_PARTIAL.replace("P1,P5", "P5")}},
         "postgres04_failed"),
        ("PARTIAL count disagreeing", {"last": {"postgres04": P04_PARTIAL.replace("5/7", "6/7")}}, "postgres04_failed"),
        ("a row missing", {"last": {"postgres04": P04_PARTIAL.replace(" residual", " missing=P3 residual")}},
         "postgres04_failed"),
        ("no row file", {"rows": {"postgres02": None}}, "postgres02_failed"),
        ("a row not run", {"rows": {"postgres02": dict(rows_for("postgres02"),
                                                       R7={"outcome": "not_run", "reason": None})}},
         "postgres02_failed"),
        ("a partial postgres-02 row", {"rows": {"postgres02": dict(rows_for("postgres02"),
                                                                   R3={"outcome": "partial", "reason": "x"})}},
         "postgres02_failed"),
        ("a partial row without a reason", {"rows": {"postgres04": dict(rows_for("postgres04"),
                                                                        P5={"outcome": "partial", "reason": ""})}},
         "postgres04_failed"),
        ("another profile", {"last": {"postgres02": LAST["postgres02"].replace(" dev ", " release ")}},
         "postgres02_failed"),
        ("a residual differing from preflight's", {"last": {"isolation": LAST["isolation"].split(" residual")[0]}},
         "isolation_failed"),
        ("a passing step's non-zero exit", {"status": {"isolation": 1}}, "isolation_exit_mismatch"),
        ("a skip's wrong exit", {"last": {"preflight": "SKIPPED container-hosts: subnet_in_use"},
                                 "status": {"preflight": 1}}, "preflight_exit_mismatch"),
        ("a failure exiting 0", {"last": {"isolation": "FAILED container-hosts: isolation_check_failed"},
                                 "status": {"isolation": 0}}, "isolation_exit_mismatch"),
        ("an unknown preflight line", {"last": {"preflight": "READY-ish"}}, "preflight_failed"),
        ("a postgres-02 PASS line short of 10/10", {"last": {"postgres02": LAST["postgres02"].replace("10/10", "9/10")}},
         "postgres02_failed"),
        ("an isolation PASS line for another major", {"last": {"isolation": LAST["isolation"].replace(" 16.16 ", " 17.2 ")}},
         "isolation_failed"),
    ]
    for description, setup, code in cases:
        stub = Stub(**setup)
        status, last, written, _ = orchestrated(stub)
        check(status == 1 and last == f"FAILED container-hosts: {code}" and SCHEMA.accepts(written)
              and written["outcome"] == "failed",
              f"{description} fails as {code} ({status}, {last!r})")
    stub = Stub(status={"postgres04": 0})
    status, last, _, _ = orchestrated(stub, required=True)
    check(status == 1 and last == "FAILED container-hosts: postgres04_exit_mismatch",
          f"a PARTIAL step that exits 0 in required mode fails ({last!r})")


def source_roots():
    with tempfile.TemporaryDirectory() as work:
        try:
            qualify.source_root({"DUNE_SOURCEROOT": work, "PATH": os.environ.get("PATH", "/usr/bin:/bin")})
            check(False, "a directory that is not a git top level is refused")
        except qualify.Failure as failure:
            check(failure.reason == "source_root_unknown", f"not a git top level ({failure.reason})")
        clone = Path(work) / "clone"
        subprocess.run(["git", "init", "-q", str(clone)], check=True)
        (clone / "test/pq_containers").mkdir(parents=True)
        (clone / "test/pq_containers/qualify.py").write_text("# another driver\n")
        subprocess.run(["git", "-C", str(clone), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                        "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        try:
            qualify.source_root({"DUNE_SOURCEROOT": str(clone), "PATH": os.environ.get("PATH", "/usr/bin:/bin")})
            check(False, "a checkout whose qualify.py differs is refused")
        except qualify.Failure as failure:
            check(failure.reason == "source_root_mismatch", f"qualify.py differs ({failure.reason})")
    try:
        qualify.source_root({"DUNE_SOURCEROOT": str(SOURCE / "test"), "PATH": os.environ.get("PATH", "/usr/bin:/bin")})
        check(False, "a directory inside the checkout that is not its top level is refused")
    except qualify.Failure as failure:
        check(failure.reason == "source_root_unknown", f"a subdirectory is not the top level ({failure.reason})")
    root, revision = qualify.source_root({"DUNE_SOURCEROOT": str(SOURCE), "PATH": os.environ.get("PATH", "")})
    check(root == SOURCE and re.fullmatch(r"[0-9a-f]{40}", revision) and revision == git(SOURCE, "rev-parse", "HEAD"),
          "the fixture checkout and its HEAD")


def schema():
    stub = Stub()
    result = qualify.orchestrate("dev", {}, io.StringIO(), runner=stub, root_finder=root_finder)
    result["residuals"] = ["noowners-socket", "other"]
    out = io.StringIO()
    with tempfile.TemporaryDirectory() as work:
        path = Path(work) / "result.json"
        status = qualify.finish(result, SCHEMA_PATH, out, path)
        written = json.loads(path.read_text())
    check(status == 1 and out.getvalue().strip().splitlines()[-1] == "FAILED container-hosts: result_invalid"
          and written["outcome"] == "failed" and written["reason"] == "result_invalid",
          "a result the schema rejects is written as a failure and exits 1")
    stub = Stub()
    _, _, good, _ = orchestrated(stub)
    check(SCHEMA.accepts(good), "a PARTIAL result is accepted")
    bad = [
        ("a pass outcome with the PARTIAL line", dict(good, outcome="pass")),
        ("a partial row without a reason", dict(good, rows=dict(good["rows"], P5={"outcome": "partial", "reason": None}))),
        ("a failed run exiting 0", dict(good, outcome="failed", reason="x", exit_status=0,
                                        last_line="FAILED container-hosts: x")),
        ("an unknown field", dict(good, extra=1)),
        ("a missing row", dict(good, rows={k: v for k, v in good["rows"].items() if k != "R10"})),
        ("another residual", dict(good, residuals=["other"])),
        ("schema version 2", dict(good, schema_version=2)),
        ("a hosts sentence claiming independence", dict(good, hosts="independent hosts")),
        ("steps out of order", dict(good, steps=list(reversed(good["steps"])))),
        ("an image named by tag", dict(good, image_id="postgres:16")),
        # Review m-5: the outcome is tied to the steps, the rows and the mode.
        ("a partial run exiting 1 in the default mode", dict(good, exit_status=1)),
        ("a partial run exiting 0 in the required mode", dict(good, mode="required")),
        ("a partial run with a row not run", dict(good, rows=dict(good["rows"], R4={"outcome": "not_run", "reason": None}))),
        ("a partial run with a step not run", dict(good, steps=good["steps"][:3] + [dict(good["steps"][3], outcome="not_run")])),
    ]
    stub = Stub(rows={"postgres04": rows_for("postgres04", partial=())},
                last={"postgres04": "PASS postgres04-container-hosts dev 7/7 full residual=noowners-socket"})
    _, _, passed, _ = orchestrated(stub)
    check(SCHEMA.accepts(passed), "a PASS result is accepted")
    bad += [
        ("a pass with a partial row", dict(passed, rows=dict(passed["rows"], P5=good["rows"]["P5"]))),
        ("a pass with a row not run", dict(passed, rows=dict(passed["rows"], R10={"outcome": "not_run", "reason": None}))),
        ("a pass with a partial step", dict(passed, steps=passed["steps"][:2] + [dict(passed["steps"][2], outcome="partial")]
                                            + passed["steps"][3:])),
        ("a pass with a step not run", dict(passed, steps=passed["steps"][:3] + [dict(passed["steps"][3], outcome="not_run")])),
    ]
    stub = Stub(last={"preflight": "SKIPPED container-hosts: subnet_in_use"})
    _, _, skipped, _ = orchestrated(stub)
    check(SCHEMA.accepts(skipped), "a SKIPPED result is accepted")
    bad += [("a skip exiting 1 in the default mode", dict(skipped, exit_status=1)),
            ("a skip exiting 0 in the required mode", dict(skipped, mode="required"))]
    for description, document in bad:
        check(not SCHEMA.accepts(document), f"the schema rejects {description}")


def timeouts():
    """Review m-3: every step has a generous wall-clock bound; a hung step ends FAILED <step>_timeout."""
    check(set(qualify.STEP_TIMEOUTS) == set(qualify.STEPS)
          and all(600 <= qualify.STEP_TIMEOUTS[step] <= 4 * 3600 for step in qualify.STEPS),
          f"each step has a bound between 10 min and 4 h ({qualify.STEP_TIMEOUTS})")
    stub = Stub()
    orchestrated(stub)
    check(stub.timeouts == [qualify.STEP_TIMEOUTS[step] for step in qualify.STEPS], f"each step gets its bound ({stub.timeouts})")

    class Hung(Stub):
        def __call__(self, argv, environ, out, timeout=None):
            if step_of(argv) == "postgres04":
                self.calls.append("postgres04")
                raise qualify.StepTimeout("hung")
            return super().__call__(argv, environ, out, timeout)
    for required in (False, True):
        stub = Hung(required=required)
        status, last, written, _ = orchestrated(stub, required=required)
        check(status == 1 and last == "FAILED container-hosts: postgres04_timeout" and SCHEMA.accepts(written)
              and written["steps"][2]["outcome"] == "failed" and written["steps"][3]["outcome"] == "not_run"
              and stub.calls == ["preflight", "isolation", "postgres04"],
              f"a step past its bound fails as postgres04_timeout [{'required' if required else 'default'}] ({last!r})")
    with tempfile.TemporaryDirectory() as work:
        marker = Path(work) / "cleaned"
        script = ("import time, sys\n"
                  "print('step started', flush=True)\n"
                  "try:\n    time.sleep(60)\n"
                  "except KeyboardInterrupt:\n    sys.exit(130)\n"
                  f"finally:\n    open({str(marker)!r}, 'w').write('x')\n")
        out = io.StringIO()
        started_at = time.monotonic()
        try:
            qualify.run_step(["-c", script], dict(os.environ), out, timeout=1, grace=20)
            check(False, "a step past its bound raises")
        except qualify.StepTimeout:
            check(marker.exists() and time.monotonic() - started_at < 15,
                  "a step past its bound is interrupted (SIGINT) and its cleanup runs")
        check("step started" in out.getvalue(), "the step's output before the bound is copied")
        stubborn = ("import signal, time, subprocess, sys\n"
                    "signal.signal(signal.SIGINT, signal.SIG_IGN)\n"
                    "subprocess.Popen(['sleep', '8'])\n"
                    "print('stubborn', flush=True)\n"
                    "time.sleep(60)\n")
        started_at = time.monotonic()
        try:
            qualify.run_step(["-c", stubborn], dict(os.environ), io.StringIO(), timeout=1, grace=1)
            check(False, "a step that ignores the interrupt raises")
        except qualify.StepTimeout:
            check(time.monotonic() - started_at < 6,
                  f"a step that ignores the interrupt is killed after the grace, even while a grandchild holds its "
                  f"output ({time.monotonic() - started_at:.1f} s)")
        status, last = qualify.run_step(["-c", "print('a'); print('LAST line', flush=True)"], dict(os.environ),
                                        io.StringIO(), timeout=30)
        check(status == 0 and last == "LAST line", f"a step within its bound returns its exit and last line ({last!r})")
        partial_line = "import sys, time; sys.stdout.write('READY'); sys.stdout.flush(); time.sleep(0.2)"
        status, last = qualify.run_step(["-c", partial_line], dict(os.environ), io.StringIO(), timeout=30)
        check(status == 0 and last == "READY", f"a last line without a newline is read ({last!r})")


def crashes():
    """Review m-2: a crash ends FAILED internal_error, no earlier result survives it, and the result
    is replaced atomically."""
    with tempfile.TemporaryDirectory() as work:
        path = Path(work) / qualify.RESULT_NAME
        stub = Stub(rows={"postgres04": rows_for("postgres04", partial=())},
                    last={"postgres04": "PASS postgres04-container-hosts dev 7/7 full residual=noowners-socket"})
        _, _, passed, _ = orchestrated(stub)

        def run_main(*argv):
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                status = qualify.main(["--profile", "dev", "--result", str(path), *argv])
            lines = out.getvalue().strip().splitlines()
            return status, (lines[-1] if lines else "")

        def boom(*_argv, **_kw):
            raise KeyError("stages")
        saved = qualify.orchestrate, qualify.SCHEMA
        try:
            path.write_text(json.dumps(passed))
            qualify.orchestrate = boom
            status, last = run_main()
            written = json.loads(path.read_text()) if path.exists() else None
            check(status == 1 and last == "FAILED container-hosts: internal_error" and written is not None
                  and SCHEMA.accepts(written) and written["outcome"] == "failed" and written["reason"] == "internal_error",
                  f"a crash after an earlier PASS ends FAILED internal_error and replaces the PASS file ({last!r})")
            path.write_text(json.dumps(passed))

            def interrupted(*_argv, **_kw):
                raise KeyboardInterrupt
            qualify.orchestrate = interrupted
            try:
                run_main()
                check(False, "an interrupt is not swallowed")
            except KeyboardInterrupt:
                check(not path.exists(), "an interrupted run leaves no earlier PASS file (removed before the run)")
            qualify.orchestrate = saved[0]
            path.write_text(json.dumps(passed))
            qualify.SCHEMA = "docs/no-such-schema.json"
            status, last = run_main()
            check(status == 1 and last == "FAILED container-hosts: internal_error" and not path.exists(),
                  f"a crash that cannot write a result leaves no file, not the earlier PASS ({last!r})")
        finally:
            qualify.orchestrate, qualify.SCHEMA = saved
        path.write_text("earlier\n")
        real = qualify.os.replace

        def refuse(*_argv):
            raise OSError("refused")
        qualify.os.replace = refuse
        try:
            qualify.write_result(path, passed)
            check(False, "a refused rename raises")
        except OSError:
            check(path.read_text() == "earlier\n" and sorted(p.name for p in Path(work).iterdir()) == [qualify.RESULT_NAME],
                  "a result that cannot be renamed into place leaves the old file whole and no temporary file")
        finally:
            qualify.os.replace = real
        qualify.write_result(path, passed)
        check(json.loads(path.read_text()) == passed, "the result is written through a rename")


def alias_wiring():
    """The alias is opt-in: (deps (universe)), never attached to runtest, never served from cache."""
    text = (HERE / "dune").read_text()
    rule = re.search(r"\(rule\s+\(alias container_hosts\)(?:[^()]|\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\))*\)", text)
    check(rule is not None and "(deps (universe)" in rule.group(0) and "qualify.py" in rule.group(0)
          and "--profile-from-env" in rule.group(0), "the container_hosts rule uses (deps (universe)) and the dune profile")
    check(re.search(r"\(env\s+\(dev \(env-vars \(FW_QUALIFY_PROFILE dev\)\)\)\s+"
                    r"\(release \(env-vars \(FW_QUALIFY_PROFILE release\)\)\)\s+"
                    r"\(_ \(env-vars \(FW_QUALIFY_PROFILE unknown\)\)\)\)", text) is not None,
          "the env stanza maps dev and release to FW_QUALIFY_PROFILE and clears it for any other profile (review m-1)")
    attached = []
    for path in TREE.rglob("dune"):
        if any(part.startswith(("_", ".")) for part in path.relative_to(TREE).parts):
            continue
        body = path.read_text(errors="replace")
        if re.search(r"\(alias\s+container_hosts\)", body) and path != TREE / "test/pq_containers/dune":
            attached.append(str(path))
        if re.search(r"\(alias\s+\(name\s+runtest\)[^)]*\(deps[^)]*container_hosts", body):
            attached.append(str(path))
    check(not attached and rule is not None and "runtest" not in rule.group(0),
          f"runtest does not depend on the alias ({attached})")


def main():
    for section in (order_and_pass, partial_runs, every_skip, failures, source_roots, schema, timeouts, crashes,
                    alias_wiring, end_to_end):
        try:
            section()
        except Exception as error:  # a crashing section is a failure, and the others still run
            check(False, f"{section.__name__} raised {type(error).__name__}: {error}")
    shutil.rmtree(FIXTURE_HOLDER, ignore_errors=True)
    left = [str(root) for root in [*World.roots, FIXTURE_HOLDER] if root.exists()]
    check(not left, f"no temporary directory is left ({left})")
    if FAILURES:
        print(f"{len(FAILURES)} qualify check(s) failed")
        sys.exit(1)
    print("container-hosts alias checks passed")


if __name__ == "__main__":
    main()
