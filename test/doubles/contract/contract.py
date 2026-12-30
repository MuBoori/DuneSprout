"""What both halves of the contract suite share (outbound-03 Task 5): a side of a case is one process, the comparison
of what the two sides print, and the table of spec section 5.

A case is described once, in calls.ml or runs.ml. Each side prints the same kind of lines, and every field that both
print must be equal: there is no list of tolerated differences. What cannot be equal is not printed as a result, and
UNCOMPARED in each test says which facts those are and why. The one expectation of a case, "gives", is held against
both sides, so that two sides that fail alike do not pass.
"""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

LINUX = sys.platform.startswith("linux")
# The caller's environment stays out, but a side has to be on the Eio backend that was asked for.
BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}
# Lines that steer the real side or show that its case is the one that was meant; none is a result.
STEERING = ("ready", "states", "closed", "starting", "beside")


class Stop:
    """SIGTERM and SIGINT end a driver only where it waits. At any other moment the signal is noted, and the next wait
    raises it as an exception. So nothing is lost between the start of a process, or the making of a file, and the
    [finally] that ends it: a wait has to be inside every [finally] that is needed by then, and no cleanup may wait here.
    Each start and each step of a cleanup has an end of its own, or is as short as it is without a signal. A signal in
    the instant before a wait blocks is seen when that wait ends, which its own limit bounds.
    The exception of a cleanup that fails after a stop would take the place of the stop: [kept] puts it back.
    SIGKILL cannot be handled: it leaves the servers and directories of the case that runs."""
    waits, asked, raised = False, None, None

    @classmethod
    def install(cls):
        for number in (signal.SIGTERM, signal.SIGINT):
            signal.signal(number, cls.ask)

    @classmethod
    def ask(cls, number, _frame):
        cls.asked = number
        if cls.waits:
            cls.act()

    @classmethod
    def act(cls):
        """Raises now if a signal has come. Another one changes nothing from then on."""
        if cls.asked:
            for number in (signal.SIGTERM, signal.SIGINT):
                signal.signal(number, signal.SIG_IGN)
            cls.raised, cls.asked, cls.waits = cls.asked, None, False
            raise SystemExit(128 + cls.raised)

    @classmethod
    @contextmanager
    def kept(cls):
        """After a stop nothing but the stop leaves this block; another failure is printed."""
        try:
            yield
        except Exception as error:
            if not cls.raised:
                raise
            print("FAIL after the stop:", type(error).__name__, str(error)[:4000], flush=True)
            raise SystemExit(128 + cls.raised) from error

    @classmethod
    @contextmanager
    def waiting(cls):
        try:
            cls.waits = True
            cls.act()
            yield
        finally:
            cls.waits = False

    @classmethod
    def sleep(cls, seconds):
        with cls.waiting():
            time.sleep(seconds)


def processes(part):
    """The processes with [part] in their command line, as {pid: command}."""
    found = {}
    if LINUX:
        for entry in Path("/proc").glob("[0-9]*"):
            try:
                found[int(entry.name)] = (entry / "cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
            except OSError:
                pass  # it ended
    else:
        for line in subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True, check=True,
                                   timeout=20).stdout.splitlines():
            pid, _, command = line.strip().partition(" ")
            found[int(pid)] = command
    assert os.getpid() in found, "this process is not listed"
    return {pid: command for pid, command in found.items() if part in command}


def kill_listed(mark, part=""):
    """Kills what is listed at this moment with [mark], a random name, and [part] in its command line."""
    for pid in [pid for pid, command in processes(mark).items() if part in command]:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass  # it has just ended


def stop_listed(mark):
    """Stop this case's children after their parent has been reaped."""
    until = time.monotonic() + 5
    kill_listed(mark)
    while left := processes(mark):
        if time.monotonic() >= until:
            raise Failed(f"left running: {left}")
        # A guard or helper may still have been entering exec at the first
        # scan. Match the private marker again before signalling any PID.
        kill_listed(mark)
        time.sleep(0.02)


def emptied(directory):
    """After a side that did not end by itself: what it could not remove of its working directory."""
    # The side is already reaped. If it was killed during startup, its
    # helper can outlive it and has no self-check deadline of its own.
    # Only target snapshots under this case's private work directory.
    for snapshot in directory.glob("fw-outbound-helper-*"):
        stop_listed(str(snapshot / "helper") + " ")
    for entry in directory.iterdir():
        for parent, _, _ in os.walk(entry):
            os.chmod(parent, 0o700)
        shutil.rmtree(entry) if entry.is_dir() else entry.unlink()


class Failed(Exception):
    """A case that failed, with what to print."""


class Side:
    """One process of a case. It is killed after [seconds], and whenever the case ends before it. Its temporary files go
    to [directory], which the driver removes."""

    def __init__(self, arguments, seconds, directory):
        self.errors = tempfile.TemporaryFile()
        self.child = subprocess.Popen([str(a) for a in arguments], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=self.errors,
                                      env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "FRAMEWORK_ENV": "test",
                                           "TMPDIR": str(directory), **BACKEND})
        self.late, self.seconds, self.lines = False, seconds, []
        self.timer = threading.Timer(seconds, self.expire)
        self.timer.daemon = True
        self.timer.start()

    def expire(self):
        self.late = True
        self.child.kill()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.timer.cancel()
        if self.child.poll() is None:
            self.child.kill()
        self.child.stdin.close()
        self.child.stdout.close()
        self.child.wait(timeout=20)
        self.errors.close()

    def go(self):
        self.child.stdin.write(b"go\n")
        self.child.stdin.flush()

    def read(self, notice=lambda _line: None):
        """Every line until the process ends, which it must do by itself and without a complaint."""
        while True:
            with Stop.waiting():
                text = self.child.stdout.readline()
            if not text:
                break
            line = json.loads(text)
            self.lines.append(line)
            notice(line)
        status = self.child.wait(timeout=20)
        self.errors.seek(0)
        said = self.errors.read().decode(errors="replace")
        if self.late or status != 0 or said:
            raise Failed(f"a side ended with status {status}{f' after its {self.seconds} s' if self.late else ''}: "
                         f"{said[-1500:]} {self.lines[-3:]}")
        return self.lines


def results(lines):
    return [line for line in lines if not any(key in line for key in STEERING)]


def gives(lines):
    return [line["gives"] for line in lines if "gives" in line]


def differences(double, real, where=""):
    """Each place where the two are not equal, as (place, double, real)."""
    if isinstance(double, dict) and isinstance(real, dict):
        return [found for key in sorted({*double, *real})
                for found in differences(double.get(key, "(absent)"), real.get(key, "(absent)"), f"{where}.{key}")]
    if isinstance(double, list) and isinstance(real, list) and len(double) == len(real):
        return [found for index, pair in enumerate(zip(double, real)) for found in differences(*pair, f"{where}[{index}]")]
    return [] if type(double) is type(real) and double == real else [(where, double, real)]


def judge(planned, double, real):
    """Raises Failed unless both sides are equal and end as the case says. [real] is None for a double-only case."""
    wrong = []
    if real is not None:
        wrong += [f"DIFFERS {place or 'in all'}: double {json.dumps(ours)[:300]}, real {json.dumps(theirs)[:300]}"
                  for place, ours, theirs in differences(results(double), results(real))]
    for side, lines in (("double", double), ("real", real)):
        if lines is not None and gives(lines) != planned["gives"]:
            wrong.append(f"the {side} does not end as the case says: {gives(lines)}, not {planned['gives']}")
        # What must hold on each side by itself: the script was used up and no descriptor is left.
        if lines is not None and (lines[-1]["scope"], lines[-1]["descriptors"]) != ("ok", 0):
            wrong.append(f"the {side}: scope {lines[-1]['scope']!r}, {lines[-1]['descriptors']} descriptors left")
    if wrong:
        raise Failed("\n     ".join(wrong))


# --- The table ---

def constructors(interface, name):
    """The constructors of a variant type, read from its interface without the comments."""
    text = re.sub(r"\(\*.*?\*\)", "", interface.read_text(), flags=re.S)
    body = re.search(rf"^type {name} =(.*?)(?=^\s*(?:type|val|module|end)\b|\Z)", text, flags=re.S | re.M)
    found = re.findall(r"(?:\||\A)\s*([A-Z]\w*)", body[1])
    assert found, ("no constructor", name)
    return found


def step_functions(interface):
    """The functions of a double that make a step, but [fail], whose steps are its faults."""
    text = re.sub(r"\(\*.*?\*\)", "", interface.read_text(), flags=re.S)
    return [name for name, kind in re.findall(r"^val (\w+) :(.*?)(?=^\S|\Z)", text, flags=re.S | re.M)
            if re.search(r"->\s*step\s*\Z", kind) and name != "fail"]


STATES = ["real", "stand-in", "double only"]


class Suite:
    def __init__(self, title, program, wanted, selected):
        Stop.install()
        plan = subprocess.run([program, "plan"], capture_output=True, text=True, check=True, timeout=60).stdout
        plan = json.loads(plan)
        self.title, self.selected, self.table, self.cases = title, selected, plan["table"], plan["cases"]
        self.failures, self.passed, self.backends = [], {}, set()
        rows = [row["step"] for row in self.table]
        assert len(set(rows)) == len(rows) and set(rows) == set(wanted), \
            ("the table and the interface differ", sorted(set(rows) ^ set(wanted)))
        names = [case["name"] for case in self.cases]
        assert len(set(names)) == len(names), "two cases have one name"
        used = {row for case in self.cases for row in case["rows"]}
        assert used == set(rows), ("steps without a case", sorted(set(rows) - used), "or without a row", sorted(used - set(rows)))

    def state(self, case):
        """The weakest state of the steps that the case uses."""
        states = {row["step"]: row["state"] for row in self.table}
        return max((states[step] for step in case["rows"]), key=STATES.index, default="real")

    def run(self, act):
        """act(case, double only) gives the lines of the double and of the real side."""
        for case in self.cases:
            if self.selected and not any(part in case["name"] for part in self.selected):
                continue
            Stop.act()
            began, state = time.monotonic(), self.state(case)
            try:
                with Stop.kept():
                    double, real = act(case, state == "double only")
                self.backends |= {line["backend"] for lines in (double, real) if lines for line in lines if "backend" in line}
                judge(case, double, real)
                self.passed[case["name"]] = state
                print("PASS", f"[{state}]", case["name"], f"({time.monotonic() - began:.1f} s):",
                      "; ".join(gives(double)), flush=True)
            except (Failed, AssertionError, subprocess.SubprocessError, OSError) as error:
                self.failures.append(case["name"])
                print("FAIL", f"[{state}]", case["name"], f"({time.monotonic() - began:.1f} s)\n    ", str(error)[:4000], flush=True)

    def finish(self, uncompared):
        Stop.act()
        print(f"\n{self.title}: what each step stands for")
        for row in self.table:
            cases = [case["name"] for case in self.cases if row["step"] in case["rows"] and case["name"] in self.passed]
            print(f"  {row['state'].upper():11} {row['step']}: {row['counterpart']}. Passed: {', '.join(cases) or 'NONE'}")
        print("Not compared:")
        for fact in uncompared:
            print("  -", fact)
        count = {state: sum(row["state"] == state for row in self.table) for state in STATES}
        print(f"{len(self.passed)} cases passed, {len(self.failures)} failed. Steps: {count['real']} real, "
              f"{count['stand-in']} with a stand-in, {count['double only']} on the double only. Eio backend:", *sorted(self.backends),
              flush=True)
        assert not self.failures, self.failures
        assert self.passed, "no case was selected"
        asked = BACKEND.get("EIO_BACKEND")
        assert not asked or self.backends == {"linux" if asked == "io-uring" else asked}, ("another Eio backend", asked, self.backends)


@contextmanager
def specification(directory, **fields):
    """A JSON file for one side."""
    descriptor, path = tempfile.mkstemp(suffix=".json", dir=directory)
    try:
        with os.fdopen(descriptor, "w") as out:
            json.dump(fields, out)
        yield path
    finally:
        os.unlink(path)


if __name__ == "__main__":
    sys.exit("test_calls.py and test_runs.py are the tests")
