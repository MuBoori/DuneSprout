"""scripts/linux_tests.py against a stand-in docker command. No container engine is contacted."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

SCRIPT = Path(sys.argv[1]).resolve()
# Keeps the engine's objects in a JSON file, and logs each call with its standard input.
DOCKER = """#!%s
import io, json, os, sys, tarfile, time
state_file, argv = os.environ["FAKE_STATE"], sys.argv[1:]
state = json.load(open(state_file))
data = sys.stdin.buffer.read() if "-i" in argv[:2] else b""
names = tarfile.open(fileobj=io.BytesIO(data)).getnames() if "tar" in argv else None
state["log"].append({"argv": argv, "input": None if names is not None else data.decode(), "files": names})
def end(status=0, text=""):
    json.dump(state, open(state_file, "w"))
    sys.stdout.write(text)
    sys.stdout.flush()
    sys.exit(status)
def label(): return argv[argv.index("--label") + 1]
def is_(*words): return argv[:len(words)] == list(words)
for words in state["fail"]:
    if all(word in argv for word in words): end(state.get("status", 1))
if is_("version"): end(0, "29")
if is_("image", "inspect"): end(argv[2] not in state["images"])
if is_("volume", "inspect"): end(argv[2] not in state["volumes"])
if is_("volume", "create"): state["volumes"][argv[-1]] = label(); end()
if is_("volume", "rm"): [state["volumes"].pop(name) for name in argv[2:]]; end()
if is_("run"):
    if "--rm" not in argv: state["containers"][argv[argv.index("--name") + 1]] = label()
    end()
if is_("rm", "-f"): [state["containers"].pop(name) for name in argv[2:]]; end()
if is_("ps") or is_("volume", "ls"):
    kept = state["containers" if is_("ps") else "volumes"]
    wanted = argv[argv.index("--filter") + 1].removeprefix("label=")
    end(0, "".join(name + "\\n" for name, given in kept.items() if given == wanted))
if is_("exec") and "ps" in argv: end(0, "/sbin/docker-init -- sleep 21600\\nsleep 21600\\nps -eo args=\\n" + state.get("left", ""))
if is_("exec") and "/work/run.sh" in argv and "-i" not in argv:
    if state.get("slow"):
        json.dump(state, open(state_file, "w")); time.sleep(20)
    runs = state["runs"]; end(runs.pop(0) if runs else 0)
if is_("exec"): end()
end(99)
""" % sys.executable

failures = []


def case(name):
    def register(function):
        try:
            function()
            print("PASS", name)
        except (AssertionError, subprocess.TimeoutExpired, KeyError, ValueError) as error:
            failures.append(name)
            print("FAIL", name, repr(error)[:900])
    return register


base = Path(tempfile.mkdtemp(prefix="fw-linux-tests-")).resolve()
tools, checkout = base / "bin", base / "checkout"
tools.mkdir()
(tools / "docker").write_text(DOCKER)
(tools / "docker").chmod(0o700)
clean = {"PATH": os.environ["PATH"], "HOME": str(base), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}


def git(*arguments):
    return subprocess.run(["git", "-C", checkout, "-c", "user.name=t", "-c", "user.email=t@t.invalid", "-c", "commit.gpgsign=false",
                           *arguments], env=clean, check=True, capture_output=True, text=True).stdout.strip()


checkout.mkdir()
git("init", "-q")
(checkout / "first").write_text("1")
git("add", "first")
git("commit", "-q", "-m", "first")
first = git("rev-parse", "HEAD")
(checkout / "second").write_text("2")
git("add", "second")
git("commit", "-q", "-m", "second")
(checkout / "uncommitted").write_text("3")
VOLUMES = ("--native-volume", "native", "--stage-volume", "stage", "--pq-volume", "pq")
OTHERS = {"volumes": {"native": "x", "stage": "x", "pq": "framework-linux-tests=other"},
          "containers": {"another": "framework-linux-tests=other"}}


def scenario(**changes):
    state = json.loads(json.dumps({"log": [], "fail": [], "runs": [], "images": ["buildpack-deps:trixie"], **OTHERS})) | changes
    path = base / "state.json"
    path.write_text(json.dumps(state))
    return dict(clean, PATH=f"{tools}:{clean['PATH']}", FAKE_STATE=str(path))


def state(): return json.loads((base / "state.json").read_text())


def untouched(now):
    """Nothing of this run is left, and nothing of others is gone."""
    assert {key: now[key] for key in OTHERS} == OTHERS, now


def run(*arguments, env=None, **changes):
    done = subprocess.run([sys.executable, "-B", SCRIPT, *arguments], env=env or scenario(**changes), capture_output=True,
                          text=True, timeout=60)
    return done, state() if not env else None


def suites(*arguments, **changes):
    return run("suites", "--source", str(checkout), *VOLUMES, *arguments, **changes)


def calls(now, *words): return [entry for entry in now["log"] if entry["argv"][:len(words)] == list(words)]


@case("wrong arguments")
def _():
    for arguments in ((), ("other",), ("suites",), ("suites", *VOLUMES[:4]), ("suites", *VOLUMES, "--profile", "fast"),
                      ("suites", *VOLUMES, "--user", "me"), ("suites", *VOLUMES, "--seconds", "0"), ("guard", *VOLUMES),
                      ("guard", "runtest"), ("suites", *VOLUMES, "--native", "x")):
        done, now = run(*arguments)
        assert done.returncode == 2 and not now["log"], (arguments, done)


@case("what is missing is named, and nothing is created")
def _():
    source = ("--source", str(checkout))
    for arguments, said, changes in (
            ((), "engine does not answer", {"fail": [["version"]]}),
            ((), "image buildpack-deps:trixie is not present locally", {"images": []}),
            (("--image", "other:1"), "image other:1 is not present", {}),
            (("--native-volume", "gone"), "--native-volume: there is no volume gone", {}),
            (("--stage-volume", "gone"), "--stage-volume: there is no volume gone", {}),
            (("--pq-volume", "gone"), "--pq-volume: there is no volume gone", {}),
            (("--revision", "gone"), "gone is no commit", {}), (("--revision", "--all"), "", {}),
            (("--source", str(base)), "is no commit", {})):
        done, now = suites(*arguments, **changes)
        refused = 2 if arguments == ("--revision", "--all") else 3
        assert done.returncode == refused and said in done.stderr and done.stdout == "", (arguments, done)
        untouched(now)
        assert not calls(now, "run") and not calls(now, "volume", "create"), now["log"]
    done, _ = run("guard", *source, env=dict(clean, PATH="/nonexistent"))
    assert done.returncode == 3 and "no docker command" in done.stderr, done
    # The guard's cases need no volume.
    assert run("guard", *source, volumes={})[0].returncode == 0


@case("every profile and backend, in a closed container, from the commit")
def _():
    done, now = suites("--profile", "dev", "--profile", "release", "--backend", "posix", "--backend", "io-uring", "--",
                       "build", "@test/process/runtest", "--force")
    assert done.returncode == 0 and done.stdout.count("passed: ") == 4, done
    # A line of the result says by itself what was run.
    lines = [line for line in done.stdout.splitlines() if line.startswith("passed: ")]
    assert all(line.endswith(": dune build @test/process/runtest --force") for line in lines), lines
    untouched(now)
    started = [entry["argv"] for entry in calls(now, "run")]
    assert len(started) == 8, started  # each run also has one that gives the new volume to its user
    for argv in started:
        assert argv[argv.index("--network") + 1] == "none" and argv[argv.index("--cap-drop") + 1] == "ALL", argv
        assert "--pull=never" in argv and "--privileged" not in argv and argv[argv.index("--label") + 1], argv
        for mount in (argv[i + 1] for i, word in enumerate(argv) if word == "-v"):
            volume, path = mount.split(":")[:2]
            assert "/" not in volume and (mount.endswith(":ro") or path == "/work"), mount
    mains = [argv for argv in started if "-d" in argv]
    assert [[word for word in argv if word.startswith("EIO_BACKEND")] for argv in mains] == [
        ["EIO_BACKEND=posix"], ["EIO_BACKEND=io-uring"]] * 2, mains
    for argv in mains:
        assert not [word for word in argv if word.startswith("--cap-add")], argv
        assert "no-new-privileges" in argv and "seccomp=unconfined" in argv and argv[argv.index("--user") + 1] == "1000:1000", argv
    commands = [entry["argv"][5:] for entry in calls(now, "exec") if entry["argv"][2:4] == ["sh", "/work/run.sh"]]
    assert commands == [["build", "@test/process/runtest", "--force"]] * 4, commands
    assert [entry["argv"][4] for entry in calls(now, "exec") if entry["argv"][2:4] == ["sh", "/work/run.sh"]] == [
        "dev", "dev", "release", "release"]
    assert [entry["files"] for entry in now["log"] if entry["files"] is not None] == [["first", "second"]] * 4, now["log"]


@case("the other choices")
def _():
    done, now = suites("--revision", first, "--user", "root-chown", "--seccomp", "default")
    assert done.returncode == 0 and f"revision {first}\n" in done.stdout, done
    main, = [entry["argv"] for entry in calls(now, "run") if "-d" in entry["argv"]]
    assert "--cap-add=CHOWN" in main and main[main.index("--user") + 1] == "0:0", main
    assert "seccomp=unconfined" not in main and not [word for word in main if "EIO_BACKEND" in word], main
    assert [entry["files"] for entry in now["log"] if entry["files"] is not None] == [["first"]]
    command, = [entry["argv"] for entry in calls(now, "exec") if entry["argv"][2:4] == ["sh", "/work/run.sh"]]
    assert command[4:] == ["dev", "runtest", "--force"], command
    assert "passed: dev, backend default, user root-chown, seccomp default: dune runtest --force\n" in done.stdout, done
    done, _ = suites("--", "build", "@a b", runs=[1])
    assert "FAILED with status 1: dev, backend default, user ordinary, seccomp unconfined: dune build '@a b'\n" in done.stdout, done


@case("the guard's cases, with and without the default filter")
def _():
    done, now = run("guard", "--source", str(checkout))
    assert done.returncode == 0 and done.stdout.count("passed: guard, seccomp") == 2, done
    untouched(now)
    started = [entry["argv"] for entry in calls(now, "run")]
    assert [("seccomp=unconfined" in argv, "no-new-privileges" in argv, "-v" in argv) for argv in started] == [
        (False, False, False), (True, False, False)], started
    done, now = run("guard", "--source", str(checkout), left="/work/x/fixture silent\n")
    assert done.returncode == 1 and "left running: ['/work/x/fixture silent']" in done.stdout, done


@case("one suite that fails makes the whole run fail, and the others still run")
def _():
    for runs in ([1, 0], [0, 1], [0, 137]):
        done, now = suites("--profile", "dev", "--profile", "release", runs=runs)
        assert done.returncode == 1 and done.stdout.count("FAILED with status") == 1 and done.stdout.count("passed: ") == 1, done
        untouched(now)
        done, now = run("guard", "--source", str(checkout), runs=runs)
        assert done.returncode == 1 and done.stdout.count("FAILED") == 1, done


@case("a container that cannot be prepared is no passed run, and is removed")
def _():
    for words in (["run", "-d"], ["run", "chown"], ["volume", "create"], ["exec", "tar"], ["exec", "/etc/passwd"]):
        done, now = suites(fail=[words], status=125)
        assert done.returncode == 3 and "passed" not in done.stdout and "failed with status 125" in done.stderr, (words, done)
        untouched(now)


@case("what cannot be listed or removed fails the run and is named")
def _():
    for words, said in ((["ps", "-aq"], "could not list its containers"), (["volume", "ls"], "could not list its volumes"),
                        (["rm", "-f"], "could not remove its containers framework-linux-tests-"),
                        (["volume", "rm"], "could not remove its volumes framework-linux-tests-")):
        done, now = suites(fail=[words])
        assert done.returncode == 1 and said in done.stderr, (words, done)
        # The other kind is removed all the same.
        kind = "volumes" if "volume" in words else "containers"
        assert [key for key in OTHERS if now[key] != OTHERS[key]] == [kind], (words, now)


@case("the caller's GIT variables choose no other repository")
def _():
    other = base / "other"
    other.mkdir()
    subprocess.run(["git", "init", "-q", other], env=clean, check=True)
    (other / "foreign").write_text("4")
    for words in (["add", "foreign"], ["-c", "user.name=t", "-c", "user.email=t@t.invalid", "-c", "commit.gpgsign=false",
                                       "commit", "-q", "-m", "foreign"]):
        subprocess.run(["git", "-C", other, *words], env=clean, check=True)
    env = scenario() | {"GIT_DIR": str(other / ".git"), "GIT_WORK_TREE": str(other), "GIT_OBJECT_DIRECTORY": str(other / ".git/objects")}
    done, _ = run("suites", "--source", str(checkout), *VOLUMES, env=env)
    assert done.returncode == 0 and f"revision {git('rev-parse', 'HEAD')}\n" in done.stdout, done
    assert [entry["files"] for entry in state()["log"] if entry["files"] is not None] == [["first", "second"]]


def stopped(*numbers, ignored=()):
    """Sends the signals, one after the other, to a run whose suite goes on. It starts with only [ignored] ignored,
    whatever these tests themselves inherited."""
    def dispositions():
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, signal.SIG_IGN if number in ignored else signal.SIG_DFL)
    child = subprocess.Popen([sys.executable, "-B", SCRIPT, "suites", "--source", str(checkout), *VOLUMES],
                             env=scenario(slow=True), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             preexec_fn=dispositions)
    until = time.monotonic() + 20
    while time.monotonic() < until:
        try:
            if any(entry["argv"][2:4] == ["sh", "/work/run.sh"] for entry in state()["log"]):
                break
        except ValueError:  # the file is being written
            pass
        time.sleep(0.05)
    assert len(state()["containers"]) == 2, state()
    for number in numbers:
        child.send_signal(number)
        time.sleep(0.02)
    return child


@case("a stopped run removes what it made")
def _():
    # A closed terminal can send its signal more than once, and the second one comes during the removal.
    for numbers in ((signal.SIGTERM,), (signal.SIGINT,), (signal.SIGHUP,), (signal.SIGHUP, signal.SIGHUP, signal.SIGTERM),
                    (signal.SIGINT, signal.SIGINT)):
        child = stopped(*numbers)
        assert child.wait(30) == 130, (numbers, child.returncode)
        untouched(state())


@case("under nohup the end of the terminal stops nothing")
def _():
    child = stopped(signal.SIGHUP, ignored=(signal.SIGHUP,))
    try:
        time.sleep(0.5)
        assert child.poll() is None, child.returncode
    finally:
        child.terminate()
    assert child.wait(30) == 130, child.returncode
    untouched(state())


subprocess.run(["rm", "-rf", base], check=True)
if failures:
    sys.exit(f"{len(failures)} failed: {failures}")
print("linux_tests.py verified")
