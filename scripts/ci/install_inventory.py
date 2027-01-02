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


def inventory_bytes(prefix):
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
    return (json.dumps(files, sort_keys=True, separators=(",", ":")) + "\n").encode("ascii")


def inventory(prefix):
    print(inventory_bytes(prefix).decode("ascii"), end="")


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


def summary_lines(root, *, remeasure=False):
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("expected inventory directory")
    installed, native, packages = (read_record(root / name, 32 * 1024 * 1024)
                                   for name in ("installed.json", "native.cdx.json", "opam.txt"))
    if remeasure and inventory_bytes(root / "prefix") != installed:
        raise ValueError("review copy differs from installed files")
    digests = [hashlib.sha256(data).hexdigest() for data in (installed, native, packages)]
    commands = executable_digests(json.loads(installed))
    audit = runpy.run_path(str(Path(__file__).with_name("audit_switch.py")))
    record = read_record(root / "opam-audit.txt", 256)
    revision = record.rstrip(b"\n").rpartition(b" ")[2].decode("ascii")
    if record != audit["receipt"](packages, revision):
        raise ValueError("switch inventory disagrees with advisory scans")
    images = runpy.run_path(str(Path(__file__).with_name("native_images.py")))
    paths = None
    if remeasure:
        directory = root / "native"
        names = images["IMAGES"]["linux"]
        if (not stat.S_ISDIR(directory.lstat().st_mode)
                or {path.name for path in directory.iterdir()} != set(names)):
            raise ValueError("expected the three installed native images")
        paths = [directory / name for name in names]
        if not all(stat.S_ISREG(path.lstat().st_mode) for path in paths):
            raise ValueError("expected regular native image files")
    expected = images["receipt"]("linux", "installed", commands[1], native, paths=paths)
    if read_record(root / "native-images.txt", 512) != expected.encode("ascii"):
        raise ValueError("native images disagree with the installed demo or inventory")
    notices = read_record(root / "starter-notices.txt", 256)
    if notices != notice_record():
        raise ValueError("starter notice check differs from source")
    header = " ".join(("linux-install-v3", *commands, *digests))
    return [header.encode("ascii"), record.rstrip(b"\n"), expected.rstrip().encode("ascii"),
            notices.rstrip(b"\n")]


def summary(root):
    for line in summary_lines(root):
        print(line.decode("ascii"))


def unique_fields(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate candidate field")
    return result


def fingerprints(root):
    # Auxiliary diagnostics only. Never print filenames, file metadata or
    # contents. Both complete inventory digests still have to match.
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("expected inventory directory")
    installed, native = (json.loads(read_record(root / name, 32 * 1024 * 1024),
                                   object_pairs_hook=unique_fields)
                         for name in ("installed.json", "native.cdx.json"))
    entries = {}

    def add(kind, path, record):
        if len(entries) >= 12000:
            raise ValueError("too many installation fingerprints")
        key = kind, hashlib.sha256(path.encode("utf-8")).hexdigest()
        if key in entries:
            raise ValueError("duplicate installation fingerprint")
        data = json.dumps(record, sort_keys=True, separators=(",", ":")).encode("ascii")
        entries[key] = hashlib.sha256(data).hexdigest()

    for path, record in installed.items():
        add("prefix", path, record)
    for package in native["components"]:
        for record in package["components"]:
            add("native", package["name"] + "/" + record["name"], record)
    for (kind, key), value in sorted(entries.items()):
        print("install-file-v1", kind, key, value)


def verify(root, candidate, revision):
    # Use a trusted checkout for these scripts, never code from the review copy.
    checks = runpy.run_path(str(Path(__file__).with_name("candidate_checks.py")))
    report = json.loads(read_record(candidate, 1024 * 1024), object_pairs_hook=unique_fields)
    if (not re.fullmatch(r"[0-9a-f]{40}", revision) or not isinstance(report, dict)
            or type(report.get("schema_version")) is not int or report["schema_version"] != 1
            or report.get("repository") != checks["REPO"] or report.get("revision") != revision):
        raise ValueError("wrong candidate")
    notices = {name: digest(path) for name, path in NOTICES.items()}
    installed, audit, native = checks["verify_inventory_lines"](
        summary_lines(root, remeasure=True), notices)
    job = checks["INSTALL"]
    if (report.get("linux_install_sha256") != installed or report.get("starter_notice_sha256") != notices
            or report.get("opam_audits", {}).get(job) != audit
            or report.get("native_image_sha256", {}).get(job) != {"installed": native}):
        raise ValueError("review copy differs from candidate evidence")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    operations = parser.add_subparsers(dest="operation", required=True)
    for name in ("inventory", "summary", "fingerprints", "starters", "verify"):
        command = operations.add_parser(name)
        command.add_argument("directory", type=Path)
        if name == "verify":
            command.add_argument("--candidate", type=Path, required=True)
            command.add_argument("--revision", required=True)
    args = parser.parse_args()
    try:
        if args.operation == "verify":
            verify(args.directory, args.candidate, args.revision)
            print("Linux installation matches candidate evidence.")
        elif args.operation == "fingerprints":
            fingerprints(args.directory)
        elif args.operation == "starters":
            sys.stdout.buffer.write(starter_notices(args.directory))
        else:
            (inventory if args.operation == "inventory" else summary)(args.directory)
    except (AttributeError, OSError, ValueError, TypeError, KeyError, IndexError, RecursionError):
        sys.exit("Invalid installed prefix or incomplete Linux inventory")
