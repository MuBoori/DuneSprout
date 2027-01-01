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
ROOT = Path(__file__).resolve().parents[2]
NOTICES = {"DuneSprout-Apache-2.0.txt": ROOT / "LICENSE", "DuneSprout.md": ROOT / "bin/scaffold_licensing.md"}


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
    if result[0] != result[2]:
        raise ValueError("installed CLI alias differs from dsprout")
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


def read_record(path, limit):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit:
        raise ValueError("invalid installation record")
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) != info.st_size:
        raise ValueError("installation record size changed")
    return data


def notice_record():
    return ("starter-notices-v1 " + " ".join(digest(path) for path in NOTICES.values()) + "\n").encode("ascii")


def starter_notices(work):
    # Only fixed paths under the private verification directory are eligible.
    if not stat.S_ISDIR(work.lstat().st_mode):
        raise ValueError("invalid starter workspace")
    for app in ("plain-notes", "private-notes"):
        roots = [Path(app)]
        for profile in ("dev", "release"):
            roots.append(Path(f"installed-{app}-{profile}") / "share" / f"app-{app}")
        for root in roots:
            directory = work
            for part in (root / "LICENSES").parts:
                directory = directory / part
                if not stat.S_ISDIR(directory.lstat().st_mode):
                    raise ValueError("invalid starter notice directory")
            for name, source in NOTICES.items():
                if read_record(directory / name, 65536) != read_record(source, 65536):
                    raise ValueError("starter notice differs from source")
    return notice_record()


def summary(root):
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("expected inventory directory")
    installed, native, packages = (read_record(root / name, 32 * 1024 * 1024)
                                   for name in ("installed.json", "native.cdx.json", "opam.txt"))
    digests = [hashlib.sha256(data).hexdigest() for data in (installed, native, packages)]
    commands = executable_digests(json.loads(installed))
    audit = runpy.run_path(str(Path(__file__).with_name("audit_switch.py")))
    record = read_record(root / "opam-audit.txt", 256)
    revision = record.rstrip(b"\n").rpartition(b" ")[2].decode("ascii")
    if record != audit["receipt"](packages, revision):
        raise ValueError("switch inventory disagrees with advisory scans")
    images = runpy.run_path(str(Path(__file__).with_name("native_images.py")))
    expected = images["receipt"]("linux", "installed", commands[1], native)
    if read_record(root / "native-images.txt", 512) != expected.encode("ascii"):
        raise ValueError("native images disagree with the installed demo or inventory")
    notices = read_record(root / "starter-notices.txt", 256)
    if notices != notice_record():
        raise ValueError("starter notice check differs from source")
    print("linux-install-v3", *commands, *digests)
    print(record.decode("ascii"), end="")
    print(expected, end="")
    print(notices.decode("ascii"), end="")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("inventory", "summary", "starters"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        if args.operation == "starters":
            sys.stdout.buffer.write(starter_notices(args.directory))
        else:
            (inventory if args.operation == "inventory" else summary)(args.directory)
    except (AttributeError, OSError, ValueError, TypeError, KeyError, IndexError, RecursionError):
        sys.exit("Invalid installed prefix or incomplete Linux inventory")
