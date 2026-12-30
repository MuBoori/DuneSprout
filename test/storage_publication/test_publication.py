"""Run storage fault fixtures with an interposer confined to disposable children.

Each case is a scenario of fixture.ml, which checks the result, the visible object and that no staging file is left, and
one fault of publication_fault.c, whose log shows that the fault was reached and which calls were made, in their order.
Every case runs with an object directly in the root of the store and with one in a directory below it.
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
SYNC = "full" if darwin else "plain"
WRITE, FILE, RENAME, UNLINK, DIRECTORY = "write file", f"{SYNC} file", "exclusive rename", "unlink object", f"{SYNC} directory"
CREATED, REMOVED = [WRITE, FILE, RENAME, DIRECTORY], [UNLINK, DIRECTORY]
# What verify in the fixture does at the end: a creation that finds the name occupied, and another one.
VERIFIED = [WRITE, FILE, RENAME, *CREATED]
AGAIN = [*CREATED, *VERIFIED]
SUCCEEDED = [*CREATED, *REMOVED, *AGAIN]
# Spec 5.4: the errors of a rename or an unlink that surely mean that nothing changed. Any other one is uncertain.
SURE = ("EEXIST ENOENT ENOTDIR EISDIR ENOTEMPTY EXDEV EACCES EPERM EROFS ENOSPC EDQUOT EMLINK ENAMETOOLONG ELOOP EINVAL "
        "ENOSYS ENOTSUP EOPNOTSUPP EBUSY ENOMEM EBADF EFAULT").split()
UNCERTAIN = ["EIO", "EINTR", "ESTALE", "ETIMEDOUT", "EAGAIN"]
FORBIDDEN = {"EACCES", "EPERM", "ELOOP", "ENOTDIR", "EISDIR"}


def refused(calls):
    """Where F_FULLFSYNC is not supported, fsync follows it."""
    return [made for call in calls for made in ([call, call.replace("full", "plain")] if call.startswith("full") else [call])]


# name, scenario, mode, the calls that are expected, the error of the fault, and that of F_FULLFSYNC
cases = [
    ("no fault", "succeed", "none", SUCCEEDED),
    ("interrupted calls", "succeed", "interrupt", SUCCEEDED),
    ("partial reads and writes", "succeed", "partial", SUCCEEDED),
    ("a directory that is not synchronized", "create commit-unknown present", "fail-sync", [*CREATED, *VERIFIED]),
    ("a removal that is not synchronized", "remove commit-unknown absent", "fail-sync", [*REMOVED, *AGAIN]),
    ("no random name", "create unavailable absent", "no-entropy", AGAIN),
    ("cancelled while the directory is synchronized", "pause-sync", "pause-sync", AGAIN),
    ("cancelled before the rename", "pause-rename", "pause-rename", AGAIN),
]
for error in UNCERTAIN:
    cases += [(f"{error} after the rename", "create commit-unknown present", "lost-rename", [WRITE, FILE, RENAME, *VERIFIED], error),
              (f"{error} after the unlink", "remove commit-unknown absent", "lost-unlink", [UNLINK, *AGAIN], error)]
cases += [("EIO without the rename", "create commit-unknown absent", "failed-rename", [WRITE, FILE, RENAME, *AGAIN], "EIO"),
          ("EIO without the unlink", "remove commit-unknown present", "failed-unlink", [UNLINK, *REMOVED, *AGAIN], "EIO")]
for error in SURE:
    created = "exists" if error == "EEXIST" else "unavailable"
    removed = "forbidden" if error in FORBIDDEN else "not-found" if error == "ENOENT" else "unavailable"
    cases += [(f"a rename refused with {error}", f"create {created} absent", "failed-rename", [WRITE, FILE, RENAME, *AGAIN], error),
              (f"an unlink refused with {error}", f"remove {removed} present", "failed-unlink", [UNLINK, *REMOVED, *AGAIN], error)]
# An error of the staged file says nothing about the key or its rights, whatever its number.
for error in ("EIO", "ENOSPC", "EACCES", "ENXIO", "ENOTDIR", "ENOENT"):
    cases += [(f"a write that fails with {error}", "create unavailable absent", "fail-write", [WRITE, *AGAIN], error),
              (f"a file that is not synchronized: {error}", "create unavailable absent", "fail-file-sync", [WRITE, FILE, *AGAIN], error)]
for step in ("lock-open", "lock", "look"):
    cases += [(f"{error} before the unlink: {step}", "remove unavailable present", f"fail-{step}", [*REMOVED, *AGAIN], error)
              for error in ("EIO", "ESTALE")]
if darwin:
    cases += [(f"F_FULLFSYNC is not supported: {error}", "succeed", "none", refused(SUCCEEDED), None, error)
              for error in ("ENOTSUP", "EOPNOTSUPP", "ENOTTY")]
    cases += [(f"F_FULLFSYNC fails: {error}", "never unavailable", "none", [WRITE, FILE], None, error)
              for error in ("EINVAL", "EACCES", "ENOSPC", "ENXIO", "ENOTDIR", "ENOENT")]
    cases += [("interrupted calls, F_FULLFSYNC is not supported", "succeed", "interrupt", refused(SUCCEEDED), None, "ENOTSUP"),
              ("neither F_FULLFSYNC nor fsync", "create commit-unknown present", "fail-sync", refused([*CREATED, *VERIFIED]),
               None, "ENOTSUP")]


def tried(base, shim, prefix, name, scenario, mode, expected, error=None, unsupported=None):
    """None, or what is wrong."""
    base.mkdir()
    directory = base / "store" / prefix
    directory.mkdir(mode=0o700, parents=True)
    (base / "store").chmod(0o700)
    ready, release, log = (base / kind for kind in ("ready", "release", "log"))
    if mode.startswith("pause"):
        for fifo in (ready, release):
            os.mkfifo(fifo, mode=0o600)
    if scenario.startswith("remove"):
        (directory / "published").touch(mode=0o600)
    env = {key: value for key, value in os.environ.items() if not key.startswith("FW_TEST_PUBLICATION_")}
    env.pop("DYLD_INSERT_LIBRARIES", None)
    env.pop("LD_PRELOAD", None)
    env.update(FW_TEST_PUBLICATION_DIRECTORY=str(directory), FW_TEST_PUBLICATION_MODE=mode, FW_TEST_PUBLICATION_LOG=str(log),
               FW_TEST_PUBLICATION_READY=str(ready), FW_TEST_PUBLICATION_RELEASE=str(release))
    for key, value in (("ERROR", error), ("FULLFSYNC", unsupported)):
        if value:
            env["FW_TEST_PUBLICATION_" + key] = str(getattr(errno, value))
    env["DYLD_INSERT_LIBRARIES" if darwin else "LD_PRELOAD"] = str(shim)
    try:
        result = subprocess.run([fixture, prefix, *scenario.split()], env=env, capture_output=True, text=True, timeout=60)
        assert (result.returncode, result.stdout, result.stderr) == (
            0, "Verified storage publication and released its reservation.\n", ""), result
        contents = {} if scenario.startswith("never") else {"another": b"slot released", "published": b"one complete publication"}
        assert {entry.name: entry.read_bytes() for entry in directory.iterdir()} == contents
        lines = log.read_text().splitlines()
        interrupted = {line for line in lines if line.startswith("interrupted ")}
        assert interrupted == ({f"interrupted {call}" for call in ("open", "read", "write", "synchronize")}
                               if mode == "interrupt" else set()), interrupted
        calls = [line for line in lines if line not in interrupted]
        assert calls == expected, (calls, expected)
    except (AssertionError, OSError, subprocess.SubprocessError) as problem:
        return str(problem)[:1500]


failures = []
with tempfile.TemporaryDirectory(prefix="fw-storage-publication-") as tmp, ThreadPoolExecutor(4) as pool:
    base = Path(tmp).resolve()
    shim = base / ("fault.dylib" if darwin else "fault.so")
    flags = ["-dynamiclib"] if darwin else ["-shared", "-fPIC"]
    subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", *flags,
                    "-o", shim, source, *([] if darwin else ["-ldl"])], check=True, timeout=60)
    runs = [(f"{case[0]}{', below the root' if prefix else ''}",
             pool.submit(tried, base / f"{index}{prefix.strip('/')}", shim, prefix, *case))
            for index, case in enumerate(cases) for prefix in ("", "nested/")]
    for name, run in runs:
        wrong = run.result()
        if wrong:
            failures.append(name)
        print(f"FAIL {name}: {wrong}" if wrong else f"PASS {name}", flush=True)
assert not failures, failures
