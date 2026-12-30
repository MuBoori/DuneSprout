"""Startup of the process runner (outbound-02 Task 4): settings, guard copy, probe, program checks and held files.

    test_startup.py PROBE BOOTSTRAP GUARD FIXTURE [--only TEXT]

PROBE is startup_probe.exe and BOOTSTRAP bootstrap_probe.exe, the entry point
with the pinned digest. GUARD is the built guard. FIXTURE is any native program:
startup never starts it, and only one case here does. A stand-in guard is a script, accepted
by its own digest, that gives a chosen answer to --probe. Every operator file
lies in a private directory at its real path, because startup refuses others.
A case that only one system or only root can judge prints "NOT RUN" elsewhere.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from child_output import rest  # noqa: E402

LINUX = sys.platform.startswith("linux")
ROOT = os.geteuid() == 0
arguments = sys.argv[1:]
only = arguments.pop() if "--only" in arguments else ""
arguments = [a for a in arguments if a != "--only"]
PROBE, BOOTSTRAP, GUARD, FIXTURE = (Path(a).resolve() for a in arguments)
CLEAN, OTHER = ("tree_clean", "group_clean") if LINUX else ("group_clean", "tree_clean")
READY = {"cleanup": CLEAN, "address_space_limit": LINUX}
NAMES = ["a-tool", "b-tool", "c-tool"]
HEADER = "framework.process.programs.v1\n"
# The rest of the caller's environment stays out, but the run has to be on the Eio backend that was asked for.
BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}
failures, count = [], 0


def case(name, runs=True, why=""):
    def register(function):
        if only not in name:
            return
        if not runs:
            print("NOT RUN", name, f"({why})", flush=True)
            return
        try:
            function()
            left = os.listdir(work)
            assert not left, ("left in the work directory", left)
            assert not running(), ("left running", running())
            print("PASS", name, flush=True)
        except (AssertionError, OSError, KeyError, subprocess.TimeoutExpired) as error:
            failures.append(name)
            print("FAIL", name, repr(error)[:900], flush=True)
            for entry in work.iterdir():
                discard(entry)
    return register


def same(got, expected, *about):
    """[got] is computed once, so what is printed is what was judged."""
    assert got == expected, (got, "expected", expected, *about)


def running():
    """Every process started from a file of this test, by its command line."""
    if LINUX:
        lines = []
        for entry in Path("/proc").glob("[0-9]*/cmdline"):
            try:
                lines.append(entry.read_bytes().replace(b"\0", b" ").decode(errors="replace"))
            except OSError:
                pass  # it ended
    else:
        lines = subprocess.run(["ps", "-axww", "-o", "command="], capture_output=True, text=True, check=True,
                               timeout=20).stdout.splitlines()
    assert any("test_startup.py" in line for line in lines), "this process is not listed"
    return [line for line in lines if base.name in line]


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


def directory(name="directory", mode=0o700):
    path = fresh(name)
    path.mkdir()
    path.chmod(mode)
    return path


def place(content, name="tool", mode=0o500, parent=None):
    path = (parent or directory()) / name
    path.write_bytes(content if isinstance(content, bytes) else Path(content).read_bytes())
    path.chmod(mode)
    return path


def line(name, path, sha256=None):
    return f"program={name} path={path} sha256={sha256 or digest(path)}\n"


def programs(*lines, raw=None, mode=0o600, parent=None):
    return place((raw if raw is not None else HEADER + "".join(lines)).encode(), "programs.txt", mode, parent)


class Started:
    """One startup_probe. Commands go in one at a time while the callback runs."""

    def __init__(self, guard=None, sha256=None, file=None, environment="development", mode="ask", work_directory=None,
                 umask=0o077, probe=PROBE, **variables):
        guard = guard or real_guard
        self.began = time.monotonic()
        self.child = subprocess.Popen(
            [probe, guard, sha256 or (digest(guard) if os.path.isfile(guard) else "0" * 64), work_directory or work,
             file or good, environment, mode], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, umask=umask, env={"PATH": "/usr/bin:/bin", "FW_SENTINEL": "secret", **BACKEND,
                                                   **variables})
        self.line = self.child.stdout.readline()
        self.elapsed, self.at = time.monotonic() - self.began, time.time()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.child.kill()
        rest(self.child)

    def states(self, names=NAMES):
        assert self.line, rest(self.child)
        for hidden in ("/", *(digest(path) for path in (real_guard, tool))):
            assert hidden not in self.line, ("a path or a digest in the status", self.line)
        entries = json.loads(self.line)
        assert [entry["name"] for entry in entries] == names, entries
        states = []
        for entry in entries:
            del entry["name"]
            if "disabled" in entry:
                assert set(entry) == {"disabled"}, entry
                states.append(entry["disabled"])
            else:
                assert entry == READY, entry
                states.append("ready")
        return states

    def ask(self, *words):
        self.child.stdin.write(" ".join(words) + "\n")
        self.child.stdin.flush()
        answer = self.child.stdout.readline()
        assert answer, ("no answer", words, rest(self.child))
        return json.loads(answer)

    def launch(self, name):
        """What a run of the program would get."""
        got = self.ask("admit", name)
        assert isinstance(got, dict), (name, got)
        return got

    def finish(self):
        """What is printed after the callback."""
        out, err = rest(self.child)
        assert (self.child.returncode, err) == (0, ""), (self.child.returncode, err)
        return out.splitlines()


def states(**values):
    with Started(mode="plain", **values) as run:
        got, more = run.states(), run.finish()
        assert more == [], more
        states.elapsed, states.at = run.elapsed, run.at
        return got


def all_disabled(reason, label="", **values):
    got = states(**values)
    assert got == [reason] * 3, (label, got, "expected", reason)


def answers(script):
    """A stand-in guard."""
    return place(("#!/bin/sh\n" + script + "\n").encode(), "guard")


def ended(pid, kill=False, within=10):
    """The process is gone and reaped."""
    until = time.monotonic() + within
    try:
        if kill:
            os.kill(pid, signal.SIGKILL)
        while True:
            os.kill(pid, 0)
            assert time.monotonic() < until, ("still there", pid)
            time.sleep(0.01)
    except ProcessLookupError:
        pass


def says(text, status=0):
    return answers(f"printf '{text}' >&4; exit {status}")


base = Path(tempfile.mkdtemp(prefix="fw-process-startup-")).resolve()
work = directory("work")
real_guard = place(GUARD, "guard")
tool = place(FIXTURE)
good = programs(line("a-tool", tool))


# --- The status and the environment ---

@case("ready and not configured")
def _():
    same(states(), ["ready", "not_configured", "not_configured"])
    same(states(file=programs(*(line(name, tool) for name in NAMES))), ["ready"] * 3)
    all_disabled("not_configured", file=programs())
    all_disabled("not_configured", guard="-", sha256="-")


@case("production needs a contained tree")
def _():
    expected = ["ready", "not_configured", "not_configured"]
    if LINUX and ROOT:
        expected = ["guard_refused"] * 3
    elif not LINUX:
        expected = ["containment_unavailable"] * 3
    same(states(environment="production"), expected)
    same(states(environment="test"), ["ready", "not_configured", "not_configured"])


@case("root in production is refused before the guard runs", ROOT, "root only")
def _():
    ran = fresh("ran")
    guard = answers(f"touch {ran}; printf 'v1 probe {CLEAN}\\n' >&4")
    all_disabled("guard_refused", guard=guard, environment="production")
    assert not ran.exists(), "the guard ran"
    same(states(guard=guard)[0], "ready")
    assert ran.exists(), "the guard did not run"


@case("the entry point pins the built guard and reads FRAMEWORK_ENV")
def _():
    def entry(guard, environment):
        run = subprocess.run([BOOTSTRAP, guard, work, good], capture_output=True, text=True, timeout=60,
                             env={"PATH": "/usr/bin:/bin", **BACKEND, **environment})
        assert (run.returncode, run.stderr) == (0, ""), run
        first, second, name, admitted = run.stdout.splitlines()
        assert first == second and "/" not in first, run.stdout
        state, = json.loads(first)
        assert state.pop("name") == "a-tool"
        assert admitted == state.get("disabled", "ready"), run.stdout
        return state.get("disabled", state), name
    in_production = READY if LINUX and not ROOT else {"disabled": "guard_refused"} if LINUX else {
        "disabled": "containment_unavailable"}
    in_production = in_production.get("disabled", in_production)
    same(entry(real_guard, {"FRAMEWORK_ENV": "development"}), (READY, "development"))
    same(entry(real_guard, {"FRAMEWORK_ENV": "test"}), (READY, "test"))
    for environment in ({}, {"FRAMEWORK_ENV": "production"}, {"FRAMEWORK_ENV": "nonsense"}):
        same(entry(real_guard, environment), (in_production, "production"), environment)
    other = place(GUARD.read_bytes() + b"x", "guard")
    same(entry(other, {"FRAMEWORK_ENV": "development"}), ("guard_refused", "development"))


# --- The guard ---

@case("guard custody and digest")
def _():
    all_disabled("guard_refused", "another digest", sha256="0" * 64)
    all_disabled("guard_refused", "upper case", sha256=digest(real_guard).upper())
    all_disabled("guard_refused", "missing", guard=fresh("missing"))
    link = fresh("link")
    link.symlink_to(real_guard)
    all_disabled("guard_refused", "symlink", guard=link)
    for mode in (0o520, 0o502, 0o400):
        all_disabled("guard_refused", oct(mode), guard=place(GUARD, "guard", mode))
    all_disabled("guard_refused", "directory", guard=place(GUARD, "guard", parent=directory(mode=0o777)))
    for mode in (0o770, 0o705, 0o750):
        shared = directory("work", mode)
        all_disabled("guard_refused", oct(mode), work_directory=shared)
        same(os.listdir(shared), [])
    all_disabled("guard_refused", "no work directory", work_directory=fresh("missing"))


@case("a guard of at most 32 MiB")
def _():
    # The shell has ended before it comes to the padding.
    start = f"#!/bin/sh\nprintf 'v1 probe {CLEAN}\\n' >&4\nexit 0\n".encode()
    for size, state in ((32 * 1024 * 1024, "ready"), (32 * 1024 * 1024 + 1, "guard_refused")):
        same(states(guard=place(start + b"#" * (size - len(start)), "guard"))[0], state, size)


@case("only exit status 0 with the exact line of this system is a success")
def _():
    clean = f"v1 probe {CLEAN}\\n"
    same(states(guard=says(clean))[0], "ready")
    for text, status, reason in (
            (clean, 13, "containment_unavailable"), (clean, 20, "containment_unavailable"),
            ("v1 probe refused\\n", 13, "containment_unavailable"), ("", 13, "containment_unavailable"),
            ("v1 probe refused\\n", 20, "containment_unavailable"),
            (clean, 1, "guard_refused"), (clean, 12, "guard_refused"), (clean, 19, "guard_refused"), ("", 10, "guard_refused"),
            ("", 0, "guard_refused"), (clean + clean, 0, "guard_refused"), (f"v1 probe {CLEAN}", 0, "guard_refused"),
            (f"v1 probe {OTHER}\\n", 0, "guard_refused"), ("v1 probe refused\\n", 0, "guard_refused"),
            (clean + "x" * 4000, 0, "guard_refused")):
        for environment in ("development", "production"):
            if ROOT and environment == "production":
                reason = "guard_refused"
            all_disabled(reason, (text, status, environment), guard=says(text, status), environment=environment)
    all_disabled("guard_refused", "ended by a signal", guard=answers(f"printf '{clean}' >&4; kill -TERM $$"))
    all_disabled("guard_refused", "on standard output", guard=answers(f"printf '{clean}'"))
    all_disabled("guard_refused", "not executable at all", guard=place(b"\0\1\2\3" * 8, "guard"))


@case("the guard's copy is asked once, in the working directory, with a fixed environment")
def _():
    told = fresh("told")
    guard = answers(f'echo "$0|$*|$(pwd)|$(ls -ld . | cut -c1-10)|$(/usr/bin/env | grep -v "^_=\\|^PWD=\\|^SHLVL=\\|^OLDPWD=")'
                    f'" >> {told}; printf \'v1 probe {CLEAN}\\n\' >&4')
    with Started(guard=guard) as run:
        same(run.states()[0], "ready")
        launch = run.launch("a-tool")
        run.finish()
    path, words, where, mode, environment = told.read_text()[:-1].split("|")
    assert (path, where) == (launch["guard"], launch["directory"]), (told.read_text(), launch)
    assert (words, mode, environment) == ("--probe", "dr-x------", "LC_ALL=C"), told.read_text()


@case("the guard's three streams are /dev/null, not the application's")
def _():
    # The probe's own standard input stays open here, so an inherited one would block cat until the time limit.
    told = fresh("told")
    guard = answers(f"cat > {told}; echo out; echo error >&2; printf 'v1 probe {CLEAN}\\n' >&4")
    with Started(guard=guard) as run:
        same(run.states()[0], "ready")
        same(told.read_bytes(), b"")
        assert run.elapsed < 5, run.elapsed
        run.launch("a-tool")
        run.finish()  # nothing on its standard error


@case("a guard that does not answer is ended after 10 s, and startup stops there")
def _():
    told = fresh("told")
    guard = answers(f"echo $$ >> {told}; exec /bin/sleep 60")
    with Started(guard=guard, file=programs(raw="not a program file")) as run:
        same(run.states(), ["guard_refused"] * 3)
        assert 9.5 < run.elapsed < 20, run.elapsed
        pid, = told.read_text().split()  # one line: asked once
        ended(int(pid), within=0)
        run.finish()


@case("private copy and working directory")
def _():
    # The bit that a setgid directory hands on, on Linux, and a umask that takes the owner's.
    for umask, mode in ((0o077, 0o700), (0, 0o700), (0o477, 0o700), (0o077, 0o2700)):
        parent = directory("work", mode)
        with Started(work_directory=parent, umask=umask) as run:
            same(run.states()[0], "ready", oct(umask), oct(mode))
            launch = run.launch("a-tool")
            made, = parent.iterdir()
            assert made.name.startswith("fw-process-guard-"), made
            if umask != 0o477:  # that one leaves the outer directory unreadable
                assert sorted(entry.name for entry in made.iterdir()) == ["guard", "work"]
                same(oct(stat.S_IMODE(made.stat().st_mode) & 0o777), "0o700")
            same((launch["guard"], launch["directory"]), (str(made / "guard"), str(made / "work")))
            same(oct(stat.S_IMODE((made / "guard").stat().st_mode)), "0o500")
            same(digest(made / "guard"), digest(real_guard))
            same(oct(stat.S_IMODE((made / "work").stat().st_mode)), "0o500")
            same(os.listdir(made / "work"), [])
            run.finish()
        same(os.listdir(parent), [])


# --- The program file ---

@case("a refused program file disables every program")
def _():
    a, b = line("a-tool", tool), line("b-tool", tool)
    text = HEADER + a + b
    same(states(file=programs(raw=text)), ["ready", "ready", "not_configured"])
    linked, link = programs(raw=text), fresh("link")
    os.link(linked, fresh("second"))
    link.symlink_to(programs(raw=text))
    for label, file in (
            ("duplicate", programs(a, a)), ("order", programs(b, a)), ("unknown name", programs(a, line("d-tool", tool))),
            ("comment", programs("# note\n", a)), ("no newline", programs(raw=text[:-1])), ("CRLF", programs(raw=text.replace("\n", "\r\n"))),
            ("digest", programs(line("a-tool", tool, digest(tool).upper()))), ("relative", programs(line("a-tool", "tool", "0" * 64))),
            ("header", programs(raw=a)), ("empty", programs(raw="")), ("too long", programs(raw=text + "#" * 16384)),
            ("group-writable", programs(raw=text, mode=0o620)), ("world-writable", programs(raw=text, mode=0o602)),
            ("open directory", programs(raw=text, parent=directory(mode=0o777))), ("two links", linked), ("symlink", link),
            ("missing", fresh("missing")), ("directory", directory())):
        all_disabled("program_file_invalid", label, file=file)


@case("a program file of at most 16 KiB")
def _():
    # Well-formed lines of missing programs, so that only the size can refuse the file.
    names = [f"p{i:02d}" for i in range(64)]
    def text(size):
        fixed = len(HEADER) + sum(len(f"program={name} path=/{name} sha256={'0' * 64}\n") for name in names)
        each, more = divmod(size - fixed, 64)
        lines = [f"program={name} path=/{name}{'x' * (each + (i < more))} sha256={'0' * 64}\n" for i, name in enumerate(names)]
        raw = HEADER + "".join(lines)
        assert len(raw) == size
        return raw
    for size, reason in ((16384, "path_refused"), (16385, "program_file_invalid")):
        with Started(file=programs(raw=text(size)), mode="wide") as run:
            same(run.states(names), [reason] * 64, size)
            run.finish()


# --- The programs ---

def grown(path, size):
    with path.open("r+b") as file:
        file.truncate(size)


def refused_program(label, path, reason, sha256=None):
    """Only that program is disabled."""
    got = states(file=programs(line("a-tool", path, sha256), line("b-tool", tool)))
    assert got == [reason, "ready", "not_configured"], (label, got)


@case("program custody")
def _():
    native = Path(FIXTURE).read_bytes()
    some = digest(tool)
    refused_program("missing", fresh("missing"), "path_refused", some)
    refused_program("directory", directory(), "path_refused", some)
    link = fresh("link")
    link.symlink_to(tool)
    refused_program("symlink", link, "path_refused", some)
    linked = fresh("linked")
    linked.symlink_to(tool.parent)
    refused_program("symlinked directory", linked / "tool", "path_refused", some)
    for mode in (0o520, 0o502, 0o400, 0o4500, 0o2500, 0o4755):
        path = place(native, mode=mode)
        assert stat.S_IMODE(path.stat().st_mode) == mode, oct(mode)
        refused_program(oct(mode), path, "path_refused")
    refused_program("open directory", place(native, parent=directory(mode=0o777)), "path_refused")
    hard = place(native)
    os.link(hard, fresh("second"))
    refused_program("two links", hard, "path_refused")
    refused_program("empty", place(b""), "path_refused")
    large = place(native, mode=0o700)
    grown(large, 256 * 1024 * 1024 + 1)
    refused_program("over 256 MiB", large, "path_refused", some)
    refused_program("digest", tool, "digest_mismatch", digest(real_guard))


@case("only a native program")
def _():
    for label, content in (("script", b"#!/bin/sh\nexit 0\n"), ("script without #!", b"exit 0\n"), ("one byte", b"\x7f"),
                           ("short", b"\x7fEL"), ("java class", bytes.fromhex("cafebabe00000034") + b"\0" * 64),
                           ("the other system's", bytes.fromhex("cffaedfe0c000001") if LINUX else b"\x7fELF\2\1\1\0"),
                           ("magic later", b"\n" + Path(FIXTURE).read_bytes())):
        refused_program(label, place(content), "not_native")
    others = [b"\x7fELF"] if LINUX else [bytes.fromhex(magic) for magic in
                                        ("cffaedfe0c000001", "cefaedfe07000000", "cafebabe00000002", "cafebabf00000001")]
    for magic in others:
        path = place(magic + b"\0" * 64)
        same(states(file=programs(line("a-tool", path)))[0], "ready", magic)


@case("refused names")
def _():
    for name in ("sh", "python3.13t", "BASH", "git-lfs", "nodejs", "-tool", "t\u00f6ol"):
        refused_program(name, place(FIXTURE, name), "name_refused")
    for name in ("shell", "tool-sh", "Tool_2.1"):
        same(states(file=programs(line("a-tool", place(FIXTURE, name))))[0], "ready", name)
    # The name is judged before the file.
    refused_program("missing", directory() / "bash", "name_refused", "0" * 64)


# --- Files that have just changed ---

def aged(*paths):
    """Wait until none of them counts as freshly changed."""
    time.sleep(max(0.0, max(path.stat().st_ctime for path in paths) + 1.1 - time.time()))


# Judged by the change time of the file itself, so a slow host cannot make them fail.
@case("startup waits until a file that has just changed is 1 s old")
def _():
    aged(real_guard, tool)
    for label, values in (
            ("one program", lambda: (None, [place(FIXTURE)])),
            ("three programs", lambda: (None, [place(FIXTURE) for _ in NAMES])),
            ("the guard", lambda: (place(GUARD, "guard"), [tool])),
            ("both", lambda: (place(GUARD, "guard"), [place(FIXTURE)]))):
        guard, paths = values()
        file = programs(*(line(name, path) for name, path in zip(NAMES, paths)))
        same(states(guard=guard, file=file)[:len(paths)], ["ready"] * len(paths), label)
        changed = max(path.stat().st_ctime for path in [*paths, *([guard] if guard else [])])
        assert states.at >= changed + 1, (label, "ready too early", states.at - changed)


@case("a file that is still too young after the wait, at most 1 s in all, is refused")
def _():
    # Changed again whenever its change time is 0.1 s old, so every check finds it young.
    path = place(FIXTURE)
    file = programs(line("a-tool", path), line("b-tool", tool))
    aged(real_guard, tool)
    path.chmod(0o500)
    with subprocess.Popen([sys.executable, "-c", "import os, sys, time\nuntil = time.time() + 15\nwhile time.time() < until:\n"
                           "    if time.time() - os.stat(sys.argv[1]).st_ctime >= .1: os.chmod(sys.argv[1], 0o500)\n"
                           "    time.sleep(.01)", path]) as changing:
        try:
            same(states(file=file), ["changed", "ready", "not_configured"])
        finally:
            changing.kill()
    # In the future: the startup's clock is behind. The guard is judged first.
    same(states(FW_CLOCK_BEHIND="3600"), ["guard_refused"] * 3)
    # The guard and the other program are old for the slow clock, and this one is 1.5 s in its future.
    time.sleep(max(0.0, max(real_guard.stat().st_ctime, tool.stat().st_ctime) + 3 - time.time()))
    path = place(FIXTURE)
    got = states(file=programs(line("a-tool", path), line("b-tool", tool)),
                 FW_CLOCK_BEHIND=str(time.time() - path.stat().st_ctime + 1.5))
    assert got == ["changed", "ready", "not_configured"], got


def large(name="tool"):
    """A native-looking file that takes a while to hash."""
    path = place(b"\x7fELF" if LINUX else bytes.fromhex("cffaedfe0c000001"), name, mode=0o700)
    grown(path, 200 * 1024 * 1024)
    path.chmod(0o500)
    return path


@case("a write while a program is being checked is seen as a change")
def _():
    path = large()
    file = programs(line("a-tool", path))
    told = fresh("told")
    guard = answers(f"printf 'v1 probe {CLEAN}\\n' >&4; echo > {told}")
    aged(path, guard)
    # Too early or too late a change shows nothing, so a miss is tried again.
    for _ in range(4):
        with subprocess.Popen([sys.executable, "-c", "import os, sys, time\nwhile not os.path.exists(sys.argv[1]): time.sleep(.01)\n"
                               "time.sleep(.3); os.chmod(sys.argv[2], 0o500)", told, path]):
            with Started(guard=guard, file=file) as run:
                same(run.states()[0], "ready")
                got = run.ask("admit", "a-tool")
                run.finish()
        if got == "changed":
            return
        told.unlink()
        aged(path)
    assert False, "the change was never seen"


@case("a cancelled startup stops between two files")
def _():
    paths = [large(), large(), large()]
    file = programs(*(line(name, path) for name, path in zip(NAMES, paths)))
    told = fresh("told")
    guard = answers(f"printf 'v1 probe {CLEAN}\\n' >&4; echo > {told}")
    aged(guard, *paths)
    with Started(guard=guard, file=file, mode="cancel", FW_CANCEL_AFTER=str(told)) as run:
        # Without a stop the states are printed.
        assert run.line == "cancelled 0\n", (run.line, run.finish())
        same(run.finish(), [])


# --- Before each run ---

def rename_over(path):
    os.rename(place(path, mode=0o500), path)


def rewrite(path):
    """The same length, and the modification time put back."""
    before = path.stat()
    path.chmod(0o700)
    with path.open("r+b") as file:
        file.seek(-1, os.SEEK_END)
        last = file.read(1)
        file.seek(-1, os.SEEK_END)
        file.write(bytes([last[0] ^ 1]))
    path.chmod(0o500)
    os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))


def exchange_directory(path):
    """The open file stays as it was: only its path names another one."""
    other = directory("other")
    shutil.copy2(path, other / path.name)
    os.rename(path.parent, fresh("old"))
    os.rename(other, path.parent)


@case("a changed program is disabled until restart, and only that one")
def _():
    for label, change in (("rename over", rename_over), ("hard link added", lambda path: os.link(path, fresh("second"))),
                          ("content rewritten", rewrite), ("the same mode set again", lambda path: path.chmod(0o500)),
                          ("removed", os.unlink), ("its directory exchanged", exchange_directory),
                          ("longer", lambda path: (path.chmod(0o700), grown(path, path.stat().st_size + 1)))):
        path = place(FIXTURE)
        with Started(file=programs(line("a-tool", path), line("b-tool", tool))) as run:
            same(run.states()[:2], ["ready", "ready"])
            launch = run.launch("a-tool")
            assert (launch["path"], launch["base_name"], launch["content"]) == (str(path), "tool", digest(tool)), launch
            # Reading and executing it is no change.
            path.read_bytes()
            subprocess.run([path], stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
            run.launch("a-tool")
            change(path)
            same(run.ask("admit", "a-tool"), "changed", label)
            path.unlink(missing_ok=True)
            place(FIXTURE, parent=path.parent)
            same(run.ask("admit", "a-tool"), "changed", label, "enabled again")
            run.launch("b-tool")
            run.finish()


@case("a changed working directory disables every program until restart")
def _():
    def replaced(path):
        second = path.parent / "second"
        second.mkdir()  # beside the first one, so that it is not given the same number
        path.chmod(0o700)
        os.rename(second, path)
        path.chmod(0o500)

    def file_in(path):
        path.chmod(0o700)
        (path / "file").write_bytes(b"")
        path.chmod(0o500)

    def restored(path):
        path.chmod(0o700)
        for entry in path.iterdir():
            entry.unlink()
        path.chmod(0o500)

    def linked(path):
        """The path leads to the very same directory."""
        os.rename(path, path.parent / "second")
        path.symlink_to("second")

    def unlinked(path):
        if path.is_symlink():
            path.unlink()
            os.rename(path.parent / "second", path)

    for label, change in (("a link to it", linked), ("mode", lambda path: path.chmod(0o700)), ("sticky", lambda path: path.chmod(0o1500)),
                          ("a file", file_in), ("replaced", replaced), ("removed", os.rmdir)):
        with Started(file=programs(line("a-tool", tool), line("b-tool", tool))) as run:
            path = Path(run.launch("a-tool")["directory"])
            change(path)
            same(run.ask("admit", "b-tool"), "guard_refused", label)
            unlinked(path)
            if path.exists():
                restored(path)
            else:
                path.mkdir(mode=0o500)
            # The other program was not asked for in between.
            same(run.ask("admit", "a-tool"), "guard_refused", label, "only one program disabled")
            same(run.ask("admit", "b-tool"), "guard_refused", label, "enabled again")
            same(run.ask("admit", "c-tool"), "not_configured", label)
            run.finish()


def longer(path):
    path.chmod(0o700)
    grown(path, path.stat().st_size + 1)
    path.chmod(0o500)


@case("a changed copy of the guard disables every program until restart")
def _():
    for label, change in (("rename over", rename_over), ("content rewritten", rewrite), ("longer", longer),
                          ("the same mode set again", lambda path: path.chmod(0o500)),
                          ("hard link added", lambda path: os.link(path, fresh("second"))),
                          ("a link to it", lambda path: (os.rename(path, fresh("moved")),
                                                         path.symlink_to(base / f"{count}-moved"))),
                          ("removed", os.unlink)):
        with Started(file=programs(line("a-tool", tool), line("b-tool", tool))) as run:
            copy = Path(run.launch("a-tool")["guard"])
            # Reading and executing it is no change.
            copy.read_bytes()
            subprocess.run([copy], stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
            run.launch("a-tool")
            change(copy)
            same(run.ask("admit", "b-tool"), "guard_refused", label)
            copy.unlink(missing_ok=True)
            place(GUARD, "guard", parent=copy.parent)
            same(run.ask("admit", "a-tool"), "guard_refused", label, "only one program disabled")
            same(run.ask("admit", "b-tool"), "guard_refused", label, "enabled again")
            run.finish()


@case("a disabled program and an unknown one")
def _():
    with Started(file=programs(line("a-tool", tool), line("b-tool", tool))) as run:
        same(run.ask("disable", "a-tool"), "done")
        same(run.ask("admit", "a-tool"), "cleanup_unconfirmed")
        run.launch("b-tool")
        same(run.ask("admit", "d-tool"), "not_configured")
        run.finish()


@case("the held files are not inherited, and are closed at the end")
def _():
    with Started(file=programs(*(line(name, tool) for name in NAMES))) as run:
        same(run.ask("inherit", "a-tool"), "closed")
        after = json.loads(run.finish()[-1])
        assert after == {"after": "guard_refused", "closed": True}, after


@case("no line is lost that came together with another one")
def _():
    # Stand-ins for the probe that write everything in one call. A second line lost by the test itself would
    # hide a fault: "nothing more was printed" would hold for any output.
    def says(text, more=""):
        return place(f"#!{sys.executable}\nimport os, sys\nos.write(1, {text!r}.encode())\n{more}\n".encode(), "says")
    state = json.dumps([{"name": name, **READY} for name in NAMES]) + "\n"
    with Started(probe=says(state + "one\ntwo\n")) as run:
        same(run.states(), ["ready"] * 3)
        got = run.finish()
        assert got == ["one", "two"], got
    # With an answer: the first line, then two at once.
    with Started(probe=says(state, "sys.stdin.readline(); os.write(1, b'7\\nlast\\n')")) as run:
        same(run.ask("admit", "a-tool"), 7)
        got = run.finish()
        assert got == ["last"], got
    # The check of most cases here refuses one line too many.
    try:
        states(probe=says(state + "unexpected\n"))
    except AssertionError as error:
        assert error.args == (["unexpected"],), error
    else:
        raise AssertionError("one line too many was not seen")
    # Both outputs are read at once, and not for ever.
    with Started(probe=says(state, "os.write(2, b'x' * 1000000); os.write(1, b'last\\n')")) as run:
        out, err = rest(run.child)
        assert (out, len(err)) == ("last\n", 1000000), (out[:100], len(err))
    with Started(probe=says(state, "import time; time.sleep(20)")) as run:
        began = time.monotonic()
        try:
            rest(run.child, seconds=0.5)
        except subprocess.TimeoutExpired:
            assert time.monotonic() - began < 5, time.monotonic() - began
        else:
            raise AssertionError("the end of a probe that sleeps was seen")
    # Nor is the input, when it still holds text for a pipe that is full and a child that does not read.
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(8)"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        os.set_blocking(child.stdin.fileno(), False)
        try:
            while os.write(child.stdin.fileno(), b"x" * 4096):
                pass
        except BlockingIOError:
            pass
        os.set_blocking(child.stdin.fileno(), True)
        child.stdin.write(b"x" * 100)
        began = time.monotonic()
        try:
            rest(child, seconds=0.5)
        except subprocess.TimeoutExpired:
            assert time.monotonic() - began < 5, time.monotonic() - began
        else:
            raise AssertionError("the end of a child that sleeps was seen")
    finally:
        child.kill()
    assert rest(child) == (b"", b"") and child.returncode == -signal.SIGKILL, child.returncode


# --- The end ---

@case("everything is removed when the callback raises")
def _():
    with Started(mode="raise") as run:
        got, printed = run.states(), run.finish()
        assert (got[0], printed) == ("ready", ["raised"]), (got, printed)


@case("a working directory that is not empty is left and reported")
def _():
    with Started() as run:
        path = Path(run.launch("a-tool")["directory"])
        path.chmod(0o700)
        (path / "litter").write_bytes(b"")
        same(run.finish()[:1], ["cleanup_failed"])
        assert sorted(str(p.relative_to(path.parent)) for p in path.parent.rglob("*")) == ["work", "work/litter"]
        discard(path.parent)
    with Started() as run:  # taken away: something may be left elsewhere
        path = Path(run.launch("a-tool")["directory"])
        path.chmod(0o700)
        os.rename(path, fresh("taken"))
        same(run.finish()[:1], ["cleanup_failed"])


@case("a stop in the middle of startup leaves the guard's copy only")
def _():
    # Not a control: a signal ends the process at once. It holds the guide's words to what happens.
    told = fresh("told")
    guard = answers(f"echo $$ > {told}; exec /bin/sleep 5")
    with subprocess.Popen([PROBE, guard, digest(guard), work, good, "development", "plain"],
                          stdout=subprocess.DEVNULL) as child:
        until = time.monotonic() + 10
        while not (told.exists() and told.read_text().endswith("\n")) and time.monotonic() < until:
            time.sleep(0.01)
        child.send_signal(signal.SIGKILL)
        child.wait()
    # The stand-in does not watch its control stream, as the real guard does.
    ended(int(told.read_text()), kill=True)
    left = list(work.iterdir())
    assert [sorted(entry.name for entry in made.iterdir()) for made in left] == [["guard", "work"]], left
    discard(left[0])


discard(base)
if failures:
    print(f"{len(failures)} failed: {failures}")
    sys.exit(1)
print("process startup verified")
