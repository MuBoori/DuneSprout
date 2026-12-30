"""Rebuild one authored extension from unchanged bytes across installed source revisions."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

from test_installed import NAME, PACKAGE, qualify_registered

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
from discovery_schema import DiscoverySchema
from test_generator import installed, run

BASELINE = "c120de65957d7042bc85151eb888eac5a5c5ccfe"
FROZEN = ("cli-output-v1", "inspect-output-v7")
PROJECT = "extension-compatibility"
PROFILE = "release"
JOBS = 2
FRAGMENT = "Reviewed extension: "
AUTHOR_SOURCE = """let heading title =
  let module View = Framework_view.View in
  View.h1 [View.text ("Reviewed extension: " ^ title)]
"""


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, env=dict(os.environ, GIT_NO_LAZY_FETCH="1"),
                          check=True, stdout=subprocess.PIPE, timeout=40).stdout


def unpack_revision(revision, directory):
    archive = git("archive", "--format=tar", revision)
    with tarfile.open(fileobj=io.BytesIO(archive)) as source:
        source.extractall(directory, filter="data")


def generate(executable, work, env):
    run([executable, PROJECT], work, env)
    return work / PROJECT


def tree_bytes(directory):
    return {str(path.relative_to(directory)): path.read_bytes()
            for path in sorted(directory.rglob("*")) if path.is_file()}


def tree_digest(files):
    sha = hashlib.sha256()
    for name, data in sorted(files.items()):
        name = name.encode()
        for item in (name, data):
            sha.update(len(item).to_bytes(8, "big"))
            sha.update(item)
    return sha.hexdigest()


def validate_contracts(executable, app, env, sources, manifest):
    for name in FROZEN:
        declared = json.loads((sources / "docs" / (name + ".schema.json")).read_bytes())
        response = json.loads(run([executable, "schema", name, "--json"], app, env))
        assert response["data"]["contract"] == name
        assert response["data"]["document"] == declared
    parsed = json.loads(manifest)
    name = f'inspect-output-v{parsed["data"]["manifest_version"]}'
    emitted = json.loads(run([executable, "schema", name, "--json"], app, env))
    assert DiscoverySchema(emitted["data"]["document"]).accepts(parsed)


def qualify_pair():
    candidate = git("rev-parse", "--verify", "HEAD^{commit}").decode().strip()
    assert candidate != BASELINE, "The candidate must be a distinct source revision"
    try:
        git("merge-base", "--is-ancestor", BASELINE, candidate)
    except subprocess.CalledProcessError as error:
        raise SystemExit("The pinned extension baseline must already exist in the local Git history") from error
    with tempfile.TemporaryDirectory(prefix="fw-extension-revisions-") as directory:
        baseline, candidate_source = (Path(directory) / name for name in ("baseline", "candidate"))
        for revision, source in ((BASELINE, baseline), (candidate, candidate_source)):
            source.mkdir()
            unpack_revision(revision, source)
        for name in FROZEN:
            path = Path("docs") / (name + ".schema.json")
            assert (baseline / path).read_bytes() == (candidate_source / path).read_bytes(), name
        source_bytes = None
        for source_root, revision in ((baseline, BASELINE), (candidate_source, candidate)):
            def qualify(app, env, profile):
                nonlocal source_bytes
                offline = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
                               FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
                work = app.parent
                for package in ("framework-core", "framework-view", "framework-http"):
                    located = Path(run(["ocamlfind", "query", package], app, env).strip()).resolve()
                    assert located.is_relative_to(work / "stage"), package
                executable = app / "_build/default/bootstrap/main.exe"
                run(["dune", "build", "--profile", profile, "-j", str(JOBS), "bootstrap/main.exe"], app, env)
                manifest = run([executable, "inspect", "--json"], app, offline)
                validate_contracts(executable, app, offline, source_root, manifest)
                extension = work / PACKAGE
                if source_bytes is None:
                    run([executable, "make:package", NAME, "--json"], work, offline)
                    (extension / "lib/heading.ml.in").write_text(AUTHOR_SOURCE)
                    source_bytes = tree_bytes(extension)
                else:
                    for name, data in source_bytes.items():
                        path = extension / name
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_bytes(data)
                assert tree_bytes(extension) == source_bytes
                qualify_registered(app, env, profile, extension, manifest, offline, pinned=revision != BASELINE,
                                   expected_title=f"{FRAGMENT}{PROJECT} &lt;external&gt; &amp;", jobs=JOBS)
                unchanged = {name: (extension / name).read_bytes() for name in source_bytes}
                assert unchanged == source_bytes
                print(f"{revision}: authored extension tree SHA-256 {tree_digest(unchanged)} and registered view passed",
                      flush=True)

            installed(PROFILE, source_root=source_root, jobs=JOBS,
                      generate_project=generate, qualify=qualify)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.parse_args()
    qualify_pair()
