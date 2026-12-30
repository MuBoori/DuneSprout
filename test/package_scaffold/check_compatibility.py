"""Rebuild one authored extension from unchanged bytes across installed source revisions."""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile

from test_installed import NAME, PACKAGE, qualify_registered

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
from compatibility_sources import PUBLIC_BASELINE, revision_pair, unpack_revision
from discovery_schema import DiscoverySchema
from test_generator import installed, run

BASELINE = PUBLIC_BASELINE
HISTORICAL = "c120de65957d7042bc85151eb888eac5a5c5ccfe"
FROZEN = ("cli-output-v1", "inspect-output-v7")
PROJECT = "extension-compatibility"
PROFILE = "release"
JOBS = 2
FRAGMENT = "Reviewed extension: "
AUTHOR_SOURCE = """let heading title =
  let module View = Framework_view.View in
  View.h1 [View.text ("Reviewed extension: " ^ title)]
"""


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


def qualify_pair(*, historical=False):
    pin, candidate = revision_pair(ROOT, HISTORICAL if historical else BASELINE)
    print(f"Extension baseline {pin}, candidate {candidate}", flush=True)
    with tempfile.TemporaryDirectory(prefix="fw-extension-revisions-") as directory:
        baseline, candidate_source = (Path(directory) / name for name in ("baseline", "candidate"))
        for revision, source in ((pin, baseline), (candidate, candidate_source)):
            unpack_revision(ROOT, revision, source)
        for name in FROZEN:
            path = Path("docs") / (name + ".schema.json")
            assert (baseline / path).read_bytes() == (candidate_source / path).read_bytes(), name
        source_bytes = None
        for source_root, revision in ((baseline, pin), (candidate_source, candidate)):
            def generate_project(executable, work, env):
                # Before dsprout, the installed generator was framework-new.
                if revision == pin:
                    executable = executable.with_name("framework-new")
                run([executable, PROJECT], work, env)
                return work / PROJECT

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
                qualify_registered(app, env, profile, extension, manifest, offline, pinned=not (historical and revision == pin),
                                   expected_title=f"{FRAGMENT}{PROJECT} &lt;external&gt; &amp;", jobs=JOBS)
                unchanged = {name: (extension / name).read_bytes() for name in source_bytes}
                assert unchanged == source_bytes
                print(f"{revision}: authored extension tree SHA-256 {tree_digest(unchanged)} and registered view passed",
                      flush=True)

            installed(PROFILE, source_root=source_root, jobs=JOBS,
                      generate_project=generate_project, qualify=qualify)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--historical", action="store_true",
                        help="require the pre-import extension revision in its original history")
    qualify_pair(historical=parser.parse_args().historical)
