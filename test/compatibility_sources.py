"""Local, committed inputs shared by the installed compatibility checks."""
import io
import os
import re
import subprocess
import tarfile

# First source import in the public history. Never substitute HEAD or a moving ref.
PUBLIC_BASELINE = "6d6be5fac399f6e0e4728453603d72d6152b05f4"


def git(root, *args):
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1")
    return subprocess.run(["git", *args], cwd=root, env=env, check=True,
                          capture_output=True, timeout=60).stdout


def revision_pair(root, baseline):
    if not re.fullmatch(r"[0-9a-f]{40}", baseline):
        raise SystemExit("Expected a full baseline commit ID")
    candidate = git(root, "rev-parse", "--verify", "HEAD^{commit}").decode().strip()
    if candidate == baseline:
        raise SystemExit("Candidate and baseline must be distinct commits")
    try:
        git(root, "merge-base", "--is-ancestor", baseline, candidate)
    except subprocess.CalledProcessError as error:
        raise SystemExit(f"Missing or unrelated baseline {baseline}. Use a full checkout "
                         "containing the selected history.") from error
    return baseline, candidate


def unpack_revision(root, revision, directory):
    archive = git(root, "archive", "--format=tar", revision)
    directory.mkdir()
    with tarfile.open(fileobj=io.BytesIO(archive)) as source:
        source.extractall(directory, filter="data")
