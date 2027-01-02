"""Reads beside changes of the name, and of the object itself (docs/local-storage.md).

First one read for each gap between the look, the opening, the reads and the check at the end: reading_fault.c makes the
change there. Then many reads beside a foreign process that replaces, moves or removes the name in bounded bursts.
Which gaps they meet depends on the machine. The number of changes and the required results do not.

    test_reading.py FIXTURE FAULT_SOURCE
"""
from concurrent.futures import ThreadPoolExecutor
import errno
import os
from pathlib import Path
import subprocess
import sys
import tempfile

fixture, source = (Path(path).resolve() for path in sys.argv[1:])
darwin = sys.platform == "darwin"
READS, CHANGES = 10_000, 2_000  # of each kind of change
OLD, NEW = "the old bytes, all of them", "new bytes"
LIMIT = 64
MODIFIED = 1_500_000_000_000_000_001  # A nanosecond more is lost in a float.


def file(contents=OLD, mode=0o600):
    def make(path):
        path.write_text(contents)
        path.chmod(mode)
        os.utime(path, ns=(MODIFIED, MODIFIED))
    return make


def linked(path):
    file()(path)
    os.link(path, path.with_name("link"))


def symlink(path):
    file()(path.with_name("target"))
    path.symlink_to("target")


def socket(path):
    # In its directory, because the name of a socket has to be short.
    subprocess.run([sys.executable, "-c", "import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])", path.name],
                   cwd=path.parent, check=True, timeout=60)
    path.chmod(0o600)


def foreign(path):
    file()(path)
    os.chown(path, 1, -1)


REFUSED = {"a FIFO": lambda path: os.mkfifo(path, 0o600), "a socket": socket, "a symbolic link": symlink,
           "a directory": lambda path: path.mkdir(0o700)}
# These are seen on the descriptor, so the file may be opened.
NOT_PRIVATE = {"two links": linked, "rights for the group": file(mode=0o640), "rights for others": file(mode=0o604),
               "no right to read for the owner": file(mode=0o200)}
if os.geteuid() == 0:
    NOT_PRIVATE["another owner"] = foreign
good, unavailable = f"ok {OLD}", "unavailable"

# name, what is there, moment, action, what takes the name, the result, the calls (None: at most one look and one opening)
cases = [("no change", file(), "never", "", None, good, ["look", "open"]),
         ("an empty object", file(""), "never", "", None, "ok ", ["look", "open"]),
         ("an object of the limit", file("x" * LIMIT), "never", "", None, "ok " + "x" * LIMIT, None),
         ("an object above the limit", file("x" * (LIMIT + 1)), "never", "", None, "too-large", None),
         ("nothing there", None, "never", "", None, "not-found", ["look"])]
cases += [(f"{name} is not opened", make, "never", "", None, "forbidden", ["look"]) for name, make in REFUSED.items()]
cases += [(name, make, "never", "", None, "forbidden", None) for name, make in NOT_PRIVATE.items()]
cases += [("replaced after the look", file(), "look", "replace", file(NEW), f"ok {NEW}", ["look", "open"]),
          ("moved after the look", file(), "look", "move", None, "not-found", ["look", "open"]),
          ("removed after the look", file(), "look", "remove", None, "not-found", ["look", "open"])]
cases += [(f"replaced by {name} after the look", file(), "look", "replace", make, "forbidden", None)
          for name, make in (REFUSED | NOT_PRIVATE).items()]
for moment, gap in (("open", "after the opening"), ("read", "during the read"), ("end", "after the last read")):
    cases += [(f"{done} {gap}", file(), moment, action, file(NEW), good, ["look", "open"])
              for done, action in (("replaced", "replace"), ("moved", "move"), ("removed", "remove"))]
    cases += [(f"{done} {gap}", file(), moment, action, None, "forbidden" if moment == "open" else unavailable, None)
              for done, action in (("a second link made", "link"), ("rights given", "share"),
                                   ("the right to read taken", "bar"))]
    if moment != "open":
        cases += [(f"{done} {gap}", file(), moment, action, None, unavailable, None)
                  for done, action in (("written in place", "rewrite"), ("written in place a second later", "rewrite-later"),
                                   ("grown", "grow"), ("truncated", "truncate"))]
cases += [(f"a read that fails with {error}", file(), "failure", str(getattr(errno, error)), None, unavailable, None)
          for error in ("EIO", "EACCES", "ENXIO", "ENOENT")]
cases += [(f"an inspection that fails with {error}", file(), "inspection", str(getattr(errno, error)), None, unavailable,
           None) for error in ("EIO", "EACCES", "ENXIO", "ENOENT")]
cases += [("a read that ends too early", file(), "early", "", None, unavailable, None),
          ("an object of another user than the process", file(), "user", "", None, "forbidden", None)]


# The object after an action that changes it: contents, mode, modification time, links.
CHANGED = {"link": (OLD, 0o600, MODIFIED, 2), "share": (OLD, 0o640, MODIFIED, 1), "bar": (OLD, 0o200, MODIFIED, 1),
           "rewrite": (OLD[:-1] + "X", 0o600, MODIFIED + 1, 1), "grow": (OLD + "+", 0o600, MODIFIED, 1),
           "rewrite-later": (OLD[:-1] + "X", 0o600, MODIFIED + 1_000_000_000, 1), "truncate": (OLD[:-1], 0o600, MODIFIED, 1)}


def numbers(store):
    return {path.name: path.lstat().st_ino for path in store.iterdir()}


def check_action(store, action, before):
    """The files show that the interposer did what it was asked for."""
    after = numbers(store)
    names = {"replace": ("spare", "object"), "move": ("object", "moved")}
    if action in names:
        source, target = names[action]
        assert after == {name: number for name, number in before.items() if name != source} | {target: before[source]}, after
    elif action == "remove":
        assert after == {name: number for name, number in before.items() if name != "object"}, after
    else:
        path = store / "object"
        seen = path.stat()
        if action == "bar":
            path.chmod(0o600)
        found = (path.read_text(), seen.st_mode & 0o7777, seen.st_mtime_ns, seen.st_nlink)
        assert found == CHANGED[action], found


def tried(base, shim, name, there, moment, action, spare, expected, calls):
    """None, or what is wrong."""
    store, log = base / "store", base / "log"
    try:
        base.mkdir()
        store.mkdir(0o700)
        for make, path in ((there, store / "object"), (spare, store / "spare")):
            if make:
                make(path)
        before = numbers(store)
        env = {key: value for key, value in os.environ.items() if key not in ("DYLD_INSERT_LIBRARIES", "LD_PRELOAD")}
        env.update(FW_TEST_READING_DIRECTORY=str(store), FW_TEST_READING_LOG=str(log), FW_TEST_READING_MOMENT=moment,
                   FW_TEST_READING_ACTION=action)
        env["DYLD_INSERT_LIBRARIES" if darwin else "LD_PRELOAD"] = str(shim)
        result = subprocess.run([fixture, "once", store, str(LIMIT)], env=env, capture_output=True, text=True, timeout=60)
        assert (result.returncode, result.stderr) == (0, ""), result
        assert result.stdout == expected + "\n", (result.stdout, expected)
        made = log.read_text().split()
        if moment in ("look", "open", "read", "end"):
            assert made[1 if moment == "look" else 2:][:1] == [action], made
            made.remove(action)
            check_action(store, action, before)
        assert made == calls if calls else made in (["look"], ["look", "open"]), (made, calls)
    except (AssertionError, OSError, subprocess.SubprocessError) as problem:
        return f"{type(problem).__name__}: {problem}"[:1500]


def beside(base, kind):
    """The counts of many reads beside one kind of change, all of them right."""
    base.mkdir()
    store, state = base / "store", base / "state"
    store.mkdir(0o700)
    state.write_bytes(bytes(24))
    changer, reader = (subprocess.Popen([fixture, *command], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                       for command in (("change", store, kind, state, str(CHANGES)),
                                       ("beside", store, state, str(READS), str(CHANGES))))

    def end(process, other):
        """Waits for one of the two. If it failed, the other one would wait for it in vain."""
        output, errors = process.communicate(timeout=300)
        if process.returncode:
            other.kill()
        return process.returncode, output, errors

    try:
        with ThreadPoolExecutor(1) as pool:
            changed = pool.submit(end, changer, reader)
            try:
                read = end(reader, changer)
            except subprocess.TimeoutExpired:
                changer.kill()
                raise
            changed = changed.result()
        assert (changed, read[0], read[2]) == ((0, "", ""), 0, ""), f"changing process {changed}, reader {read}"
    finally:
        for process in (changer, reader):
            process.kill()
            process.wait(timeout=60)
    words = read[1].split()
    counts = dict(zip(words[::2], map(int, words[1::2]), strict=True))
    wrong = {name: counts[name] for name in ("mixed", "stale", "forbidden", "unavailable", "other") if counts[name]}
    # A name that is only replaced is always there. Moved or removed, it is absent until the next version is published.
    if kind == "replace" and counts["absent"]:
        wrong["absent"] = counts["absent"]
    if counts["gap"] != (kind == "replace"):
        wrong["gap"] = counts["gap"]
    assert not wrong, f"{wrong} of {counts}"
    assert counts["good"] >= READS and counts["changes"] == CHANGES and counts["last"] == CHANGES + 1, counts
    left = {"object", "moved"} if kind == "move" else {"object"}
    assert {path.name for path in store.iterdir()} == left, "files left by the changing process"
    return counts


failures = []


def report(name, wrong):
    if wrong:
        failures.append(name)
    print(f"FAIL {name}: {wrong}" if wrong else f"PASS {name}", flush=True)


with tempfile.TemporaryDirectory(prefix="fw-storage-reading-") as tmp:
    base = Path(tmp).resolve()
    shim = base / ("fault.dylib" if darwin else "fault.so")
    flags = ["-dynamiclib"] if darwin else ["-shared", "-fPIC"]
    subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", *flags,
                    "-o", shim, source, *([] if darwin else ["-ldl"])], check=True, timeout=60)
    with ThreadPoolExecutor(4) as pool:
        runs = [(case[0], pool.submit(tried, base / str(index), shim, *case)) for index, case in enumerate(cases)]
        for name, run in runs:
            report(name, run.result())
    for kind in ("replace", "move", "remove"):
        try:
            print(kind, beside(base / kind, kind), flush=True)
            wrong = None
        except (AssertionError, OSError, subprocess.SubprocessError) as problem:
            wrong = str(problem)[:1500]
        report(f"many reads beside {kind}", wrong)
assert not failures, failures
