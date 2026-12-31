"""The run engine of the process runner (outbound-02 Task 5).

    test_run.py PROBE LAZY GUARD FIXTURE RESTING [--only TEXT]

PROBE is run_probe.exe, LAZY the same with cancelled waits that end as late as
with io_uring (lazy_waits.ml), GUARD the built guard, FIXTURE guard_fixture.exe and
RESTING the guard variant that stands still for 3 s in every cleanup, after
the program's end (guard_variants.h). A stand-in
guard is a script, accepted by its own digest, that breaks the protocol in one
chosen way. After every case no process may be left: each has the name of this
test's private directory in its command line. Fixtures end by themselves after
12 s and stand-ins after 25 s.
"""
import hashlib
import json
import os
from pathlib import Path
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

LINUX = sys.platform.startswith("linux")
arguments = sys.argv[1:]
only = arguments.pop() if "--only" in arguments else ""
arguments = [a for a in arguments if a != "--only"]
PROBE, LAZY, GUARD, FIXTURE, RESTING = (Path(a).resolve() for a in arguments)
CLEAN = "tree_clean" if LINUX else "group_clean"
OTHER = "group_clean" if LINUX else "tree_clean"
SECRET = "s3cret-value"
# What the application's own environment holds in these tests. Empty where the system's loader would use it.
PLANTED = {"FW_SENTINEL": SECRET, "LD_PRELOAD": "", "LD_LIBRARY_PATH": "/nonexistent/" + SECRET,
           "DYLD_INSERT_LIBRARIES": "", "DYLD_LIBRARY_PATH": "/nonexistent/" + SECRET}
# The rest of the caller's environment stays out, but the run has to be on the Eio backend that was asked for.
BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}
failures, count, backends = [], 0, set()


def case(name, runs=True, why=""):
    def register(function):
        if only not in name:
            return
        if not runs:
            print("NOT RUN", name, f"({why})", flush=True)
            return
        began = time.monotonic()
        try:
            function()
            gone()
            left = os.listdir(work)
            assert not left, ("left in the work directory", left)
            print("PASS", name, f"{time.monotonic() - began:.1f} s", flush=True)
        except Exception as error:  # any failure of one case
            failures.append(name)
            print("FAIL", name, repr(error)[:900], flush=True)
            sweep()
            for entry in work.iterdir():
                discard(entry)
    return register


def processes():
    """The processes of this test but itself and the probe, as {pid: command line}."""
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
    return {pid: command for pid, command in found.items() if base.name in command
            and not command.startswith((str(PROBE), str(LAZY)))}


def sweep():
    for pid in processes():
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def gone(within=0.0):
    until = time.monotonic() + within
    while left := processes():
        assert time.monotonic() < until, ("left running", left)
        time.sleep(0.01)


def discard(tree):
    for directory, _, _ in os.walk(tree):
        os.chmod(directory, 0o700)
    shutil.rmtree(tree)


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def fresh(name):
    global count
    count += 1
    return base / f"{count}-{name}"


def directory(name="directory"):
    path = fresh(name)
    path.mkdir(mode=0o700)
    return path


def place(content, name="tool", mode=0o500, parent=None):
    path = (parent or directory()) / name
    path.write_bytes(content if isinstance(content, bytes) else Path(content).read_bytes())
    path.chmod(mode)
    return path


def tag():
    """Unique to one program: the last argument that a fixture and its descendants keep."""
    return fresh("tag").name + "-" + base.name


def program(name="tool", args=2, effectful=False, exits=(0,), stdin=1 << 20, stdout=1 << 20, stderr=65536, cpu=20,
            idle=5000, total=10000, runs=4, environment=None, path=None, listed=True):
    return {"name": name, "args": args, "effectful": effectful, "exits": list(exits), "stdin": stdin, "stdout": stdout,
            "stderr": stderr, "cpu": cpu, "idle": idle, "total": total, "runs": runs, "environment": environment or {},
            "path": str(path or tool), "listed": listed}


def stand_in(body):
    """A guard whose probe is clean and whose --run does as [body] says."""
    return place(f"""#!{sys.executable} -BES
import os, signal, subprocess, sys, time
signal.alarm(25)
if sys.argv[1] == "--probe":
    os.write(4, b"v1 probe {CLEAN}\\n")
    sys.exit(0)
def ready(): os.write(4, b"R")
def frame():
    data = b""
    while len(data) < 12 or len(data) < int.from_bytes(data[8:12], "big"):
        more = os.read(3, 65536)
        if not more: sys.exit(15)
        data += more
    return data
def child(code, **more): return subprocess.Popen([sys.executable, "-c", code, sys.argv[0]], stdin=subprocess.DEVNULL, **more)
def record(text="v1 exited 0 alone ended {CLEAN}"): os.write(4, text.encode() + b"\\n")
{body}
""".encode(), "guard")


class Runner:
    """One run_probe."""

    def __init__(self, *programs, guard=None, environment="development", runs_as=None, cap=16, observer_raises=False, observer_waits=False, files=None,
                 starve=None, clock=None, second_look=None, probe=None, **variables):
        guard = guard or real_guard
        file = "framework.process.programs.v1\n" + "".join(
            f"program={p['name']} path={p['path']} sha256={digest(p['path'])}\n"
            for p in sorted(programs, key=lambda p: p["name"]) if p["listed"])
        self.config = fresh("config")
        self.config.write_text(json.dumps({
            "programs": programs, "guard": str(guard), "sha256": digest(guard), "work": str(work),
            "file": str(place(file.encode(), "programs.txt", 0o600)), "environment": environment,
            "runs_as": runs_as or environment, "cap": cap, "observer_raises": observer_raises,
            "observer_waits": observer_waits, "starve": starve, "clock": str(clock) if clock else None,
            "second_look": second_look}))
        self.any, self.killed = programs[0]["name"], False
        few = ["/bin/sh", "-c", f'ulimit -S -n {files}; exec "$0" "$@"'] if files else []
        self.child = subprocess.Popen([*few, probe or PROBE, self.config], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, text=True, bufsize=1,
                                      env={"PATH": "/usr/bin:/bin", **BACKEND, **variables})
        self.lines, self.seen, self.next, self.ends = queue.Queue(), [], 0, []
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.child.stdout:
            self.lines.put((time.monotonic(), line))
        self.lines.put((time.monotonic(), ""))

    def __enter__(self):
        first = self.take("states")
        self.states = first["states"]
        backends.add(first["backend"])
        return self

    def __exit__(self, kind, *_):
        if self.child.poll() is None and kind:
            self.child.kill()
        if self.child.stdin and not self.child.stdin.closed:
            self.child.stdin.close()
        self.child.wait(timeout=60)
        self.reader.join(timeout=10)
        err = self.child.stderr.read()
        self.child.stderr.close()
        self.child.stdout.close()
        if not kind and not self.killed:
            assert (self.child.returncode, err) == (0, ""), (self.child.returncode, err)

    def take(self, key, value=None, within=30):
        """The next line that has [key] (as [value]); the others are kept."""
        until = time.monotonic() + within
        for i, line in enumerate(self.seen):
            if key in line and value in (None, line[key]):
                return self.seen.pop(i)
        while True:
            at, line = self.lines.get(timeout=max(0.01, until - time.monotonic()))
            assert line, ("the probe ended", key, self.child.wait(10), self.child.stderr.read()[-600:])
            answer = {**json.loads(line), "at": at}
            if "ended" in answer:
                self.ends.append(answer)
            if key in answer and value in (None, answer[key]):
                return answer
            self.seen.append(answer)

    def tell(self, **command):
        self.child.stdin.write(json.dumps(command) + "\n")
        self.child.stdin.flush()

    def start(self, name, *args, **more):
        self.next += 1
        self.tell(id=self.next, run=name, args=[str(a) for a in args], **more)
        return self.next, time.monotonic()

    def result(self, started, within=30):
        number, began = started
        answer = self.take("id", number, within)
        answer["took"] = answer["at"] - began
        return answer

    def run(self, name, *args, **more):
        return self.result(self.start(name, *args, **more))

    def slots(self, name="tool"):
        self.tell(slots=name)
        answer = self.take("program")
        return answer["program"], answer["process"]

    def ended(self):
        """The one record of the observer."""
        end = self.take("ended")
        self.ends.remove(end)
        assert set(end) == {"ended", "outcome", "cleanup", "at"}, end
        return end["ended"], end["outcome"], end["cleanup"]

    def kill(self):
        """The application dies without a word."""
        self.child.kill()
        self.child.wait(timeout=10)
        self.killed = True


def finish(run, *left):
    """Ends the probe in order and checks its last words."""
    run.child.stdin.close()
    assert run.take("left")["left"] == 0, "descriptors left open"
    assert not run.seen, ("something was not expected", run.seen)


def output(answer):
    assert "ok" in answer, answer
    assert answer["ok"]["cleanup"] == CLEAN, answer
    return bytes.fromhex(answer["ok"]["stdout"])


def running(text, within=10):
    """Waits for the process whose command line holds [text]."""
    until = time.monotonic() + within
    while time.monotonic() < until:
        for pid, command in processes().items():
            if text in command:
                return pid
        time.sleep(0.01)
    raise AssertionError(("never seen", text))


def aged(*paths):
    """Startup need not wait for them."""
    time.sleep(max(0.0, max(path.stat().st_ctime for path in paths) + 1.05 - time.time()))


def soon(took, least, most):
    assert least <= took <= most, (took, least, most)


base = Path(tempfile.mkdtemp(prefix="fw-process-run-")).resolve()
work = directory("work")
real_guard = place(GUARD, "guard")
tool = place(FIXTURE)
resting = place(RESTING, "guard")
damaged = place((b"\x7fELF" if LINUX else bytes.fromhex("cffaedfe0c000001")) + b"\0" * 64)
aged(real_guard, tool, resting, damaged)


# --- Every row of the error table, for both effects ---

BEFORE, AFTER = "before the start", "after the start"


def one(p, *args, guard=None, scope=None, runs_as=None, disturb=None, first=None, **more):
    with Runner(p, guard=guard, runs_as=runs_as) as run:
        if first:
            other = run.start("tool", *first)
            running(first[1])
        started = run.start("tool", *args, scope=scope, **more)
        if disturb:
            disturb()
        answer = run.result(started)
        if first:
            run.tell(cancel=other[0])
            run.result(other)
            run.take("ended")
        ended = run.ended() if any("ended" in line for line in run.seen) else None
        held = run.slots()
        finish(run)
        return answer, ended, held


def killed_guard(program_tag):
    running(program_tag)
    os.kill(running("--run"), signal.SIGKILL)
    time.sleep(0.1)
    sweep()


def no_record(effectful):
    name = tag()
    return one(program(effectful=effectful), "silent", name, disturb=lambda: killed_guard(name))


# (the row, its error, when, the case as a function of the effect)
ROWS = [
    ("not registered", "program_unknown", BEFORE, lambda e: one(program(effectful=e), "echo", tag(), copy=True)),
    ("not configured", "program_disabled:not_configured", BEFORE, lambda e: one(program(effectful=e, listed=False), "echo", tag())),
    ("no slot", "overloaded", BEFORE, lambda e: one(program(effectful=e, runs=1), "echo", tag(), first=("silent", tag()))),
    ("argument", "argument_refused", BEFORE, lambda e: one(program(effectful=e), "echo", "a\nb")),
    ("input", "input_too_large", BEFORE, lambda e: one(program(effectful=e, stdin=10), "cat", tag(), stdin_bytes=11)),
    ("no grant", "grant_required", BEFORE, lambda e: one(program(effectful=e), "echo", tag(), runs_as="production")),
    ("another grant", "grant_refused", BEFORE, lambda e: one(program(effectful=e), "echo", tag(), scope={"declared": ["other"]})),
    ("guard", "guard_broken", BEFORE, lambda e: one(program(effectful=e), "echo", tag(), guard=stand_in("sys.exit(14)"))),
    ("execution", "start_failed", "nothing ran", lambda e: one(program(effectful=e, path=damaged), "echo", tag())),
    ("exit status", "exit_refused", AFTER, lambda e: one(program(args=3, effectful=e), "exit", tag(), 3)),
    ("signal", "signaled", AFTER, lambda e: one(program(args=3, effectful=e), "signal", tag(), 15)),
    ("idle", "timeout:idle", AFTER, lambda e: one(program(effectful=e, idle=300), "silent", tag())),
    ("total", "timeout:total", AFTER, lambda e: one(program(effectful=e, total=400), "slow", tag())),
    ("output", "output_too_large", AFTER, lambda e: one(program(args=4, effectful=e, stdout=1000), "fill", tag(), 1001, 0)),
    ("descendant", "left_children", AFTER, lambda e: one(program(args=4, effectful=e), "tree", tag(), "exit", "child")),
]


@case("every row of the error table")
def _():
    wrong = []
    rows = [(name, effectful, act, "outcome_unknown" if effectful and when == AFTER else error,
             None if when == BEFORE else CLEAN, (0, 0))
            for name, error, when, act in ROWS for effectful in (False, True)]
    # No record, whatever the effect: the program is disabled and keeps its slot.
    rows += [("no record", effectful, no_record, "cleanup_unconfirmed", "none", (1, 1)) for effectful in (False, True)]
    for name, effectful, act, code, clean, slots in rows:
        ended = None if clean is None else ("tool", code, None if clean == "none" else clean)
        try:
            got = act(effectful)
            got = (got[0].get("error"), *got[1:])
        except Exception as error:  # the other rows still count
            got = repr(error)[:80]
            sweep()
        if got != (code, ended, slots):
            wrong.append((name, "effectful" if effectful else "read-only", got, "expected", (code, ended, slots)))
    for row in wrong:
        print("  ", *row)
    assert not wrong, f"{len(wrong)} rows are wrong"


@case("a completed run")
def _():
    for effectful in (False, True):
        with Runner(program(args=3, effectful=effectful, exits=(0, 3))) as run:
            name = tag()
            answer = run.run("tool", "exit", name, 3)
            assert "ok" in answer, answer
            assert (answer["ok"]["exit"], answer["ok"]["cleanup"]) == (3, CLEAN) and answer["ok"]["ms"] < 3000, answer
            assert run.ended() == ("tool", "ok", CLEAN)
            assert run.slots() == (0, 0)
            finish(run)


# The status is told to the caller of a Read_only program, never to the observer.
@case("the refused status")
def _():
    answer, ended, _ = one(program(args=3), "exit", tag(), 77)
    assert (answer["error"], answer["status"]) == ("exit_refused", 77) and ended[1] == "exit_refused"


# --- Cancellation: of the calling fiber, and of the switch that it runs in ---

def cancelled(p, args, wait, guard=None, within=1.5, least=0.0, **more):
    """Cancels a run once [wait] has returned, for both ways, and gives what the observer was told."""
    told = []
    for way in ("fiber", "switch"):
        with Runner(p, guard=guard) as run:
            name = tag()
            started = run.start("tool", *[name if a is None else a for a in args], way=way, **more)
            wait(name)
            asked = time.monotonic()
            run.tell(cancel=started[0])
            answer = run.result(started)
            # Everything has ended when the caller goes on, not some time later.
            left = processes()
            assert not left, ("still running after the answer", way, left)
            assert answer.get("raised") == "cancelled", (way, answer)
            soon(answer["at"] - asked, least, within)
            told.append(run.ended() if any("ended" in line for line in run.seen) else None)
            assert run.slots() == (0, 0), way
            finish(run)
    assert told[0] == told[1], told
    return told[0]


@case("cancelled before the start: nothing ran and nobody is told")
def _():
    frame = fresh("frame")
    guard = stand_in(f"time.sleep(4); ready(); frame(); open({str(frame)!r}, 'w'); record()")
    for effectful in (False, True):
        assert cancelled(program(effectful=effectful), ["echo", "x"], lambda _: running("--run"), guard=guard) is None
    assert not frame.exists()


@case("cancelled while the program runs, during its input and during its output")
def _():
    for effectful, outcome in ((False, "cancelled"), (True, "outcome_unknown")):
        for args, more in ((["silent", None], {}), (["silent", None], {"stdin_bytes": 1 << 20}), (["slow", None], {}),
                           (["tree", None, "stay", "child", "child"], {})):
            p = program(args=len(args), effectful=effectful)
            assert cancelled(p, args, running, **more) == ("tool", outcome, CLEAN), (args, more, effectful)


@case("the caller's cancellation does not hide how the program ended")
def _():
    # The guard stands still for 3 s after the program's end, and the cancellation comes in that time.
    def in_the_cleanup(name):
        running("--run")
        time.sleep(1)
        left = processes().values()
        assert left and not [command for command in left if name in command], ("the guard did not stand still", left)
    ended = cancelled(program(args=3, effectful=True), ["exit", None, 0], in_the_cleanup, guard=resting, within=4, least=1)
    assert ended == ("tool", "ok", CLEAN), ended


@case("a stop needs no end of the control stream")
def _():
    # Another child has inherited every pipe, so closing them would tell the guard nothing.
    with Runner(program()) as run:
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        run.tell(leak=True)
        other = run.take("leaked")
        assert other["pipes"] >= 4, other
        try:
            asked = time.monotonic()
            run.tell(cancel=started[0])
            answer = run.result(started)
            soon(answer["at"] - asked, 0, 1.5)
            gone()
            # The input's end is lost to that child, the outputs' ends are not.
            assert run.ended() == ("tool", "cancelled", CLEAN)
        finally:
            os.kill(other["leaked"], signal.SIGKILL)
        finish(run)


# --- Bounds ---

def broken(body, *args, expected="cleanup_unconfirmed", least=0.0, most=2.0, p=None, **more):
    """A run with a stand-in guard. Afterwards the program is disabled if something may be left."""
    with Runner(p or program(), guard=body if isinstance(body, Path) else stand_in(body)) as run:
        answer = run.run("tool", *(args or ("echo", "x")), **more)
        assert answer.get("error") == expected, (body, answer)
        soon(answer["took"], least, most)
        unconfirmed = expected == "cleanup_unconfirmed"
        ended = run.ended() if any("ended" in line for line in run.seen) else None
        assert ended == (("tool", expected, None) if unconfirmed else None), (body, ended)
        assert run.slots() == ((1, 1) if unconfirmed else (0, 0)), body
        again = run.run("tool", "echo", "x")
        assert again["error"] == ("program_disabled:cleanup_unconfirmed" if unconfirmed else expected), (body, again)
        assert run.slots() == ((1, 1) if unconfirmed else (0, 0)), body
        finish(run)
    gone(5)  # the stand-in's own child


@case("a guard that is not ready")
def _():
    broken("sys.exit(0)", expected="guard_broken")
    for number in (signal.SIGTERM, signal.SIGKILL):
        broken(f"os.kill(os.getpid(), {int(number)})", expected="guard_broken")
    broken('os.write(4, b"X"); time.sleep(20)', expected="guard_broken")
    broken('record(); time.sleep(20)', expected="guard_broken")
    with Runner(program(), guard=stand_in("time.sleep(20)")) as run:
        answer = run.run("tool", "echo", "x")
        assert answer["error"] == "guard_broken", answer
        soon(answer["took"], 4.9, 6.5)
        assert run.slots() == (0, 0)
        finish(run)


@case("a guard that does not take the frame")
def _():
    # More than a pipe takes: 64 KiB of arguments and some environment.
    def large(): return program(total=600000, idle=600000, environment={name: "e" * 4000 for name in "ABC"})
    broken("ready(); time.sleep(20)", *["a" * 60000, "b"], least=4.9, most=6.5, p=large())
    broken("ready(); sys.exit(0)", *["a" * 60000, "b"], p=large())
    # The first byte cannot be written. The run counts as started all the same.
    broken("os.close(3); ready(); time.sleep(20)")


@case("a guard that does not answer a stop")
def _():
    broken("ready(); frame(); time.sleep(20)", p=program(total=300), least=7.2, most=9)
    # The real one, stopped: the program is left on macOS, which the answer says.
    with Runner(program(total=1000)) as run:
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        os.kill(running("--run"), signal.SIGSTOP)
        answer = run.result(started)
        assert answer["error"] == "cleanup_unconfirmed", answer
        soon(answer["took"], 7.9, 10)
        assert run.ended() == ("tool", "cleanup_unconfirmed", None)
        sweep()
        gone(2)
        finish(run)


@case("a cancelled caller of a guard that does not answer")
def _():
    # The caller learns nothing but the cancellation, so the record has to say it.
    guard = stand_in("ready(); frame(); time.sleep(20)")
    with Runner(program(), guard=guard) as run:
        started = run.start("tool", "echo", "x")
        running("--run")
        time.sleep(0.5)
        run.tell(cancel=started[0])
        answer = run.result(started)
        assert answer["raised"] == "cancelled", answer
        soon(answer["took"], 7.3, 9)
        assert run.ended() == ("tool", "cleanup_unconfirmed", None) and run.slots() == (1, 1)
        assert run.run("tool", "echo", "x")["error"] == "program_disabled:cleanup_unconfirmed"
        finish(run)


@case("only one complete record with status 0 counts")
def _():
    good = f"v1 exited 0 alone ended {CLEAN}"
    told = stand_in("ready(); record(frame().split(b'record:')[1].decode().replace('|', chr(10)))")
    aged(told)
    for text in ("", "v1", good[:-1], good + " ", " " + good, good.replace("v1", "v2"), good.replace("ended", "asleep"),
                 good.replace("alone", "many"), good.replace(CLEAN, OTHER), good.replace(CLEAN, "unconfirmed"),
                 good.replace(" 0 ", " 00 "), good.replace(" 0 ", " +0 "), good.replace(" 0 ", " 256 "),
                 good.replace(" 0 ", " -1 "), good.replace(" 0 ", " 0x0 "), good.replace("exited 0", "signaled 0"),
                 good.replace("exited 0", "signaled 128"), good.replace("exited 0", "exec_failed 0"),
                 good.replace("exited 0 alone", "exec_failed children"), good + "|" + good, "x" * 200):
        broken(told, "echo", "record:" + text)
    with Runner(program(), guard=told) as run:  # the control
        assert "ok" in run.run("tool", "echo", "record:" + good)
        run.take("ended")
        finish(run)
    broken("ready(); frame()")                               # no record at all
    broken("ready(); frame(); record(); os.write(4, b'v')")  # one byte more
    broken("ready(); frame(); record(); sys.exit(1)")
    broken("ready(); frame(); record(); os.kill(os.getpid(), 9)")
    # A stop that nobody asked for.
    broken(f'ready(); frame(); record("v1 exited 0 alone stopped {CLEAN}")')


@case("the end of the report and the end of the guard, at most 1 s apart")
def _():
    broken("ready(); frame(); record(); os.close(4); time.sleep(20)", least=0.9, most=2.5)
    broken("ready(); frame(); record(); child('import time; time.sleep(3)', pass_fds=[4])", least=0.9, most=2.5)


@case("an output that stays open after the guard's end")
def _():
    # Its writer may be a process that left the tree.
    for stream, sound in (("stdout", "silent"), ("stderr", "silent"), ("stdout", "loud")):
        code = "import time; time.sleep(3)" if sound == "silent" else \
            "import os, time; until = time.time() + 3\nwhile time.time() < until: os.write(1, b'x' * 65536)"
        other = "stderr" if stream == "stdout" else "stdout"
        broken(f"ready(); frame(); child({code!r}, {other}=subprocess.DEVNULL); record()",
               p=program(stdout=16 << 20), least=0.4, most=2.5)


# --- Data ---

@case("full pipes in every direction")
def _():
    size = 1 << 20
    sent = hashlib.sha256(b"i" * size).hexdigest()
    with Runner(program(args=4, stdin=size, stdout=size, stderr=65536)) as run:
        answer = run.run("tool", "fill", tag(), size, 65536)
        assert answer["ok"]["stdout"] == {"bytes": size, "sha256": hashlib.sha256(b"o" * size).hexdigest()}, answer
        assert answer["ok"]["stderr"] == {"bytes": 65536, "sha256": hashlib.sha256(b"e" * 65536).hexdigest()}, answer
        answer = run.run("tool", "cat", tag(), "x", "x", stdin_bytes=size)
        assert answer["ok"]["stdout"] == {"bytes": size, "sha256": sent}, answer
        # The program takes nothing of its input, or closes it early: that is its own affair.
        assert output(run.run("tool", "exit", tag(), 0, "x", stdin_bytes=size)) == b""
        assert output(run.run("tool", "early", tag(), 10, "x", stdin_bytes=size)) == b"done"
        run.ends.clear()
        run.seen.clear()
        finish(run)


@case("output limits are exact")
def _():
    for out, err, fits in ((1000, 0, True), (1001, 0, False), (0, 500, True), (0, 501, False), (1000, 500, True),
                           (300000, 0, False)):
        answer, ended, held = one(program(args=4, stdout=1000, stderr=500), "fill", tag(), out, err)
        if fits:
            assert output(answer) == b"o" * out and bytes.fromhex(answer["ok"]["stderr"]) == b"e" * err, answer
        else:
            assert (answer["error"], ended, held) == ("output_too_large", ("tool", "output_too_large", CLEAN), (0, 0)), answer
    for limit, size in ((0, 0), (0, 1)):
        answer = one(program(args=4, stdout=limit), "fill", tag(), size, 0)[0]
        assert ("ok" in answer) == (size == 0), answer
    # A program that goes on is stopped at once.
    answer = one(program(args=5, stdout=1000, idle=60000, total=60000), "fill", tag(), 1001, 0, "stay")[0]
    assert answer["error"] == "output_too_large" and answer["took"] < 2, answer


@case("what the program gets")
def _():
    with Runner(program(args=3, environment={"LANG": "C", "TOOL_MODE": "x y"}), **PLANTED) as run:
        name = tag()
        # No shell and no quoting on the way: each value is one argument, byte for byte.
        for given in ("a word", "'\"`id`$(id)${HOME};|&<>*?[a]{b}~!#\\", "$HOME", "* ?",
                      "\u0645\u06cc\u200c\u062e \U0001f642 e\u0301"):
            got, words = output(run.run("tool", "echo", name, given)), []
            while got:
                size = int.from_bytes(got[:4], "big")
                words.append(got[4:4 + size].decode())
                got = got[4 + size:]
            assert words == ["tool", "echo", name, given], words
        # Without a terminator in the template no value can become an option, and nothing starts.
        run.seen.clear()
        for given in ("--x=1", "-"):
            assert run.run("tool", "echo", name, given)["error"] == "argument_refused", given
        assert not run.seen, run.seen
        assert output(run.run("tool", "environment", name, "x")) == b"LANG=C\0TOOL_MODE=x y\0"
        # The largest declaration and values: 64 KiB of arguments and 16 KiB of environment.
        large = 65536 - len(name) - 16
        run.seen.clear()
        assert output(run.run("tool", "environment", name, "a" * large))
        assert output(run.run("tool", "descriptors", name, "x")).split() == [b"0", b"1", b"2"]
        # Each number of the frame in its place. Linux only has the address space limit.
        limits = dict(line.split(b" ", 1) for line in output(run.run("tool", "state", name, "x")).splitlines() if b" " in line)
        assert [limits[key] for key in (b"cpu", b"file", b"files")] == [b"20 20", b"0 0", b"64 64"], limits
        assert limits.get(b"address") == (b"1073741824 1073741824" if LINUX else None), limits
        run.seen.clear()
        finish(run)


@case("progress of the input counts against the idle time")
def _():
    # 512 KiB, 16 KiB each 40 ms: 1.3 s without a byte of output.
    with Runner(program(args=4, idle=600)) as run:
        answer = run.run("tool", "sip", tag(), 16384, 40, stdin_bytes=512 * 1024)
        assert output(answer) == str(512 * 1024).encode() and answer["took"] > 1.2, answer
        assert run.run("tool", "sip", tag(), 16384, 5000, stdin_bytes=512 * 1024)["error"] == "timeout:idle"
        run.seen.clear()
        finish(run)


@case("the idle limit of a program that never reads its input")
def _():
    # The pipe takes a part of the input at the start, and nothing after that is progress.
    with Runner(program(idle=500)) as run:
        for size in (0, 16384, 40000, 70000, 200000, 1 << 20):
            answer = run.run("tool", "silent", tag(), stdin_bytes=size)
            assert answer["error"] == "timeout:idle", (size, answer)
            soon(answer["took"], 0.5, 0.85)
        run.seen.clear()
        finish(run)


@case("a slow and silent cleanup is not an idle program")
def _():
    # The guard stands still for 3 s after the program's end, and both limits pass meanwhile.
    for p in (program(args=3, idle=500), program(args=3, idle=500, effectful=True), program(args=3, idle=60000, total=1000)):
        answer, ended, held = one(p, "exit", tag(), 0, guard=resting)
        assert output(answer) == b"" and answer["ok"]["ms"] >= 2900, ("the guard did not stand still", answer)
        assert (ended, held) == (("tool", "ok", CLEAN), (0, 0))
    answer = one(program(args=3, idle=500, exits=(0, 1)), "exit", tag(), 2, guard=resting)[0]
    assert answer["error"] == "exit_refused" and answer["took"] >= 2.9, answer


@case("a held domain does not lose output or invent a time limit")
def _():
    # The last bytes come after the guard's end, while the domain is held past the 0.5 s for the outputs.
    for stream, other in (("stdout", "stderr"), ("stderr", "stdout")):
        at = fresh("at")
        number = 1 if stream == "stdout" else 2
        code = f"import os, time; time.sleep(.1); open({str(at)!r}, 'w'); time.sleep(.4); os.write({number}, b'late')"
        guard = stand_in(f"ready(); frame(); child({code!r}, {other}=subprocess.DEVNULL); record()")
        with Runner(program(), guard=guard) as run:
            run.tell(hold=[1000], after=str(at))
            answer = run.run("tool", "echo", "x")
            assert "ok" in answer and bytes.fromhex(answer["ok"][stream]) == b"late", (stream, answer)
            run.take("held")
            run.take("ended")
            finish(run)
    # A program that writes all the time is not idle because nobody could read, nor one that ended in time late.
    for p, args, wanted in ((program(idle=600, total=2500), ["slow"], "timeout:total"),
                            (program(args=4, idle=5000, total=900), ["linger", None, 400, 0], None),
                            (program(args=4, idle=700, total=5000), ["linger", None, 500, 0], None)):
        at = fresh("at")
        with Runner(p) as run:
            name = tag()
            run.tell(hold=[1200], after=str(at))
            started = run.start("tool", *([args[0], name] if len(args) == 1 else [name if a is None else a for a in args]))
            running(name)
            at.touch()
            answer = run.result(started)
            assert answer.get("error") == wanted, (args, answer)
            run.take("held")
            run.take("ended")
            finish(run)


@case("a domain that is held again and again")
def _():
    # The program writes each 50 ms, so it is never idle; the total limit still ends it.
    for mode, more, wanted in (("slow", [], "timeout:total"), ("slow", ["errors"], "timeout:total"),
                               ("silent", [], "timeout:idle")):
        at = fresh("at")
        with Runner(program(args=2 + len(more), idle=500, total=4000)) as run:
            name = tag()
            run.tell(hold=[600] * 5, after=str(at))
            started = run.start("tool", mode, name, *more)
            running(name)
            at.touch()
            answer = run.result(started)
            assert answer.get("error") == wanted, (mode, more, answer)
            run.take("held")
            run.seen.clear()
            finish(run)
    # 512 KiB of input, of which the program takes 16 KiB each 40 ms.
    at = fresh("at")
    with Runner(program(args=4, idle=500)) as run:
        name = tag()
        run.tell(hold=[600] * 2, after=str(at))
        started = run.start("tool", "sip", name, 16384, 40, stdin_bytes=512 * 1024)
        running(name)
        at.touch()
        assert output(run.result(started)) == str(512 * 1024).encode()
        run.take("held")
        run.seen.clear()
        finish(run)


@case("a domain held right after the start does not cut the frame")
def _():
    # The guard waits 3 s for the rest of a frame. The hold begins as soon as the engine lets another fiber run.
    with Runner(program(), second_look=3300) as run:
        answer = run.run("tool", "echo", tag())
        assert "ok" in answer and answer["took"] > 3.2, answer
        run.take("ended")
        assert "ok" in run.run("tool", "echo", tag())
        run.take("ended")
        finish(run)


@case("a guard's answer that arrived while the domain was held counts")
def _():
    # Two holds: the second falls into the time that the engine takes to look around after the first.
    for body, hold in ((f"open(AT, 'w'); time.sleep(.2); ready(); frame(); record()", [5400, 300]),
                       (f"ready(); frame(); open(AT, 'w'); time.sleep(.2); record(); os.close(4); time.sleep(.3)", [1800, 300]),
                       # The report has ended before the hold, so the 1 s for the guard's exit passes in it.
                       (f"ready(); frame(); record(); os.close(4); time.sleep(.3); open(AT, 'w'); time.sleep(.2)", [1500])):
        # Eio serves one timer that is due in each round, before it looks at any descriptor.
        for timers in (0, 3000):
            at = fresh("at")
            with Runner(program(idle=60000, total=60000), guard=stand_in(f"AT = {str(at)!r}\n" + body)) as run:
                run.tell(hold=hold, after=str(at), timers=timers)
                answer = run.run("tool", "echo", "x")
                assert "ok" in answer, (timers, answer, run.states, body)
                run.take("held")
                run.seen.clear()
                finish(run)


# A timer that is always due ("busy") keeps Eio from its descriptors. LAZY has the waits of io_uring on every system.
WAITS = (("as they are", PROBE), ("as with io_uring", LAZY))


@case("before the idle limit the engine looks 20 times, for at most 0.1 s each")
def _():
    # Each look takes its whole 0.1 s. The program writes each 50 ms, and what it wrote before that time makes the
    # engine look twice: 0.5 s and two times 2 s, until about 4.5 s after the start.
    for waits, probe in WAITS:
        # Eio gets to the output within the looks, so the program is not idle.
        at = fresh("at")
        with Runner(program(idle=500, total=5000), probe=probe) as run:
            name = tag()
            run.tell(busy=3500, after=str(at))
            started = run.start("tool", "slow", name)
            running(name)
            at.touch()
            answer = run.result(started)
            assert answer.get("error") == "timeout:total", (waits, answer)
            run.take("was busy")
            run.take("ended")
            finish(run)
        # Eio does not, and the guard is asked to stop long before the timers end. The answer needs Eio and comes after.
        at, stopped = fresh("at"), fresh("stopped")
        guard = stand_in(f"""import select
ready(); frame(); open({str(at)!r}, "w").write(str(time.monotonic()))
while not select.select([3], [], [], .05)[0]: os.write(1, b"x")
open({str(stopped)!r}, "w").write(str(time.monotonic()))
assert os.read(3, 9) == bytes(1)
record("v1 signaled 9 alone stopped {CLEAN}")""")
        with Runner(program(idle=500, total=20000), guard=guard, probe=probe) as run:
            run.tell(busy=9000, after=str(at))
            answer = run.run("tool", "echo", "x")
            assert answer.get("error") == "timeout:idle", (waits, answer)
            after = float(stopped.read_text()) - float(at.read_text())
            assert 2 <= after < 7.5, (waits, "the stop came after", after)
            print(f"    waits {waits}: stopped after {after:.2f} s, answered after {answer['took']:.2f} s", flush=True)
            run.take("was busy")
            run.take("ended")
            finish(run)
    # The number itself: without any output there is one idle limit, and nothing else in the engine waits so shortly.
    guard = stand_in(f'ready(); frame(); os.read(3, 1); record("v1 signaled 9 alone stopped {CLEAN}")')
    with Runner(program(idle=300), guard=guard) as run:
        assert run.run("tool", "echo", "x")["error"] == "timeout:idle"
        run.tell(slots="tool")
        waits = run.take("program")["waits"]
        assert waits == 20, waits
        run.take("ended")
        finish(run)


@case("a stop is sent on time, after the rest of the frame, whatever the timers of other fibers do")
def _():
    # The frame is larger than its pipe, and the guard reads the rest of it only after the total limit.
    for waits, probe in WAITS:
        at, stopped = fresh("at"), fresh("stopped")
        guard = stand_in(f"""ready(); data = os.read(3, 12); size = int.from_bytes(data[8:12], "big")
open({str(at)!r}, "w").write(str(time.monotonic())); time.sleep(2)
while len(data) <= size: data += os.read(3, 65536)
open({str(stopped)!r}, "w").write(str(time.monotonic()))
assert size > 70000 and len(data) == size + 1 and data[-1] == 0
record("v1 signaled 9 alone stopped {CLEAN}")""")
        large = {f"V{i}": "v" * 1000 for i in range(15)}
        with Runner(program(idle=60000, total=1000, environment=large), guard=guard, probe=probe) as run:
            run.tell(busy=6000, after=str(at))
            answer = run.run("tool", "echo", "x" * 64000)
            assert answer.get("error") == "timeout:total", (waits, answer)
            after = float(stopped.read_text()) - float(at.read_text())
            assert 2 <= after < 4.5, (waits, "the stop came after", after)
            run.take("was busy")
            run.take("ended")
            finish(run)


@case("a guard's answer to a stop is not lost to the timers of other fibers")
def _():
    # The idle limit comes after 0.5 s, the guard answers 3 s later, and the 7 s for it pass while the domain is held.
    at = fresh("at")
    with Runner(program(idle=500, total=60000), guard=resting) as run:
        name = tag()
        run.tell(hold=[7600], after=str(at), timers=3000)
        started = run.start("tool", "silent", name)
        # The child can disappear before the first process listing. Observe
        # the guard instead, then confirm it is still in the three-second
        # cleanup window, just as in the cancellation-during-cleanup case.
        guard_pid = running("--run")
        time.sleep(1)
        left = processes()
        assert guard_pid in left and not any(name in command for command in left.values()), "outside guard cleanup"
        at.touch()
        answer = run.result(started)
        assert answer.get("error") == "timeout:idle" and answer["took"] > 8, answer
        assert run.ended() == ("tool", "timeout:idle", CLEAN) and run.slots() == (0, 0)
        run.take("held")
        assert "ok" in run.run("tool", "echo", tag())
        run.seen.clear()
        finish(run)


# --- Slots ---

@case("slots of a program and of the process")
def _():
    two = [program(runs=2), program("other", runs=2)]
    with Runner(*two, cap=3) as run:
        names = [tag() for _ in range(3)]
        held = [run.start("tool", "silent", name) for name in names[:2]]
        answer = run.run("tool", "silent", tag())
        assert answer["error"] == "overloaded" and answer["took"] < 0.5, answer
        held.append(run.start("other", "silent", names[2]))
        assert run.run("other", "silent", tag())["error"] == "overloaded"  # the cap of the process
        assert run.slots() == (2, 3) and run.slots("other") == (1, 3)
        for name in names:
            running(name)
        for started in held:
            run.tell(cancel=started[0])
            run.result(started)
            run.take("ended")
        assert run.slots() == (0, 0)
        assert "ok" in run.run("tool", "echo", tag())
        run.take("ended")
        finish(run)


@case("slots that are not given back")
def _():
    # The guard names the runs that it will not account for.
    guard = stand_in("ready(); data = frame(); time.sleep(.3)\nif b'lose' not in data: record()")
    with Runner(program(runs=3), program("other"), guard=guard, cap=4) as run:
        lost = [run.start("tool", "lose", str(i)) for i in range(3)]
        assert [run.result(started)["error"] for started in lost] == ["cleanup_unconfirmed"] * 3
        assert [run.ended()[1] for _ in lost] == ["cleanup_unconfirmed"] * 3
        assert run.slots() == (3, 1), "one of them counts for the process"
        assert run.run("tool", "echo", "x")["error"] == "program_disabled:cleanup_unconfirmed"
        others = [run.start("other", "echo", str(i)) for i in range(4)]
        answers = sorted("ok" if "ok" in run.result(started) else "overloaded" for started in others)
        assert answers == ["ok", "ok", "ok", "overloaded"], answers
        assert run.slots("other") == (0, 1)
        run.seen.clear()
        finish(run)


@case("many runs at once, also from other domains")
def _():
    with Runner(program(args=2, runs=16), cap=16) as run:
        many = [(name := tag(), run.start("tool", "echo", name, way="domain" if i % 4 == 0 else "fiber")) for i in range(16)]
        for name, started in many:
            assert name.encode() in output(run.result(started)), name
        assert run.slots() == (0, 0)
        run.seen.clear()
        assert len(run.ends) == 16, run.ends
        finish(run)


# --- The second check, immediately before the start ---

def between(act, wanted, **more):
    """[act] happens after the admission and before the guard is ready."""
    asked, go, frame = fresh("asked"), fresh("go"), fresh("frame")
    guard = stand_in(f"open({str(asked)!r}, 'w')\nwhile not os.path.exists({str(go)!r}): time.sleep(.01)\n"
                     f"ready(); frame(); open({str(frame)!r}, 'w'); record()")
    path, clock = place(FIXTURE), fresh("clock")
    aged(path)
    with Runner(program(path=path), guard=guard, clock=clock) as run:
        started = run.start("tool", "echo", "x", **more)
        until = time.monotonic() + 20
        while not asked.exists():
            assert time.monotonic() < until, ("the guard was never started", run.lines.queue)
            time.sleep(0.01)
        act(path, clock)
        go.touch()
        answer = run.result(started)
        assert answer.get("error") == wanted and frame.exists() == (wanted is None), (wanted, answer)
        if wanted is None:
            run.take("ended")
        assert run.slots() == (0, 0)
        finish(run)


@case("a grant, the program and the directory are checked again just before the start")
def _():
    grant = {"granted": ["tool"], "ms": 600000}
    between(lambda *_: None, None, scope=grant)
    between(lambda _, clock: clock.touch(), "grant_refused", scope=grant)  # an hour later
    between(lambda path, _: path.chmod(0o500), "program_disabled:changed")

    def drop(*_):
        made, = [entry for entry in work.iterdir()]
        (made / "guard").chmod(0o700)
    between(drop, "program_disabled:guard_refused")


@case("nothing admits a run in production but a grant")
def _():
    frame = fresh("frame")
    guard = stand_in(f"ready(); frame(); open({str(frame)!r}, 'w'); record()")
    with Runner(program(), program("other"), guard=guard, runs_as="production") as run:
        for scope in (None, {"declared": ["tool"]}):
            assert run.run("tool", "echo", "x", scope=scope)["error"] == "grant_required", scope
        for scope in ({"granted": ["other"], "ms": 60000}, {"granted": [], "ms": 60000}, {"granted": ["tool"], "ms": 0}):
            assert run.run("tool", "echo", "x", scope=scope)["error"] == "grant_refused", scope
        assert not frame.exists()
        # Framework_process_grant makes one from a consumed grant only.
        assert "ok" in run.run("tool", "echo", "x", scope={"granted": ["tool"], "ms": 60000}) and frame.exists()
        run.take("ended")
        finish(run)
    # The public scope in an application whose environment is not set.
    for environment in ("development", "test"):
        with Runner(program(), environment=environment) as run:
            assert "ok" in run.run("tool", "echo", tag())
            run.take("ended")
            finish(run)


# --- The observer, the end of the runner and of the application ---

@case("an observer that raises changes nothing")
def _():
    with Runner(program(), observer_raises=True) as run:
        assert "ok" in run.run("tool", "echo", tag())
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        run.tell(cancel=started[0])
        assert run.result(started)["raised"] == "cancelled"
        run.tell(slots="tool")
        answer = run.take("program")
        assert (answer["program"], answer["process"], answer["failures"]) == (0, 0, 2), answer
        run.seen.clear()
        finish(run)


@case("an observer that waits gets the record of a cancelled run too")
def _():
    with Runner(program(), observer_waits=True) as run:
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        run.tell(cancel=started[0])
        assert run.result(started)["raised"] == "cancelled"
        assert any("ended" in line for line in run.seen), "no record"
        assert run.ended() == ("tool", "cancelled", CLEAN)
        run.tell(slots="tool")
        assert run.take("program")["failures"] == 0
        finish(run)


@case("a cancelled owner of the runner waits for its runs")
def _():
    with Runner(program(effectful=True)) as run:
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        run.tell(cancel_owner=True)
        assert run.take("left")["left"] == 0 and not processes(), "left before its runs"
        assert run.result(started)["error"] == "outcome_unknown"
        assert run.ended() == ("tool", "outcome_unknown", CLEAN)


@case("cancelled twice: the caller, then the owner of the runner")
def _():
    # The second one comes while the guard stands still in its cleanup.
    with Runner(program(), guard=resting) as run:
        name = tag()
        started = run.start("tool", "silent", name)
        running(name)
        run.tell(cancel=started[0])
        time.sleep(1)
        run.tell(cancel_owner=True)
        assert run.take("left")["left"] == 0 and not processes(), "left before its runs"
        assert run.result(started)["raised"] == "cancelled"
        assert run.ended() == ("tool", "cancelled", CLEAN)


@case("the guard gets one variable of its own and none of the application")
def _():
    seen = fresh("environment")
    guard = stand_in(f"open({str(seen)!r}, 'w').write(repr(dict(os.environ))); ready(); frame(); record()")
    with Runner(program(), guard=guard, **PLANTED) as run:
        assert "ok" in run.run("tool", "echo", "x")
        run.take("ended")
        finish(run)
    # What the system's libraries add by themselves is no variable of the application.
    got = eval(seen.read_text())
    assert got.pop("LC_ALL") == "C" and not set(got) - {"__CF_USER_TEXT_ENCODING", "LC_CTYPE"}, got


@case("cancelled at any moment")
def _():
    # Also together with the idle limit of 60 ms.
    with Runner(program(idle=60, runs=1), program("other", idle=60000, effectful=True), cap=4) as run:
        for i in range(40):
            name = "tool" if i % 2 else "other"
            started = run.start(name, "silent", tag(), way="switch" if i % 4 < 2 else "fiber")
            time.sleep(i * 0.002)
            run.tell(cancel=started[0])
            answer = run.result(started)
            assert answer.get("raised") == "cancelled" or answer.get("error") == "timeout:idle", (i, answer)
            gone()
            assert run.slots(name) == (0, 0), i
        assert {end["outcome"] for end in run.ends} <= {"cancelled", "outcome_unknown", "timeout:idle"}, run.ends
        assert 0 < len(run.ends) <= 40 and all(end["cleanup"] == CLEAN for end in run.ends), run.ends
        assert "error" not in run.run("tool", "echo", tag())
        run.seen.clear()
        finish(run)


@case("cancelled during the check just before the start: nothing ran")
def _():
    frame = fresh("frame")
    guard = stand_in(f"ready(); frame(); open({str(frame)!r}, 'w'); record()")
    with Runner(program(), guard=guard, second_look="cancel") as run:
        answer = run.run("tool", "echo", "x")
        assert answer.get("raised") == "cancelled", answer
        assert run.slots() == (0, 0) and not run.ends and not frame.exists(), (run.seen, frame.exists())
        finish(run)


@case("the end of the runner stops its runs and waits for them")
def _():
    for effectful in (False, True):
        with Runner(program(effectful=effectful)) as run:
            name = tag()
            started = run.start("tool", "silent", name)
            running(name)
            run.tell(leave=True)
            assert run.take("left")["left"] == 0 and not processes(), "left before its runs"
            assert run.result(started)["error"] == "outcome_unknown"
            assert run.ended() == ("tool", "outcome_unknown", CLEAN)
    with Runner(program(), guard=stand_in("time.sleep(4); ready()")) as run:
        started = run.start("tool", "echo", "x")
        running("--run")
        run.tell(leave=True)
        answer = run.result(started)
        assert answer["error"] == "program_disabled:guard_refused" and answer["took"] < 2, answer
        assert run.take("left")["left"] == 0 and not run.ends


@case("an application that is killed leaves no program")
def _():
    for args in (["silent"], ["slow"], ["tree", "stay", "child", "child"]):
        with Runner(program(args=max(2, len(args) + 1))) as run:
            name = tag()
            run.start("tool", args[0], name, *args[1:])
            running(name)
            time.sleep(0.2)
            run.kill()
            gone(7)
        for entry in work.iterdir():  # the guard's copy: nobody was left to remove it
            discard(entry)


@case("no free descriptor after the start refuses that run only")
def _():
    seen = []
    with Runner(program(), program("other"), files=64) as run:
        for free in [*range(17), 0]:
            run.tell(starve=free)
            run.take("starved")
            answer = run.run("tool", "echo", tag())
            run.tell(feed=True)
            run.take("fed")
            seen.append("ok" if "ok" in answer else answer.get("error", f"raised {answer.get('raised')}"))
            if "ok" in answer:
                run.take("ended")
            gone()
            for name in ("tool", "other"):  # nothing is disabled, and no record of a run that did not start
                assert "ok" in run.run(name, "echo", tag()), (free, seen)
                run.take("ended")
                assert run.slots(name) == (0, 0), (free, seen)
        # The check itself, without the start of a guard, which fails by itself in a shortage.
        for command, wanted in (({"starve": 0}, "guard_broken"), ({"feed": True}, "ok")):
            run.tell(**command)
            run.take("starved" if "starve" in command else "fed")
            for name in ("tool", "other"):
                run.tell(admit=name)
                assert run.take("admit")["admit"] == wanted, (command, name)
        assert not run.seen, run.seen
        finish(run)
    print("   by free descriptors:", *seen)
    assert set(seen) == {"ok", "guard_broken"} and seen[0] == seen[-1] == "guard_broken" and seen[16] == "ok", seen


@case("no free descriptor during the start refuses to start")
def _():
    # The step that a constant shortage never reaches: the copy of the guard needs more descriptors than this look.
    empty = directory()
    empty.chmod(0o500)
    with Runner(program(), files=64) as run:
        for command, wanted in (({"starve": 0}, "refused"), ({"feed": True}, "accepted")):
            run.tell(**command)
            run.tell(look=str(empty))
            assert run.take("look")["look"] == wanted, command
        run.seen.clear()
        finish(run)
    seen = []
    for free in range(13):
        with Runner(program(), files=64, starve=free) as run:
            state = run.states[0].get("disabled", "ready")
            seen.append(state)
            answer = run.run("tool", "echo", tag())
            assert ("ok" in answer) == (state == "ready"), (free, state, answer)
            run.seen.clear()
            finish(run)
        assert not os.listdir(work), (free, "left in the work directory")
    print("   by free descriptors:", *seen)
    assert seen[0] == "guard_refused" and "ready" in seen, seen
    assert set(seen) <= {"ready", "guard_refused", "program_file_invalid", "path_refused"}, seen


@case("a program and children that ignore SIGTERM end at a time limit")
def _():
    for args, more in ((["ignore"], {"idle": 300}), (["ignore"], {"total": 300}), (["tree", "stay", "ignore", "ignore"], {"total": 500})):
        answer, ended, held = one(program(args=1 + len(args), **more), args[0], tag(), *args[1:])
        error = "timeout:" + next(iter(more))
        assert (answer.get("error"), ended, held) == (error, ("tool", error, CLEAN), (0, 0)), (args, answer, ended, held)


@case("no value, input, output or path in an error or a record")
def _():
    said = []
    for p, args, more in (
            # Both outputs hold the secret when the run is refused.
            (program(args=3, stdin=100, stdout=12), ["cat", SECRET, "errors"], {"stdin": SECRET * 2}),
            (program(args=3, stdin=100, stderr=12), ["cat", SECRET, "errors"], {"stdin": SECRET * 2}),
            (program(args=3), ["exit", SECRET, 9], {}), (program(args=3), ["signal", SECRET, 9], {}),
            (program(stdin=5), ["cat", SECRET], {"stdin": SECRET}), (program(), ["echo", SECRET + "\n"], {}),
            (program(args=4, stdout=3, stderr=0), ["fill", SECRET, 9, 9], {"stdin": SECRET}),
            (program(path=damaged), ["echo", SECRET], {}), (program(idle=200), ["silent", SECRET], {}),
            (program(), ["echo", SECRET], {"runs_as": "production"}),
            (program(), ["echo", SECRET], {"guard": stand_in("ready(); frame()")}),
            (program(environment={"SECRET": SECRET}), ["other", SECRET], {}),
            # The one run that succeeds: its caller gets the secret in both outputs, its record does not.
            (program(args=3), ["cat", SECRET, "errors"], {"stdin": SECRET, "succeeds": True})):
        more = dict(more)
        succeeds = more.pop("succeeds", False)
        with Runner(p, guard=more.pop("guard", None), runs_as=more.pop("runs_as", None), **PLANTED) as run:
            answer = run.run("tool", *args, **more)
            assert "error" in answer or p["environment"] or succeeds, answer
            if succeeds:
                assert json.dumps(answer["ok"]).count(SECRET) + json.dumps(answer["ok"]).count(SECRET.encode().hex()) == 2, answer
                assert run.seen, "no record of the run that succeeded"
            said += [run.states, {k: v for k, v in answer.items() if k != "ok"}, *run.seen]
            run.seen.clear()
            finish(run)  # and nothing on the standard error
    text = json.dumps(said)
    for hidden in (SECRET, SECRET.encode().hex(), str(base), base.name, "guard_fixture"):
        assert hidden not in text, (hidden, text)


discard(base)
print("Eio backend:", *sorted(backends))
asked = BACKEND.get("EIO_BACKEND")
if asked and backends != {"linux" if asked == "io-uring" else asked}:
    failures.append("the backend that was asked for")
if failures:
    print(f"{len(failures)} failed: {failures}")
    sys.exit(1)
print("process runs verified")
