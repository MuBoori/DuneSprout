"""Inventory a fresh Dune release installation and report only public digests."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import stat
import sys

EXECUTABLES = ("bin/dsprout", "bin/framework-demo", "bin/framework-new")


def digest(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("expected a regular file")
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def executable_digests(files):
    result = []
    for name in EXECUTABLES:
        record = files.get(name, {})
        value = record.get("sha256", "")
        if (not re.fullmatch("[a-f0-9]{64}", value) or record.get("size", 0) <= 0
                or not record.get("mode", 0) & stat.S_IXUSR):
            raise ValueError("missing or invalid installed command")
        result.append(value)
    return result


def inventory(prefix):
    files = {}
    pending = [prefix]
    while pending:
        directory = pending.pop()
        if not stat.S_ISDIR(directory.lstat().st_mode):
            raise ValueError("expected a directory")
        for entry in directory.iterdir():
            info = entry.lstat()
            if stat.S_ISDIR(info.st_mode):
                pending.append(entry)
            else:
                files[entry.relative_to(prefix).as_posix()] = {
                    "mode": stat.S_IMODE(info.st_mode), "size": info.st_size, "sha256": digest(entry)}
    executable_digests(files)
    print(json.dumps(files, sort_keys=True, separators=(",", ":")))


def summary(root):
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("expected inventory directory")
    digests = []
    for name in ("installed.json", "native.cdx.json", "opam.txt"):
        path = root / name
        if not 0 < path.lstat().st_size <= 32 * 1024 * 1024:
            raise ValueError("unexpected inventory size")
        digests.append(digest(path))
    commands = executable_digests(json.loads((root / "installed.json").read_bytes()))
    report = root / "opam-audit.txt"
    info = report.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= 256:
        raise ValueError("invalid switch audit report")
    audit = runpy.run_path(str(Path(__file__).with_name("audit_switch.py")))
    record = report.read_bytes()
    revision = record.rstrip(b"\n").rpartition(b" ")[2].decode("ascii")
    if record != audit["receipt"]((root / "opam.txt").read_bytes(), revision):
        raise ValueError("switch inventory disagrees with advisory scans")
    print("linux-install-v2", *commands, *digests)
    print(record.decode("ascii"), end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("inventory", "summary"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        (inventory if args.operation == "inventory" else summary)(args.directory)
    except (AttributeError, OSError, ValueError, TypeError, RecursionError):
        sys.exit("Invalid installed prefix or incomplete Linux inventory")
