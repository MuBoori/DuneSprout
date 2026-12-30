"""The contract of the process double (outbound-03 Task 5, spec section 5).

    test_runs.py RUNS GUARD FIXTURE [PART OF A CASE'S NAME]...

RUNS is runs.exe, which holds the cases. Each runs in one process on the double and in another on the real runner with
the built GUARD and FIXTURE (guard_fixture.exe) as the program. Where the table says so a script stands in for the
guard, accepted by its own digest as in test/process/test_run.py, or the real guard is killed.

After every case no process of it may be left, and nothing in its working directory. Each has this test's private
directory in its command line. Fixtures end by themselves after 12 s and scripts after 25 s.
"""
import hashlib
import os
from pathlib import Path
import shutil
import signal
import sys
import tempfile
import time

ROOT = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[3])
import contract  # noqa: E402
from contract import LINUX, Failed, Side, Stop  # noqa: E402


runs, guard_build, fixture_build = (Path(argument).resolve() for argument in sys.argv[1:4])
UNCOMPARED = [
    "duration_ms and how long anything takes: the double's clock stands still",
    "which signal ended a program: no result tells it, on either side",
    "whether a program read its input: no result tells it, on either side",
    "the slots of the whole process: the double counts its own, so that a run without a cleanup does not use them up",
    "the order of the records and of what the observer is told, where runs are at once: both are compared sorted; and the runs still running there, of which the real side must show one",
    "the number of descriptors that a run needs for a moment: a real guard is a process",
    "the errors of the outputs of a run that failed: neither side returns them",
    "what a cleanup proves: both sides name the one of this system (a tree on Linux, a group on macOS), the double without evidence",
]
SCRIPT = f"""#!{sys.executable} -BES
import os, signal, sys
signal.alarm(25)
if sys.argv[1] == "--probe":
    os.write(4, b"v1 probe {'tree_clean' if LINUX else 'group_clean'}\\n")
    sys.exit(0)
def ready(): os.write(4, b"R")
def frame():
    data = b""
    while len(data) < 12 or len(data) < int.from_bytes(data[8:12], "big"):
        more = os.read(3, 65536)
        if not more: sys.exit(15)
        data += more
"""


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def place(directory, name, content, mode=0o500):
    parent = Path(tempfile.mkdtemp(dir=directory))
    path = parent / name
    path.write_bytes(content)
    path.chmod(mode)
    return path


def processes():
    """The processes with this test's directory in their command line, but the runner's own, as {pid: command}."""
    return {pid: command for pid, command in contract.processes(base.name).items() if not command.startswith(str(runs))}


def sweep():
    for pid in processes():
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def gone(within):
    until = time.monotonic() + within
    while left := processes():
        if time.monotonic() > until:
            raise Failed(f"left running: {left}")
        time.sleep(0.02)


def kill_guard():
    """Kills the real guard once its program runs."""
    until = time.monotonic() + 20
    while time.monotonic() < until:
        now = processes()
        guards = [pid for pid, command in now.items() if "--run" in command]
        if guards and any(f"silent {tag}" in command for command in now.values()):
            for pid in guards:
                os.kill(pid, signal.SIGKILL)
            return
        Stop.sleep(0.02)
    raise Failed("the program of the case did not start")


def on_real(case):
    guard = case["guard"]
    copy = place(base, "guard", (SCRIPT + guard["script"] + "\n").encode()) if guard["kind"] == "script" else real_guard
    # The startup waits for a file that has just changed; it need not.
    Stop.sleep(max(0.0, copy.stat().st_ctime + 1.05 - time.time()))
    files = {name: {"fixture": tool, "damaged": damaged}[kind] for name, kind in case["programs"].items()}
    listed = "framework.process.programs.v1\n" + "".join(
        f"program={name} path={path} sha256={digest(path)}\n" for name, path in sorted(files.items()))
    program_file = place(base, "programs.txt", listed.encode(), 0o600)
    killed = []

    def notice(line):
        if "states" in line and any("disabled" in state for state in line["states"]):
            raise Failed(f"a program was disabled at the start: {line}")
        if "starting" in line and guard["kind"] == "killed" and not killed:
            killed.append(True)
            # The output of the runner is read on when this is done; it has none meanwhile.
            kill_guard()
    try:
        with contract.specification(base, case=case["name"], tag=tag, guard=str(copy), sha256=digest(copy), work=str(work),
                                    file=str(program_file)) as spec, Side([runs, "real", spec], 40, base) as side:
            lines = side.read(notice)
        # Runs that came one after the other would give the same results.
        beside = [(line["program"], line["beside"]) for line in lines if "beside" in line]
        if case["at_once"] and not any(program == "writer" and others >= 1 for program, others in beside):
            raise Failed(f"no run of the writer ended beside another run: {beside}")
        # A program whose guard was killed may live on. The guard is what ends it, so this test does.
        if guard["kind"] == "killed":
            sweep()
        gone(2 if guard["kind"] == "killed" else 0)
        if left := os.listdir(work):
            raise Failed(f"left in the work directory: {left}")
        return lines
    except BaseException:
        contract.stop_listed(base.name)
        contract.emptied(work)
        raise
    finally:
        sweep()


def act(case, double_only):
    assert not double_only, "every step of a run has a counterpart"
    real = on_real(case)
    with contract.specification(base, case=case["name"], tag=tag) as spec, Side([runs, "double", spec], 20, base) as side:
        return side.read(), real


interface = ROOT / "lib/process/fake/framework_process_fake.mli"
suite = contract.Suite("Process double", runs, contract.step_functions(interface) + contract.constructors(interface, "fault"), sys.argv[4:])
base = Path(tempfile.mkdtemp(prefix="fw-contract-runs-")).resolve()
tag = f"tag-{base.name}"
with Stop.kept():
    try:
        work = base / "work"
        work.mkdir(mode=0o700)
        real_guard, tool = place(base, "guard", guard_build.read_bytes()), place(base, "tool", fixture_build.read_bytes())
        # Enough of a native file for the startup, and nothing that a system can execute.
        damaged = place(base, "tool", (b"\x7fELF" if LINUX else bytes.fromhex("cffaedfe0c000001")) + b"\0" * 64)
        Stop.sleep(1.05)
        suite.run(act)
    finally:
        sweep()
        shutil.rmtree(base)
suite.finish(UNCOMPARED)
