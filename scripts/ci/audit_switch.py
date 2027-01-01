"""Audit one switch and its upstream binding projection against the same advisory revision."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile


PROJECTION = runpy.run_path(str(Path(__file__).resolve().parents[1] / "opam_audit_upstream_export.py"))
PINS = {b"ocaml": b"5.5.2", b"opam-audit": b"0.0.2", b"postgresql": PROJECTION["REPAIRED"].split(b".", 1)[1]}


def serialize(entries):
    return b"".join(name + b" " + entries[name] + b"\n" for name in sorted(entries))


def package_list(export):
    blocks = list(PROJECTION["INSTALLED"].finditer(export))
    if len(blocks) != 1:
        raise ValueError("expected one installed package list")
    packages = {}
    for line in blocks[0]["packages"].splitlines():
        item = re.fullmatch(rb'[ \t]*"([A-Za-z0-9_+-]+)\.([A-Za-z0-9_.+~-]+)"[ \t]*', line)
        if not item or item[1] in packages:
            raise ValueError("invalid or duplicate installed package")
        packages[item[1]] = item[2]
    return serialize(packages)


def projected_list(packages):
    entries = {}
    for line in packages.splitlines():
        name, version = line.split(b" ")
        if (not re.fullmatch(rb"[A-Za-z0-9_+-]+", name)
                or not re.fullmatch(rb"[A-Za-z0-9_.+~-]+", version) or name in entries):
            raise ValueError("invalid package inventory")
        entries[name] = version
    if not PINS.items() <= entries.items() or packages != serialize(entries):
        raise ValueError("unexpected audit package set")
    entries[b"postgresql"] = PROJECTION["UPSTREAM"].split(b".", 1)[1]
    return serialize(entries)


def receipt(packages, revision):
    if not re.fullmatch("[0-9a-f]{40}", revision):
        raise ValueError("invalid advisory revision")
    actual = hashlib.sha256(packages).hexdigest()
    projected = hashlib.sha256(projected_list(packages)).hexdigest()
    return f"opam-audit-v1 {len(packages.splitlines())} {actual} {projected} {revision}\n".encode()


def audit(home, export, scan):
    derived = PROJECTION["upstream_export"](export)
    packages = package_list(export)
    # Check the pinned identities before starting the scanner.
    if package_list(derived) != projected_list(packages):
        raise ValueError("unexpected advisory projection")
    results = []
    for name, contents in (("installed", export), ("upstream", derived)):
        path = home / (name + ".export")
        path.write_bytes(contents)
        results.append(scan(path, home))
    (actual, first), (projected, second) = results
    if actual or projected:
        raise ValueError(f"opam audit failed (installed {actual}, upstream {projected})")
    if first != second:
        raise ValueError("advisories changed between audits")
    return packages, receipt(packages, first)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", type=Path)
    args = parser.parse_args()
    binary = Path(subprocess.check_output(["opam", "var", "bin"], text=True, timeout=60).strip()) / "opam-audit"
    if not binary.is_absolute():
        raise ValueError("expected an absolute switch binary path")

    def scan(path, home):
        # opam-audit 0.0.2 clones generated-osv into HOME on the first
        # invocation and refreshes that checkout on the second.
        env = dict(os.environ, HOME=str(home), GIT_TERMINAL_PROMPT="0")
        result = subprocess.run([binary, "--switch-export", path], env=env,
                                stdin=subprocess.DEVNULL, stdout=sys.stderr, timeout=180)
        if result.returncode:
            return result.returncode, None
        repo = home / ".config/opam-audit/security-advisories"

        def git(*args):
            return subprocess.check_output(["git", "-C", repo, *args], env=env, timeout=30).strip()

        revision = git("rev-parse", "HEAD")
        if (revision != git("rev-parse", "refs/remotes/origin/generated-osv")
                or git("status", "--porcelain") or not git("ls-files", "--", "*.json")):
            raise ValueError("unexpected advisory checkout")
        return 0, revision.decode("ascii")

    with tempfile.TemporaryDirectory(prefix="dsprout-audit-") as tmp:
        home = Path(tmp)
        source = home / "switch.export"
        subprocess.run(["opam", "switch", "export", source], check=True, stdout=sys.stderr, timeout=90)
        packages, report = audit(home, source.read_bytes(), scan)
    if args.inventory:
        for name, data in (("opam.txt", packages), ("opam-audit.txt", report)):
            with (args.inventory / name).open("xb") as output:
                output.write(data)
    sys.stdout.buffer.write(report)


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.SubprocessError):
        sys.exit("Could not export the installed switch or verify both advisory scans")
    except ValueError as error:
        sys.exit(str(error))
