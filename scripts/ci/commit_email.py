#!/usr/bin/env python3
"""Check raw Git identities without disclosing rejected addresses in logs."""

import os
from pathlib import Path
import re
import subprocess
import sys

USER = re.compile(rb"(?:[0-9]+\+)?[a-z0-9][a-z0-9-]*(?:\[bot\])?@users\.noreply\.github\.com", re.I)
COAUTHOR = re.compile(rb"^co-authored-by:[ \t]*(.*)$", re.I | re.M)
HOOKS = ("prepare-commit-msg", "pre-push")


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args],
                                   stderr=subprocess.DEVNULL)


def reject(reason):
    sys.exit("GitHub no-reply check failed. " + reason)


def validate(author, committer, label, message=b""):
    if not USER.fullmatch(author):
        reject(f"Use the author's GitHub no-reply email ({label}).")
    # GitHub signs web merges with its own committer identity.
    if committer != b"noreply@github.com" and not USER.fullmatch(committer):
        reject(f"Use the committer's GitHub no-reply email ({label}).")
    for credit in COAUTHOR.findall(message):
        match = re.fullmatch(rb"[^<>]*<([^<>]+)>\s*", credit)
        if not match or not USER.fullmatch(match[1]):
            reject(f"Use each co-author's GitHub no-reply email ({label}).")


def check_history(tips):
    if not tips:
        return  # Deleting refs does not introduce commits.
    if git("rev-parse", "--is-shallow-repository").strip() != b"false":
        reject("Fetch the complete history first.")
    # Lowercase %ae and %ce deliberately ignore .mailmap. Follow both merge parents.
    fields = git("log", "--no-show-signature", "-z", "--format=%H%x00%ae%x00%ce%x00%B",
                 "--end-of-options", *tips, "--").split(b"\0")
    if fields.pop() or not fields or len(fields) % 4:
        reject("Could not read complete commit metadata.")
    for i in range(0, len(fields), 4):
        oid, author, committer, message = fields[i:i + 4]
        validate(author, committer, oid[:12].decode("ascii"), message)
    print(f"GitHub no-reply check passed for {len(fields) // 4} commits.")


def install():
    if subprocess.run(["git", "config", "--get", "core.hooksPath"],
                      stdout=subprocess.DEVNULL).returncode != 1:
        reject("Review your existing core.hooksPath before installing hooks.")
    directory = Path(os.fsdecode(git("rev-parse", "--git-common-dir").rstrip(b"\n"))) / "hooks"
    directory.mkdir(exist_ok=True)
    source = Path(__file__).read_bytes()
    paths = [directory / name for name in HOOKS]
    for path in paths:
        if path.is_symlink() or (path.exists() and path.read_bytes() != source):
            reject(f"Refusing to replace the existing {path.name} hook.")
    for path in paths:
        if not path.exists():
            with path.open("xb") as hook:
                hook.write(source)
        path.chmod(0o700)


def identity(role):
    ident = git("var", f"GIT_{role}_IDENT")
    match = re.search(rb"<([^<>]+)> [0-9]+ [+-][0-9]{4}\s*$", ident)
    if not match:
        reject("Could not read Git identity.")
    return match[1]


def main():
    name = Path(__file__).name
    if name == "prepare-commit-msg":
        validate(identity("AUTHOR"), identity("COMMITTER"), "pending commit",
                 Path(sys.argv[1]).read_bytes())
    elif name == "pre-push":
        tips = []
        for line in sys.stdin.buffer:
            _, oid, _, _ = line.split()
            if oid.strip(b"0"):
                tips.append(oid.decode("ascii"))
        check_history(tips)
    elif sys.argv[1:] == ["install"]:
        install()
    elif len(sys.argv) == 3 and sys.argv[1] == "check":
        check_history([sys.argv[2]])
    else:
        sys.exit("Usage: commit_email.py install | check HEAD")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError):
        reject("Could not verify Git metadata or install hooks.")
