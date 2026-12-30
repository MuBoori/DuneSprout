"""The process guard, spoken to directly over its protocol (outbound-02 Task 3).

    test_guard.py GUARD FIXTURE UNKILLABLE LATE UNWATCHED DROWSY SLEEPY HALTING UNADOPTED UNLISTED FEW
                  [--light] [--list] [--only NAME]...

UNKILLABLE, LATE, UNWATCHED, DROWSY, SLEEPY, HALTING, UNADOPTED and UNLISTED are the guard's own source with system calls replaced
(guard_variants.h), and FEW with one number replaced (guard_build.py), for states that no ordinary program can
bring about.

The protocol, the record and the exit statuses are those in the header of
lib/process_guard/native/guard.c. Cleanup is proved by process identity (pid
and start time), by a sweep over all processes for the run's own tag, and by the
end of both outputs, which every fixture process holds unless its mode gives
them up; never by the guard's record alone. The sweep reads the list first and
the start times after it, so it cannot see a process that lives for less time
than that, such as one of a fork chain: only the outputs show those. A case that only one system can judge prints
"NOT RUN" on the other. Every fixture ends by itself within 12 s.
"""
import argparse
import ctypes
import errno
import fcntl
import os
from pathlib import Path
import resource
import select
import shutil
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time

LINUX = sys.platform.startswith("linux")
# The guard's time limits in seconds, from the shipped source (also when a mutant is tested).
SOURCE = Path(__file__).resolve().parents[2] / "lib/process_guard/native/guard.c"
LIMITS = {name: int(value) / 1000 for name, value in re.findall(r"\b(\w+)_ms = (\d+)", SOURCE.read_text())}
FIRST_BYTE, REST_OF_FRAME, CLEANUP, REPORT = (LIMITS[name] for name in ("first_byte", "frame", "cleanup", "report"))
# After a stop the application kills the guard when this time has passed. The number is its own (spec, Amendment 4).
APPLICATION_WAIT = LIMITS["application_wait"]
assert APPLICATION_WAIT == 7, "the guard and the application disagree"
# Later than every wait here and than the fixture's own end (12 s), so that only a case that asks for it meets it.
WAIT, RUN_DEADLINE = APPLICATION_WAIT + 3, 30000
assert WAIT < 12
CLEAN = "tree_clean" if LINUX else "group_clean"
MIB = 1024 if LINUX else 0
USAGE, DESCRIPTORS, ISOLATION, CONTAINMENT, STOPPED, SLOW, FRAME, LOST, RECORD, UNPROVED = 10, 11, 12, 13, 15, 16, 17, 18, 19, 20

parser = argparse.ArgumentParser()
parser.add_argument("guard", type=Path)
parser.add_argument("fixture", type=Path)
parser.add_argument("unkillable", type=Path)
parser.add_argument("late", type=Path)
parser.add_argument("unwatched", type=Path)
parser.add_argument("drowsy", type=Path)
parser.add_argument("sleepy", type=Path)
parser.add_argument("halting", type=Path)
parser.add_argument("unadopted", type=Path)
parser.add_argument("unlisted", type=Path)
parser.add_argument("few", type=Path)
parser.add_argument("--light", action="store_true", help="skip busy loops, chains and storms")
parser.add_argument("--list", action="store_true")
parser.add_argument("--only", action="append", default=[])
options = parser.parse_args()
FIXTURE = str(options.fixture.resolve())
cases = []


def case(name, only=None, heavy=False):
    def register(function):
        cases.append((name, only, heavy, function))
        return function
    return register


# --- Process identity ---

if not LINUX:
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)


def started(pid):
    """The start time of a process that is alive, as the fixture writes it; else None."""
    if LINUX:
        try:
            fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        except (FileNotFoundError, ProcessLookupError):
            return None
        return None if fields[0] in "ZX" else fields[19]
    info = ctypes.create_string_buffer(136)  # struct proc_bsdinfo
    if libproc.proc_pidinfo(pid, 3, ctypes.c_uint64(0), info, 136) != 136:
        return None
    status, = struct.unpack_from("I", info, 4)
    seconds, micros = struct.unpack_from("QQ", info, 120)
    return None if status == 5 else f"{seconds}.{micros}"  # 5: SZOMB


def tagged(tag):
    """Every live process with the tag in its arguments, as {pid: start}."""
    found = []
    if LINUX:
        for entry in Path("/proc").iterdir():
            if entry.name.isdigit():
                try:
                    if tag.encode() in (entry / "cmdline").read_bytes():
                        found.append(int(entry.name))
                except OSError:
                    pass
    else:
        listing = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,args="], capture_output=True, text=True,
                                 errors="replace", check=True).stdout
        found = [int(line.split()[0]) for line in listing.splitlines() if tag in line]
    return {pid: start for pid in found if pid != os.getpid() and (start := started(pid))}


# --- The protocol ---

def number(value):
    return struct.pack(">I", value)


def text(value):
    value = value.encode() if isinstance(value, str) else value
    return number(len(value)) + value


def frame(argv, environment=(), path=FIXTURE, deadline=RUN_DEADLINE, cpu=10, file=1 << 20, files=64, mib=MIB,
          magic=b"FWPG", version=1, argc=None, envc=None, tail=b"", total=None):
    body = b"".join(map(number, (deadline, cpu, file, files, mib, len(argv) if argc is None else argc,
                                 len(environment) if envc is None else envc)))
    body += text(path) + b"".join(map(text, argv)) + b"".join(map(text, environment)) + tail
    return magic + number(version) + number(12 + len(body) if total is None else total) + body


class Run:
    """One guard with its six descriptors, and everything its program started."""
    count = 0

    def __init__(self, mode=("--run",), program=FIXTURE, missing=(), planted=(), before=None, directory=None,
                 keep_report=False, binary="guard"):
        Run.count += 1
        self.tag = f"fwguard-{os.getpid()}-{Run.count}"
        # Its own name, so that a sweep also finds what the guard itself forked.
        self.guard = str(scratch / self.tag)
        os.link(scratch / binary, self.guard)
        self.data = {"out": b"", "err": b"", "report": b""}
        self.fds, inner, self.status, self.cpu = {}, [], None, 0
        for name, writes in (("in", True), ("out", False), ("err", False), ("control", True), ("report", False)):
            read, write = os.pipe()
            mine, its = (write, read) if writes else (read, write)
            self.fds[name] = mine
            inner.append(its)
        inner.append(program if isinstance(program, int) else os.open(program, os.O_RDONLY))
        # Out of the way of the numbers 0 to 5.
        high = [fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 20) for fd in inner]
        self.pid = os.fork()
        if self.pid == 0:
            try:
                for number_, fd in enumerate(high):
                    if number_ in missing:
                        try:
                            os.close(number_)
                        except OSError:
                            pass
                    else:
                        os.dup2(fd, number_, inheritable=True)
                for fd in planted:
                    os.dup2(high[4], fd, inheritable=True)
                os.chdir(directory or work)
                if before:
                    before()
                os.execve(self.guard, [self.guard, *mode], {"PATH": "/usr/bin", "FW_SENTINEL": "secret"})
            finally:
                os._exit(99)
        if keep_report:
            self.report_writer = os.dup(inner[4])
        for fd in {*high, *inner}:
            os.close(fd)

    def close(self, name):
        if name in self.fds:
            os.close(self.fds.pop(name))

    def pump(self, until):
        readable = {fd: name for name, fd in self.fds.items() if name in self.data}
        if not readable:
            time.sleep(0.005)
            return
        for fd in select.select(list(readable), [], [], max(0, min(0.05, until - time.monotonic())))[0]:
            got = os.read(fd, 1 << 16)
            self.data[readable[fd]] += got
            if not got:
                self.close(readable[fd])

    def wait(self, condition, what, timeout=WAIT):
        until = time.monotonic() + timeout
        while not condition():
            assert time.monotonic() < until, (f"no {what}", self.data, self.status)
            self.pump(until)

    def ready(self):
        self.wait(lambda: self.data["report"], "ready byte")
        assert self.data["report"] == b"R", self.data
        return self

    def send(self, data):
        while data:
            data = data[os.write(self.fds["control"], data):]

    def start(self, *argv, wait=b"", **values):
        """Sends the frame of a fixture mode and waits for that much output."""
        self.ready().send(frame(["fixture", argv[0], self.tag, *argv[1:]], **values))
        self.wait(lambda: self.data["out"].startswith(wait), "output")
        return self

    def marked(self, count=1):
        self.wait(lambda: len(self.marks()) >= count, "marks")
        return self

    def marks(self):
        """{pid: (role, start)} from the fixture's complete lines."""
        lines = self.data["err"].decode(errors="replace").split("\n")[:-1]
        return {int(line.split()[2]): (line.split()[1], line.split()[3]) for line in lines if line.startswith("mark ")}

    def exited(self):
        if self.status is None:
            pid, status, used = os.wait4(self.pid, os.WNOHANG)
            if pid:
                self.cpu = used.ru_utime + used.ru_stime
                self.status = os.waitstatus_to_exitcode(status)
        return self.status is not None

    def exit(self, timeout=WAIT):
        self.wait(self.exited, "exit", timeout)
        return self.status

    def record(self, timeout=WAIT):
        """The sole record after the ready byte, from a guard that exited 0."""
        self.wait(lambda: "report" not in self.fds, "end of the report", timeout)
        status = self.exit()
        assert status == 0, ("guard status", status, self.data)
        line = self.data["report"].decode()
        assert line.startswith("Rv1 ") and line.endswith("\n") and line.count("\n") == 1 and len(line) <= 65, line
        return line[4:-1]

    def alive(self):
        """Survivors by identity: {pid: start}."""
        found = {pid: start for pid, (_, start) in self.marks().items() if started(pid) == start}
        return found | tagged(self.tag)

    def gone(self):
        # First, because a survivor would hold them, and to have every mark.
        self.wait(lambda: not {"out", "err"} & set(self.fds), "end of both outputs", 2)
        left = self.alive()
        assert not left, ("survivors", left, self.marks())

    def expect(self, record, timeout=WAIT):
        got = self.record(timeout)
        assert got == record, (got, "expected", record, self.data)
        self.gone()
        return self

    def nothing_ran(self, status):
        """The guard ended with the status, without a record and without a program."""
        got = self.exit()
        for name in ("out", "err", "report"):
            self.wait(lambda: name not in self.fds, f"end of {name}")
        assert (got, self.data) == (status, {"out": b"", "err": b"", "report": b"R"}), (got, status, self.data)
        self.gone()

    def finish(self):
        """Ends whatever the case left. Only processes of this run, by identity."""
        for name in list(self.fds):
            if name not in ("out", "err"):
                self.close(name)
        if not self.exited():
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)
            self.status = -signal.SIGKILL
        swept = 0
        for _ in range(100):
            left = self.alive()
            if not left:
                break
            for pid, start in left.items():
                if started(pid) == start:
                    try:
                        os.kill(pid, signal.SIGKILL)
                        swept += 1
                    except ProcessLookupError:
                        pass
            time.sleep(0.01)
        else:
            print("SURVIVORS", self.tag, self.alive(), flush=True)
        # What the sweep cannot see ends by itself, at the fixture's own limits.
        until = time.monotonic() + 15
        while {"out", "err"} & set(self.fds) and time.monotonic() < until:
            self.pump(until)
        if {"out", "err"} & set(self.fds):
            print("SURVIVORS hold an output of", self.tag, flush=True)
        self.close("out")
        self.close("err")
        if hasattr(self, "report_writer"):
            os.close(self.report_writer)
        os.unlink(self.guard)
        return swept

    def __enter__(self):
        return self

    def __exit__(self, kind, value, trace):
        self.swept = self.finish()
        if self.swept:
            print(f"  swept {self.swept} processes of {self.tag}", flush=True)


# --- Start, program state and limits ---

@case("exit status and signal")
def _():
    for mode, given, expected in (("exit", 0, "exited 0"), ("exit", 7, "exited 7"), ("exit", 255, "exited 255"),
                                  ("signal", 15, "signaled 15"), ("signal", 6, "signaled 6")):
        with Run() as run:
            run.start(mode, str(given)).expect(f"{expected} alone ended {CLEAN}")


@case("arguments byte for byte")
def _():
    given = ["", "a b", "'\"`$(id)$HOME;*?[a]{b}\\", "--x=1", "-", "\u0645\u06cc\u200c\u062e \U0001f642", "\n\t\x01", "e" * 60000]
    given = [value.encode() for value in given if value] + [b"\xff\xfe"]
    with Run() as run:
        run.start("echo", *given).wait(lambda: "out" not in run.fds, "output")
        run.expect(f"exited 0 alone ended {CLEAN}")
        assert run.data["out"] == b"".join(map(text, [b"fixture", b"echo", run.tag.encode(), *given])), run.data["out"][:200]


@case("environment is exactly the declared one")
def _():
    for given in ((), ("LANG=C", "EMPTY=", "A_1=x=y z")):
        with Run() as run:
            run.start("environment", environment=given).wait(lambda: "out" not in run.fds, "output")
            run.expect(f"exited 0 alone ended {CLEAN}")
            assert run.data["out"] == b"".join(entry.encode() + b"\0" for entry in given), run.data["out"]


@case("descriptors 0, 1 and 2 only")
def _():
    # The soft limit is lowered after the high descriptor was opened.
    lower = lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (64, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
    for planted, before in (((), None), ((6, 7, 9, 40, 200), None), ((6, 100, 250), lower)):
        with Run(planted=planted, before=before) as run:
            run.start("descriptors").expect(f"exited 0 alone ended {CLEAN}")
            assert run.data["out"] == b"0 1 2 ", (planted, run.data["out"])


def hostile_parent():
    """What a careless parent may leave behind across execve."""
    for number_ in (signal.SIGCHLD, signal.SIGUSR1, signal.SIGTERM, signal.SIGXCPU, signal.SIGALRM):
        signal.signal(number_, signal.SIG_IGN)
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGCHLD, signal.SIGUSR2, signal.SIGINT})
    os.umask(0)


def state_of(run):
    lines = [line.split(" ") for line in run.data["out"].decode().splitlines()]
    return {line[0]: " ".join(line[1:]) for line in lines}


@case("program state")
def _():
    for before in (None, hostile_parent):
        with Run(before=before) as run:
            run.start("state").wait(lambda: "out" not in run.fds, "output")
            run.expect(f"exited 0 alone ended {CLEAN}")
            state = state_of(run)
            wanted = {"blocked": "", "handled": "", "session": "1", "group": "1", "terminal": "0", "umask": "77",
                      "directory": os.path.realpath(work), "mode": "500", "core": "1 1"}
            assert {name: state.get(name) for name in wanted} == wanted, state


@case("no_new_privs and the parent-death signal reach the program", only="linux")
def _():
    with Run() as run:
        run.start("state").wait(lambda: "out" not in run.fds, "output")
        run.record()
        state = state_of(run)
        assert (state["no_new_privs"], state["parent_death"]) == ("1", "9"), state


@case("limits are the frame's")
def _():
    with Run() as run:
        run.start("state", cpu=11, file=12345, files=33, mib=2048 if LINUX else 0).wait(
            lambda: "out" not in run.fds, "output")
        run.record()
        state = state_of(run)
        wanted = {"cpu": "11 11", "file": "12345 12345", "files": "33 33", "core": "1 1"}
        if LINUX:
            wanted["address"] = f"{2048 << 20} {2048 << 20}"
        assert {name: state.get(name) for name in wanted} == wanted, state


@case("file limit")
def _():
    for limit in (0, 4096):
        with Run() as run:
            path = scratch / f"{run.tag}.written"
            run.start("file", str(path), file=limit).expect(f"signaled {int(signal.SIGXFSZ)} alone ended {CLEAN}")
            assert path.stat().st_size == limit, path.stat()


@case("open files limit")
def _():
    for limit in (8, 20):
        with Run() as run:
            run.start("files", files=limit).expect(f"exited 0 alone ended {CLEAN}")
            assert run.data["out"].decode() == f"{limit - 3} 1", run.data["out"]


@case("address space limit", only="linux")
def _():
    for limit, size, expected in ((64, 128, b"refused"), (256, 128, b"granted")):
        with Run() as run:
            run.start("memory", str(size), mib=limit).expect(f"exited 0 alone ended {CLEAN}")
            assert run.data["out"] == expected, (limit, size, run.data["out"])


@case("CPU limit", heavy=True)
def _():
    with Run() as run:
        began = time.monotonic()
        # With the soft and the hard limit equal, Linux sends SIGKILL.
        run.start("cpu", cpu=1).expect(f"signaled {9 if LINUX else int(signal.SIGXCPU)} alone ended {CLEAN}", 11)
        assert time.monotonic() - began < 9


@case("a limit that cannot be set stops the start")
def _():
    # As root every limit can be raised, so nothing would be refused.
    assert os.geteuid() != 0, "run as an ordinary user"
    names = [("cpu", resource.RLIMIT_CPU, 5), ("file", resource.RLIMIT_FSIZE, 4096), ("files", resource.RLIMIT_NOFILE, 32)]
    if LINUX:
        names.append(("address", resource.RLIMIT_AS, 512 << 20))
    for name, kind, hard in names:
        with Run(before=lambda: resource.setrlimit(kind, (hard, hard))) as run:
            run.start("exit", "0").expect(f"exec_failed alone ended {CLEAN}")
            assert (run.data["out"], run.data["err"]) == (b"", b""), (name, run.data)
    with Run(before=lambda: resource.setrlimit(resource.RLIMIT_CORE, (0, 0))) as run:
        assert run.exit() == ISOLATION and run.data["report"] == b"", (run.status, run.data)


@case("failed execution")
def _():
    script = scratch / "script"
    files = [(b"echo ran\n", 0o700), (b"", 0o700), (Path(FIXTURE).read_bytes(), 0o600)]
    if LINUX:
        # macOS executes the interpreter that the path names: only the startup refuses such a file there.
        files.append((b"#!/bin/sh\necho ran\n", 0o700))
    for content, mode in files:
        script.unlink(missing_ok=True)
        script.write_bytes(content)
        script.chmod(mode)
        with Run(program=str(script)) as run:
            run.start("exit", "0", path=str(script)).expect(f"exec_failed alone ended {CLEAN}")
            assert (run.data["out"], run.data["err"]) == (b"", b""), (content[:20], run.data)


@case("the path must name the open file", only="darwin")
def _():
    copy, link = scratch / "copy", scratch / "link"
    shutil.copy(FIXTURE, copy)
    link.symlink_to(FIXTURE)
    for path in (copy, link, scratch / "absent"):
        with Run() as run:
            run.start("exit", "0", path=str(path)).expect(f"exec_failed alone ended {CLEAN}")


@case("the open file is executed, not the path", only="linux")
def _():
    for path in ("/nonexistent", "/bin/false"):
        with Run() as run:
            run.start("exit", "7", path=path).expect(f"exited 7 alone ended {CLEAN}")


@case("fork refused by the system")
def _():
    assert os.geteuid() != 0, "run as an ordinary user"
    none = lambda: resource.setrlimit(resource.RLIMIT_NPROC, (0, 0))
    with Run(before=none) as run:
        run.start("exit", "0").expect(f"exec_failed alone ended {CLEAN}")
    with Run(("--probe",), before=none) as run:
        assert run.exit() == UNPROVED, run.status
        run.wait(lambda: "report" not in run.fds, "end of the report")
        assert run.data["report"] == b"v1 probe refused\n", run.data


@case("the guard gives up the program's streams")
def _():
    with Run() as run:
        run.start("close").marked().wait(lambda: "out" not in run.fds and "err" not in run.fds, "end of both outputs")
        try:
            os.write(run.fds["in"], b"x")
            raise AssertionError("standard input is still open somewhere")
        except BrokenPipeError:
            pass
        assert not run.exited()
        run.send(b"\0")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


@case("the guard gives up the program file")
def _():
    # A lock belongs to the open file, so it lasts until the last copy of the descriptor is closed.
    held = os.open(FIXTURE, os.O_RDONLY)
    fcntl.flock(held, fcntl.LOCK_EX)
    with Run(program=held) as run:
        other = os.open(FIXTURE, os.O_RDONLY)
        try:
            run.start("silent").marked()
            until, free = time.monotonic() + 1, False
            while not free and time.monotonic() < until:
                try:
                    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    free = True
                except BlockingIOError:
                    time.sleep(0.01)
            assert free, "the program file is still open somewhere"
        finally:
            os.close(other)
        assert not run.exited(), run.data
        run.send(b"\0")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


# --- Command line, descriptors and directory ---

@case("command line")
def _():
    for mode in ((), ("--run", "x"), ("run",), ("",), ("--probe", "--run"), ("--run=1",)):
        with Run(mode) as run:
            assert run.exit() == USAGE, (mode, run.status)
            run.wait(lambda: "report" not in run.fds, "end of the report")
            assert run.data["report"] == b"", (mode, run.data)


@case("missing and wrong descriptors")
def _():
    for missing in range(6):
        with Run(missing=(missing,)) as run:
            assert run.exit() == DESCRIPTORS and run.data["report"] == b"", (missing, run.status, run.data)
    read, write = os.pipe()
    os.close(write)
    for program in (os.open("/", os.O_RDONLY), read):
        with Run(program=program) as run:
            assert run.exit() == DESCRIPTORS and run.data["report"] == b"", (run.status, run.data)


@case("working directory must have mode 0500")
def _():
    for mode in (0o700, 0o555, 0o501, 0o1500):
        other = scratch / f"directory-{mode:o}"
        other.mkdir()
        other.chmod(mode)
        with Run(directory=other) as run:
            assert run.exit() == ISOLATION and run.data["report"] == b"", (oct(mode), run.status, run.data)


@case("a system without a subreaper or a list of children", only="linux")
def _():
    # The guard refuses before it is ready, so the runner starts nothing, and its probe disables every program.
    for binary in ("unadopted", "unlisted"):
        with Run(binary=binary) as run:
            assert run.exit() == CONTAINMENT, (binary, run.status, run.data)
            run.wait(lambda: "report" not in run.fds, "end of the report")
            assert run.data["report"] == b"", (binary, run.data)
        with Run(("--probe",), binary=binary) as run:
            assert run.exit() == CONTAINMENT, (binary, run.status, run.data)
            run.wait(lambda: "report" not in run.fds, "end of the report")
            assert run.data["report"] == b"v1 probe refused\n", (binary, run.data)


# --- Frames ---

ARGV = ["fixture", "exit", "tag", "0"]
MALFORMED = {
    "magic": dict(magic=b"FWPH"), "version 0": dict(version=0), "version 2": dict(version=2),
    "total 39": dict(total=39), "total over 96 KiB": dict(total=96 * 1024 + 1), "total huge": dict(total=0xFFFFFFFF),
    "trailing byte": dict(tail=b"x"), "trailing text": dict(tail=text("x")), "total one short": dict(total=-1),
    "deadline 49": dict(deadline=49), "deadline over": dict(deadline=600001), "deadline huge": dict(deadline=0xFFFFFFFF),
    "cpu 0": dict(cpu=0), "cpu 301": dict(cpu=301), "file over 1 GiB": dict(file=(1 << 30) + 1),
    "files 7": dict(files=7), "files 257": dict(files=257),
    "argc 0": dict(argc=0), "no argv": dict(argv=[]), "argc one more": dict(argc=5), "argc one less": dict(argc=3), "argc huge": dict(argc=0xFFFFFFFF),
    "argc 65": dict(argv=["x"] * 65), "envc 33": dict(environment=[f"A{i}=" for i in range(33)]),
    "envc one more": dict(envc=1), "envc huge": dict(envc=0xFFFFFFFF),
    "path empty": dict(path=""), "path relative": dict(path="bin/x"), "path NUL": dict(path="/bin\0/x"),
    "path too long": dict(path="/" + "x" * (4095 if LINUX else 1023)),
    "argument empty": dict(argv=["fixture", ""]), "argument NUL": dict(argv=["fixture", "a\0b"]),
    "arguments over 64 KiB": dict(argv=["x", "y" * 65536]),
    "argument length huge": dict(argc=5, tail=number(0xFFFFFFFF)),
    "argument length one more": dict(argc=5, tail=number(4) + b"abc"),
    "argument length cut": dict(argc=5, tail=b"\0\0\0"),
    "environment no value": dict(environment=["NAME"]), "environment no name": dict(environment=["=x"]),
    "environment digit": dict(environment=["1A=x"]), "environment space": dict(environment=["A B=x"]),
    "environment empty": dict(environment=[""]), "environment NUL": dict(environment=["A=x\0"]),
    "environment LD_": dict(environment=["LD_PRELOAD=/x"]), "environment DYLD_": dict(environment=["DYLD_X=/x"]),
    "environment over 16 KiB": dict(environment=["A=" + "x" * 16383]),
}
for low, high in (((0, 63), (8193, 0xFFFFFFFF)) if LINUX else ((1, 64), (1024, 0xFFFFFFFF))):
    MALFORMED |= {f"address space {low}": dict(mib=low), f"address space {high}": dict(mib=high)}


@case("malformed frames end the guard before the fork")
def _():
    for name, values in MALFORMED.items():
        values = {"argv": ARGV, **values}
        if values.get("total") == -1:
            values["total"] = len(frame(ARGV)) - 1
        with Run() as run:
            run.ready().send(frame(**values))
            run.nothing_ran(FRAME)


@case("frames at the exact limits are accepted")
def _():
    long_path = "/" + "x" * (4094 if LINUX else 1022)
    # A path of this length names nothing, so on macOS the execution fails.
    named = "exited 0" if LINUX else "exec_failed"
    for values, expected in ((dict(deadline=600000, cpu=300, file=1 << 30, files=256, mib=8192 if LINUX else 0), "exited 0"),
                             (dict(cpu=1, file=0, files=8, mib=MIB), "exited 0"),
                             (dict(environment=[f"A{i}=" for i in range(31)] + ["B=" + "x" * 16000]), "exited 0"),
                             (dict(environment=["A=" + "x" * 16382]), "exited 0"), (dict(path=long_path), named)):
        with Run() as run:
            run.start("exit", "0", **values).expect(f"{expected} alone ended {CLEAN}")
    with Run() as run:
        run.start("exit", "0", *["x"] * 60).expect(f"exited 0 alone ended {CLEAN}")
    with Run() as run:
        used = len("fixtureexit0") + len(run.tag)
        run.start("exit", "0", "x" * (65536 - used)).expect(f"exited 0 alone ended {CLEAN}")


@case("the end of the stream inside a frame")
def _():
    whole = frame(ARGV, environment=["A=b"])
    for size in range(len(whole)):
        with Run() as run:
            run.ready().send(whole[:size])
            run.close("control")
            run.nothing_ran(STOPPED)


@case("a stop byte inside a frame")
def _():
    # The stream stays open: another child of the application may hold it. In
    # place of the last byte the stop byte ends the frame and is refused.
    for environment in ([], ["A=b"]):
        with Run() as run:
            run.ready().send(frame(ARGV, environment=environment)[:-1] + b"\0")
            run.nothing_ran(FRAME)
    with Run() as run:
        run.ready().send(frame(ARGV)[:11] + b"\0")  # in place of the last byte of the length
        run.nothing_ran(FRAME)
    # Elsewhere it leaves the frame short, which has its own time limit.
    for size in (1, 12, 60):
        with Run() as run:
            began = time.monotonic()
            run.ready().send(frame(ARGV)[:size] + b"\0")
            run.nothing_ran(SLOW)
            assert REST_OF_FRAME - 0.1 < time.monotonic() - began < APPLICATION_WAIT, time.monotonic() - began


# --- Stop and deadline ---

@case("a stop byte, the stream still held")
def _():
    for mode in (("silent",), ("tree", "stay", "ignore")):
        with Run() as run:
            run.start(*mode).marked(len(mode) - 1 or 1).send(b"\0")
            run.record()
            run.gone()
            assert run.data["report"].startswith(b"Rv1 signaled 9 ") and b" stopped " in run.data["report"], run.data


@case("a stop is answered at once")
def _():
    # The fastest of five, so that a busy host does not matter; a needless wait slows down each.
    fastest = 60
    for _ in range(5):
        with Run() as run:
            run.start("silent").marked()
            began = time.monotonic()
            run.send(b"\0")
            run.record()
            fastest = min(fastest, time.monotonic() - began)
            run.gone()
    assert fastest < 0.9, ("seconds from the stop to the record", fastest)


@case("the end of the control stream")
def _():
    with Run() as run:
        run.start("silent").marked().close("control")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


@case("a stop that comes with the frame")
def _():
    # The program may not have its own session yet when it is ended.
    for stop in (b"\0", b"") * 20:
        with Run() as run:
            run.ready().send(frame(["fixture", "silent", run.tag]) + stop)
            if not stop:
                run.close("control")
            run.expect(f"signaled 9 alone stopped {CLEAN}")


@case("the guard's own deadline")
def _():
    for mode in ("silent", "slow"):
        with Run() as run:
            run.ready()
            began = time.monotonic()
            run.start(mode, deadline=700)
            run.expect(f"signaled 9 alone deadline {CLEAN}")
            assert 0.65 < time.monotonic() - began < 5, time.monotonic() - began


@case("a stopped program has not ended")
def _():
    with Run() as run:
        began = time.monotonic()
        run.start("stop", "5", deadline=1500).expect(f"signaled 9 alone deadline {CLEAN}")
        assert time.monotonic() - began > 1.4, time.monotonic() - began
        # Waiting for it costs nothing.
        assert run.cpu < 0.5, ("the guard's CPU seconds", run.cpu)
    with Run() as run:
        run.start("stop", "5").marked()
        time.sleep(0.3)
        assert not run.exited(), run.data
        os.kill(next(iter(run.marks())), signal.SIGCONT)
        run.expect(f"exited 5 alone ended {CLEAN}")
    with Run() as run:
        run.start("stop", "5").marked().send(b"\0")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


@case("an end before a pending stop counts as an end")
def _():
    with Run() as run:
        run.start("stop", "5").marked()
        program, = run.marks()
        time.sleep(0.1)
        os.kill(run.pid, signal.SIGSTOP)
        os.kill(program, signal.SIGCONT)
        run.wait(lambda: started(program) is None, "end of the program")
        time.sleep(0.1)  # macOS hides an ending process a little before its parent can wait for it
        run.send(b"\0")
        os.kill(run.pid, signal.SIGCONT)
        run.expect(f"exited 5 alone ended {CLEAN}")


@case("an end just before the guard sleeps")
def _():
    # This guard waits for 0.3 s before each sleep: the program ends in that time.
    with Run(binary="sleepy") as run:
        run.start("silent", deadline=6000).marked()
        time.sleep(0.1)
        began = time.monotonic()
        os.kill(next(iter(run.marks())), signal.SIGKILL)
        run.expect(f"signaled 9 alone ended {CLEAN}")
        assert time.monotonic() - began < 2, ("seconds after the end", time.monotonic() - began)


@case("a child is looked at before the group is ended")
def _():
    with Run(binary="drowsy") as run:
        run.start("tree", "exit", "child").expect(f"exited 0 children ended {CLEAN}")


@case("the group is ended before the other children are looked at")
def _():
    # This guard stands still for 3 s in the cleanup's look at the other children. The application may kill a guard
    # that takes too long there, and what was not signalled by then would live on.
    with Run(binary="halting") as run:
        run.start("tree", "exit", "child").marked(2)
        run.wait(lambda: not {pid for pid in run.alive() if pid in run.marks()}, "end of the group", 2)
        assert not run.exited(), "the guard did not stand still"
        run.expect(f"exited 0 children ended {CLEAN}")


# --- The tree ---

def tree_case(kinds):
    for kind in kinds:
        roles = 3 if kind == "grandchild" else 2
        with Run() as run:
            run.start("tree", "exit", kind).expect(f"exited 0 children ended {CLEAN}")
            assert len(run.marks()) == roles, run.marks()
        with Run() as run:
            run.start("tree", "stay", kind, wait=b"ready").marked(roles).send(b"\0")
            assert re.fullmatch(f"signaled 9 \\w+ stopped {CLEAN}", run.record()), run.data
            run.gone()


@case("children in the group")
def _():
    tree_case(("child", "grandchild", "closed", "ignore", "stopped"))


@case("children that left the group", only="linux")
def _():
    tree_case(("setsid", "setpgid", "double"))


@case("the whole tree at once", only="linux")
def _():
    with Run() as run:
        run.start("tree", "exit", "child", "setsid", "double", "grandchild", "ignore", "setpgid", "closed").expect(
            f"exited 0 children ended {CLEAN}")
        assert len(run.marks()) == 9, run.marks()


@case("macOS does not find a child that left the group", only="darwin")
def _():
    # Not a control: it holds the documented limit, and the word group_clean, to what happens.
    for kind in ("setsid", "setpgid"):
        with Run() as run:
            run.start("tree", "exit", kind)
            assert run.record() == "exited 0 alone ended group_clean", run.data
            left = run.alive()
            assert [run.marks()[pid][0] for pid in left] == [kind], (left, run.marks())


@case("processes that ended before the program are no survivors")
def _():
    # Reaped by the program; left dead by it; orphans that ended before it.
    for mode in ("reaped", "dead", "finished-orphans"):
        for _ in range(20):
            with Run() as run:
                run.start(mode).expect(f"exited 0 alone ended {CLEAN}")


@case("more dead children than the guard looks at", only="linux")
def _():
    # This guard looks at 20 children, where the shipped one looks at 4096.
    for count, others in ((20, "alone"), (21, "children")):
        with Run(binary="few") as run:
            run.start("dead", str(count)).expect(f"exited 0 {others} ended {CLEAN}")


def end_program_of_chain(kind, delay, binary="guard"):
    with Run(binary=binary) as run:
        run.start("chain", kind, "20000", wait=b"ready").marked()
        time.sleep(delay)
        os.kill(next(iter(run.marks())), signal.SIGKILL)
        run.expect(f"signaled 9 children ended {CLEAN}")
        assert run.data["out"] == b"ready", ("ended by itself", run.data["out"])


@case("a chain that runs when the program ends", heavy=True)
def _():
    # At any look the chain may be handing over from a dead process to a new one.
    for kind in ("group", "session") if LINUX else ("group",):
        for i in range(100):
            end_program_of_chain(kind, 0.0003 * (i % 20))


@case("a chain that hands over at every look", heavy=True)
def _():
    # This guard finds the process that it listed dead; the later ones end by the signal to the group.
    for i in range(10):
        end_program_of_chain("group", 0.001 * i, "drowsy")


@case("orphans are reaped while the program runs", only="linux")
def _():
    with Run() as run:
        run.start("orphans", wait=b"ready").marked()
        time.sleep(0.3)
        listed = Path(f"/proc/{run.pid}/task/{run.pid}/children").read_text().split()
        assert [int(pid) for pid in listed] == list(run.marks()), (listed, run.marks())
        run.send(b"\0")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


def storms(mode, kinds, rounds, size):
    worst = 0
    for kind in kinds:
        for i in range(rounds):
            with Run() as run:
                run.start(mode, kind, size, wait=b"ready")
                time.sleep(0.001 + 0.004 * i)
                began = time.monotonic()
                run.send(b"\0")
                got = run.record()
                worst = max(worst, time.monotonic() - began)
                assert got.startswith("signaled 9 ") and got.endswith(f" stopped {CLEAN}"), got
                run.gone()  # the chain holds the outputs, and "end" would say that it ended by itself
                assert run.data["out"] == b"ready", ("ended by itself", run.data["out"])
    print(f"  slowest cleanup {worst:.3f} s", flush=True)


@case("a fork chain in the group", heavy=True)
def _():
    storms("chain", ("group",), 25, "20000")


@case("a storm in the group", heavy=True)
def _():
    storms("storm", ("group",), 10, "8")


@case("fork chains and storms in new sessions", only="linux", heavy=True)
def _():
    storms("chain", ("session",), 25, "20000")
    storms("storm", ("session",), 10, "10")


@case("what cannot be ended is unconfirmed")
def _():
    # This guard's SIGKILL does nothing.
    with Run(binary="unkillable") as run:
        began = time.monotonic()
        assert run.start("tree", "exit", "child").record() == "exited 0 children ended unconfirmed", run.data
        assert CLEANUP - 0.1 < time.monotonic() - began < APPLICATION_WAIT, time.monotonic() - began
        assert [run.marks()[pid][0] for pid in run.alive()] == ["child"], run.marks()
    # The program itself is still alive: its status is unknown, so there is no record.
    with Run(binary="unkillable") as run:
        run.start("silent").marked().send(b"\0")
        assert run.exit() == LOST, run.status
        run.wait(lambda: "report" not in run.fds, "end of the report")
        assert run.data["report"] == b"R", run.data
        if LINUX:  # the parent-death signal is the kernel's
            run.wait(lambda: not run.alive(), "end of the program", 2)
        else:
            assert len(run.alive()) == 1, run.alive()


@case("a guard that can no longer watch its children")
def _():
    # It ends the tree all the same, but knows too little for a record.
    for kinds in (("child",), ("child", "setsid") if LINUX else ("grandchild",)):
        with Run(binary="unwatched") as run:
            run.start("tree", "stay", *kinds, wait=b"ready").marked(2).send(b"\0")
            assert run.exit() == LOST, run.status
            run.wait(lambda: "report" not in run.fds, "end of the report")
            assert run.data["report"] == b"R", run.data
            run.gone()


# --- The guard, its record and the application ---

@case("the program cannot add a record")
def _():
    with Run() as run:
        run.start("forge").expect(f"exited 7 alone ended {CLEAN}")
        assert run.data["out"] == b"0", ("places that took a record", run.data["out"])


@case("the guard's descriptors are closed to the same user", only="linux")
def _():
    assert os.geteuid() != 0, "run as an ordinary user"
    with Run() as run:
        run.start("silent").marked()
        try:
            os.open(f"/proc/{run.pid}/fd/4", os.O_WRONLY | os.O_NONBLOCK)
            raise AssertionError("opened the report of the guard")
        except PermissionError:
            pass


@case("signals to the guard")
def _():
    # Before the program: SIGTERM changes nothing, and after SIGKILL nothing starts.
    with Run() as run:
        run.ready()
        os.kill(run.pid, signal.SIGTERM)
        time.sleep(0.02)
        assert not run.exited(), run.status
        run.start("exit", "0").expect(f"exited 0 alone ended {CLEAN}")
    with Run() as run:
        run.ready()
        os.kill(run.pid, signal.SIGKILL)
        run.nothing_ran(-signal.SIGKILL)
    with Run() as run:
        run.start("silent").marked()
        assert os.getsid(run.pid) == run.pid
        for number_ in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT, signal.SIGPIPE, signal.SIGCHLD):
            os.kill(run.pid, number_)
            time.sleep(0.02)
        assert not run.exited() and len(run.alive()) == 2, run.alive()
        run.send(b"\0")
        run.expect(f"signaled 9 alone stopped {CLEAN}")


def killed_guard():
    run = Run()
    run.start("silent").marked()
    os.kill(run.pid, signal.SIGKILL)
    assert run.exit() == -signal.SIGKILL
    run.wait(lambda: "report" not in run.fds, "end of the report")
    assert run.data["report"] == b"R", run.data
    return run


@case("a killed guard leaves no record")
def _():
    with killed_guard():
        pass


@case("the program dies with its guard", only="linux")
def _():
    with killed_guard() as run:
        run.wait(lambda: not run.alive(), "end of the program", 2)


@case("a guard that died before the parent-death signal was set", only="linux")
def _():
    # This guard's child waits for a second right after the fork.
    with Run(binary="late") as run:
        children = Path(f"/proc/{run.pid}/task/{run.pid}/children")
        run.ready()
        assert not children.read_text().split()
        began = time.monotonic()
        run.send(frame(["fixture", "silent", run.tag]))
        run.wait(lambda: children.read_text().split(), "fork")
        os.kill(run.pid, signal.SIGKILL)
        assert time.monotonic() - began < 0.9, "too slow to judge"
        assert run.exit() == -signal.SIGKILL
        run.wait(lambda: "err" not in run.fds, "end of the output")
        assert run.data["err"] == b"", run.data
        run.gone()


@case("the application is killed")
def _():
    # An intermediate process holds the only end of the control stream.
    for kind in ("child", "ignore"):
        told, tell = os.pipe()
        with Run() as run:
            run.start("tree", "stay", kind, wait=b"ready").marked(2)
            holder = os.fork()
            if holder == 0:
                os.write(tell, b"x")
                signal.pause()
                os._exit(0)
            run.close("control")
            os.read(told, 1)
            time.sleep(0.1)
            assert not run.exited() and len(run.alive()) >= 3, run.alive()
            os.kill(holder, signal.SIGKILL)
            os.waitpid(holder, 0)
            assert re.fullmatch(f"signaled 9 \\w+ stopped {CLEAN}", run.record()), run.data
            run.gone()
        os.close(told)
        os.close(tell)


@case("both ends closed at each phase")
def _():
    def both(run):
        run.close("control")
        run.close("report")
    with Run() as run:  # before the ready byte, or just after it
        both(run)
        assert run.exit() in (14, STOPPED), run.status
        run.gone()
    for size in (0, 7, 50):
        with Run() as run:
            run.ready().send(frame(ARGV)[:size])
            both(run)
            assert run.exit() == STOPPED, run.status
            run.gone()
    with Run() as run:
        run.start("tree", "stay", "child", wait=b"ready").marked(2)
        both(run)
        assert run.exit() == RECORD, run.status
        run.gone()


def fill(run):
    """Fills the report. The guard has the same open file: its flags are left as they were."""
    blocking = os.get_blocking(run.report_writer)
    os.set_blocking(run.report_writer, False)
    try:
        while True:
            os.write(run.report_writer, b"x")
    except BlockingIOError:
        os.set_blocking(run.report_writer, blocking)


def unread_end(run, began, least):
    """The guard gives up its record in time, without the report being read."""
    while not run.exited():
        assert time.monotonic() < began + WAIT, "the guard did not end"
        time.sleep(0.01)
    assert run.status == RECORD and least < time.monotonic() - began < APPLICATION_WAIT, (
        run.status, time.monotonic() - began)


@case("a report that nobody reads")
def _():
    # Something else holds the pipe: the guard gives up its record in time.
    with Run(keep_report=True) as run:
        run.start("silent").marked()
        fill(run)
        began = time.monotonic()
        run.send(b"\0")
        unread_end(run, began, REPORT - 0.1)
    # The longest end: something that cannot be ended, and then the same report.
    with Run(keep_report=True, binary="unkillable") as run:
        run.ready()
        fill(run)
        began = time.monotonic()
        run.send(frame(["fixture", "tree", run.tag, "exit", "child"]))
        unread_end(run, began, CLEANUP + REPORT - 0.1)


@case("probe")
def _():
    for _ in range(5):
        with Run(("--probe",), missing=(5,)) as run:
            assert run.exit() == 0, (run.status, run.data)
            run.wait(lambda: "report" not in run.fds, "end of the report")
            assert run.data == {"out": b"", "err": b"", "report": f"v1 probe {CLEAN}\n".encode()}, run.data
            run.gone()


NO_FRAME = "no frame within 30 s"


def main():
    names = options.only
    known = {name for name, *_ in cases}
    known.add(NO_FRAME)
    assert set(names) <= known, set(names) - known
    if options.list:
        for name, only, heavy, _ in cases:
            print(name, only or "both", "heavy" if heavy else "", sep="\t")
        return 0
    failures, silent, ended = [], None, None
    if not names or NO_FRAME in names:
        # The time for the first byte of a frame passes while the cases run.
        silent, began = Run().ready(), time.monotonic()
    for name, only, heavy, function in cases:
        if names and name not in names or heavy and options.light:
            continue
        if only and (only == "linux") != LINUX:
            print("NOT RUN", name, f"({only} only)", flush=True)
            continue
        try:
            function()
            print("PASS", name, flush=True)
        except (AssertionError, OSError) as error:
            failures.append(name)
            print("FAIL", name, repr(error)[:600], flush=True)
        if silent and ended is None and silent.exited():
            ended = time.monotonic() - began
    if silent:
        try:
            with silent as run:
                run.wait(run.exited, "end without a frame", FIRST_BYTE + 15)
                run.nothing_ran(SLOW)
                ended = ended or time.monotonic() - began
                assert ended >= FIRST_BYTE - 1, ("ended early", ended)
            print("PASS", NO_FRAME, flush=True)
        except AssertionError as error:
            failures.append(NO_FRAME)
            print("FAIL", NO_FRAME, repr(error)[:600], flush=True)
    print(f"{len(failures)} failed" if failures else "all passed", flush=True)
    return bool(failures)


with tempfile.TemporaryDirectory(prefix="fw-guard-") as directory:
    scratch = Path(directory).resolve()
    work = scratch / "work"
    work.mkdir()
    work.chmod(0o500)
    for name in ("guard", "unkillable", "late", "unwatched", "drowsy", "sleepy", "halting", "unadopted", "unlisted", "few"):
        shutil.copy(getattr(options, name), scratch / name)
        (scratch / name).chmod(0o700)
    code = main()
sys.exit(code)
