"""Measure the process runner: `dune build @test/process/measure --force`.

Prints one JSON object per row. Never part of `runtest`: the figures depend on
the machine and on what else it does, and nothing is asserted about their size.
Each row is a fresh application process that runs a small program of the tests.
The program writes the time at which its main function began and ends, so
nearly all of a row is the cost of starting and ending processes. The first
line describes the system. The fields of a row:

- way: "bare" is the control. The application starts the program itself, with
  the Eio call that starts the guard and three pipes, and with no limit, check
  or cleanup. "guard" is a run of framework-process after the production
  startup, in development mode, so without a grant. The difference between
  the two is what the runner costs: a second process, the checks before each
  run, and the cleanup and its record.
- at_once: the fibers that run programs at the same time, all in one domain;
  16 is the cap of the process by default and 64 the largest one. "peak" is
  how many ran at once; the row fails when that is not at_once.
- runs: the measured runs, and so the sample count behind each figure. One
  unmeasured run per fiber comes first.
- start_ms: from the call to the main function of the program, by the wall
  clock.
- run_ms: the whole call: start, program, cleanup, record and both outputs.
- children_cpu_ms_per_run: user and system time of the reaped processes, so
  of the program and its guard; application_cpu_ms_per_run: of the application.
- runs_per_s: runs over the wall time of the row.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import resource
import statistics
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("probe", type=Path)
parser.add_argument("guard", type=Path)
parser.add_argument("fixture", type=Path)
parser.add_argument("--profile", default=os.environ.get("FW_PROCESS_PROFILE"), help="default: $FW_PROCESS_PROFILE")
parser.add_argument("--runs", type=int, default=500, help="runs per row, at least 25 per fiber (default 500)")
parser.add_argument("--at-once", default="1,16,64")
options = parser.parse_args()
if not options.profile:
    parser.error("give --profile")
# 64 runs need 14 descriptors each, more than the usual soft limit of macOS.
DESCRIPTORS = 4096


def distribution(name, values):
    return {f"{name}_p50": round(statistics.median(values), 2),
            f"{name}_p95": round(statistics.quantiles(values, n=100, method="inclusive")[94], 2),
            f"{name}_max": round(max(values), 2)}


def processor_quota():
    """The processors a Linux container may use, which the processor count does not show; None without a quota."""
    try:
        quota, period = Path("/sys/fs/cgroup/cpu.max").read_text().split()
        return None if quota == "max" else round(int(quota) / int(period), 2)
    except (OSError, ValueError):
        return None


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def place(source, path):
    path.write_bytes(source.read_bytes())
    path.chmod(0o500)
    return path


def row(way, at_once):
    runs = max(options.runs, 25 * at_once)
    # A program may run 16 times at once: measure_probe.ml declares as many as it needs.
    programs.write_text("framework.process.programs.v1\n" + "".join(
        f"program=tool-{i} path={tool} sha256={digest(tool)}\n" for i in range((at_once + 15) // 16)))
    programs.chmod(0o600)
    environment = {"PATH": "/usr/bin:/bin", "FRAMEWORK_ENV": "development"}
    if os.environ.get("EIO_BACKEND"):
        environment["EIO_BACKEND"] = os.environ["EIO_BACKEND"]
    done = subprocess.run([options.probe.resolve(), guard, work, programs, tool, way, str(runs), str(at_once)],
                          env=environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=900)
    assert (done.returncode, done.stderr) == (0, ""), (done.returncode, done.stderr[-600:])
    measured = json.loads(done.stdout)
    assert len(measured["run_ms"]) == runs and measured["peak"] == at_once, (len(measured["run_ms"]), measured["peak"])
    # The wall clock was not set back meanwhile, and no program began after its run had ended.
    assert all(0 < start <= whole for start, whole in zip(measured["started_ms"], measured["run_ms"])), "the clocks disagree"
    return {"profile": options.profile, "backend": measured["backend"], "way": way, "at_once": at_once, "runs": runs,
            **distribution("start_ms", measured["started_ms"]), **distribution("run_ms", measured["run_ms"]),
            "children_cpu_ms_per_run": round(measured["children_cpu_ms"] / runs, 2),
            "application_cpu_ms_per_run": round(measured["application_cpu_ms"] / runs, 2),
            "runs_per_s": round(1000 * runs / measured["wall_ms"], 1)}


hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
descriptors = DESCRIPTORS if hard == resource.RLIM_INFINITY else min(DESCRIPTORS, hard)
resource.setrlimit(resource.RLIMIT_NOFILE, (descriptors, hard))
print(json.dumps({"system": f"{platform.system()} {platform.release()} {platform.machine()}",
                  "processors": os.cpu_count(), "processor_quota": processor_quota(), "descriptor_limit": descriptors,
                  "load_before": [round(load, 2) for load in os.getloadavg()]}), flush=True)
with tempfile.TemporaryDirectory(prefix="fw-process-measure-") as directory:
    base = Path(directory).resolve()
    work = base / "work"
    work.mkdir(mode=0o700)
    guard, tool, programs = place(options.guard, base / "guard"), place(options.fixture, base / "tool"), base / "programs.txt"
    time.sleep(1.1)  # startup would wait for files that have just changed
    for at_once in map(int, options.at_once.split(",")):
        for way in ("bare", "guard"):
            print(json.dumps(row(way, at_once)), flush=True)
    listed = subprocess.run(["ps", "-eww", "-o", "args="], capture_output=True, text=True, check=True, timeout=20).stdout
    assert str(base) not in listed, "a process was left running"
    assert not list(work.iterdir()), "left in the work directory"
