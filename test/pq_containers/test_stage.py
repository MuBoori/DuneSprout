"""Offline checks for the Linux OCaml stage: stage_manifest.py and build_stage.py.

No engine is contacted and nothing is built. A recording fake engine answers,
throwaway git repositories stand in for the checkout, and VERIFY runs with
/bin/sh on a fabricated stage tree with a fake ldd. A stage is bound to the
whole revision tree minus stage_manifest.EXCLUDED (fix round 2, I-1), and to a
working tree that matches it (M-1), not to one commit.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import posixpath
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import engine as engine_module  # noqa: E402
import preflight  # noqa: E402
import stage_manifest  # noqa: E402
import build_stage  # noqa: E402

FAILURES = []
IMAGE = "sha256:" + "ab" * 32
REV = "1" * 40
OTHER = "2" * 40
# Amendment 6: the only paths a stage is not bound to.
RECORDS = ("docs/verification/pq-postgres-private-docker.md", "test/pq_containers/artifacts.json")
FINGERPRINT = "92C526AE50DF39470EB2911BED4CF1CA67CBAA92"
KEY_EXPIRY = 1801735600  # 2027-02-04, the opam release key
SIGNED = 1791369578      # 2026-10-07, opam 2.6.1


def check(condition, description):
    print(("ok   " if condition else "FAIL ") + description)
    if not condition:
        FAILURES.append(description)


def raises(call, kind):
    try:
        call()
    except kind as error:
        return error
    return None


def reason(error):
    return getattr(error, "reason", None)


def manifest(**changes):
    record = {"schema_version": 5, "profile": "dev", "revision": REV, "source_digest": "99" * 32,
              "source_exclusions": list(getattr(stage_manifest, "EXCLUDED", ())),
              "source_records_absent": list(getattr(stage_manifest, "EXCLUDED", ())),
              "archive_sha256": "33" * 32, "packages": list(stage_manifest.PACKAGES), "ocaml": "5.5.2",
              "dune": "3.25.0", "postgresql_binding": "5.4.0+framework1",
              "libpq": {"version": "15.20", "ssl": False, "sha256": "44" * 32},
              "digests": {name: "55" * 32 for name in stage_manifest.DIGESTS}}
    record.update(changes)
    return record


def parsing():
    good = manifest()
    check(stage_manifest.parse(json.dumps(good)) == good, "a well-formed stage manifest parses")
    without = dict(good)
    del without["source_digest"]
    cases = [
        ("schema", manifest(schema_version=2)),
        ("the round-5 schema", manifest(schema_version=3)),
        ("the round-8 schema, without the Task 5 probes", manifest(schema_version=4)),
        ("no record absence (Amendment 7)", {k: v for k, v in good.items() if k != "source_records_absent"}),
        ("one record absent", manifest(source_records_absent=[RECORDS[0]])),
        ("no record absent", manifest(source_records_absent=[])),
        ("another exclusion list", manifest(source_exclusions=["docs/", "lib/"])),
        ("no exclusion list", {k: v for k, v in good.items() if k != "source_exclusions"}),
        ("profile", manifest(profile="debug")),
        ("short revision", manifest(revision="abc")),
        ("archive digest", manifest(archive_sha256="zz")),
        ("bad source digest", manifest(source_digest="zz")),
        ("no source digest", without),
        ("missing package", manifest(packages=list(stage_manifest.PACKAGES[:-1]))),
        ("missing probe digest", manifest(digests={k: "55" * 32 for k in stage_manifest.DIGESTS[1:]})),
        ("extra digest", manifest(digests={**{k: "55" * 32 for k in stage_manifest.DIGESTS}, "x": "55" * 32})),
        ("bad digest", manifest(digests={k: "5" for k in stage_manifest.DIGESTS})),
        ("ssl libpq", manifest(libpq={"version": "15.20", "ssl": True, "sha256": "44" * 32})),
        ("wrong libpq", manifest(libpq={"version": "16.1", "ssl": False, "sha256": "44" * 32})),
        ("wrong ocaml", manifest(ocaml="5.4.0")),
        ("wrong binding", manifest(postgresql_binding="5.4.0")),
    ]
    for description, record in cases:
        error = raises(lambda: stage_manifest.parse(json.dumps(record)), stage_manifest.StageError)
        check(reason(error) == "stage_manifest_invalid", f"refuses a manifest with {description}")
    error = raises(lambda: stage_manifest.parse("{not json"), stage_manifest.StageError)
    check(reason(error) == "stage_manifest_invalid", "refuses a manifest that is not JSON")
    for required in ("helper", "relay", "relay_bridge_probe", "sql_bridge_probe", "deployment_probe",
                     "router_probe", "generation_probe", "driver_probe", "standby_reader_probe",
                     "standby_fence_probe", "tenant_standby_probe", "router_bridge_probe"):
        check(required in stage_manifest.DIGESTS, f"the manifest records the {required} digest")


# --- throwaway git checkouts ---------------------------------------------------

def git(repo, *argv):
    env = {"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": str(repo), "LC_ALL": "C",
           "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}
    return subprocess.run(["git", "-C", str(repo), *argv], env=env, capture_output=True, text=True,
                          check=True, timeout=60).stdout.strip()


def commit(repo, files, message):
    for name, text in files.items():
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    return git(repo, "rev-parse", "HEAD")


# A checkout shaped like the repository: the framework sources, the root README,
# an installed doc and a schema read by dune rules under docs/, the documents
# that record pins, a CI workflow, an example and a tracked-but-ignored log.
BASE_FILES = {
    "README.md": "readme\n", "AGENTS.md": "agents\n", ".gitignore": "_build/\n*.log\n",
    "dune": "(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))\n", "dune-project": "(lang dune 3.0)\n",
    "dependencies.opam.export": "export\n", "framework-core.opam": "core\n", "framework-db.opam": "db\n",
    "framework-db-pq.opam": "pq\n", "framework-db-pq-wal.opam": "wal\n", "framework-db-pq-server.opam": "server\n",
    "bin/source.ml": "let source = 1\n",
    "bin/dune": "(rule (target s.ml) (deps ../docs/cli-output-v1.schema.json) (action (with-stdout-to s.ml (echo \"\"))))\n",
    "lib/source.ml": "let source = \"lib\"\n", "lib/keep.log": "tracked although ignored\n",
    "lib/ident.ml": "(* $Id$ *)\n",
    "lib/db_pq_server/dune": ("(install (section doc) (package framework-db-pq-server)\n"
                              " (files (../../docs/verification/guard.md as framework-db-pq-server/operator.md)))\n"),
    "config/opam-repository/source.ml": "let overlay = 1\n", "test/dune": "; tests\n",
    "test/pq_containers/build_stage.py": "driver\n", "test/pq_containers/artifacts.json": "{}\n",
    "test/pq_postgres/source.ml": "let probe = 1\n", "test/pq_sql_server/source.ml": "let probe = 2\n",
    "docs/guide.md": "guide\n", "docs/development.md": "development\n",
    "docs/verification/guard.md": "installed operator guide\n",
    "docs/verification/pq-postgres-private-docker.md": "verification record\n",
    "docs/verification/run.log": "tracked although ignored\n",
    "docs/cli-output-v1.schema.json": "{}\n", ".github/workflows/ci.yml": "on: push\n",
    "examples/demo/main.ml": "let () = ()\n", "examples/demo/dune": "(executable (name main))\n",
}


def checkout(root, extra=None, name="checkout"):
    """A throwaway repository holding BASE_FILES (and `extra`). Returns (repo, revision)."""
    repo = root / name
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    git(repo, "init", "-q")
    for path, text in {**BASE_FILES, **(extra or {})}.items():
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    git(repo, "add", "-A", "-f")
    git(repo, "commit", "-q", "-m", "initial")
    return repo, git(repo, "rev-parse", "HEAD")


def sources(root):
    """Fix rounds 1 and 2: the stage binds to the whole tree minus EXCLUDED; the working tree must match."""
    check(tuple(getattr(stage_manifest, "EXCLUDED", ())) == RECORDS,
          "the exclusion list is exactly the two record files (Amendment 6)")
    repo, built = checkout(root)
    digest = stage_manifest.source_digest(repo, built)
    check(digest is not None and len(digest) == 64, "the source digest of a complete revision is a SHA-256")
    stage = manifest(revision=built, source_digest=digest)
    check(stage_manifest.check_source(stage, repo) == built, "a stage built from HEAD is accepted")
    head = commit(repo, {"test/pq_containers/artifacts.json": '{"stages": {}}\n',
                         "docs/verification/pq-postgres-private-docker.md": "record, revised\n"}, "record")
    check(stage_manifest.check_source(stage, repo) == head and head != built,
          "a commit changing only the two record files keeps the stage valid")
    (repo / "docs/verification/pq-postgres-private-docker.md").write_text("uncommitted record\n")
    check(stage_manifest.check_source(stage, repo) == head, "an uncommitted edit of a record file is not dirty")
    git(repo, "checkout", "--", "docs/verification/pq-postgres-private-docker.md")
    (repo / "lib" / "source.ml").write_text("let source = \"changed\"\n")
    error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
    check(reason(error) == "stage_source_dirty", "an uncommitted change under lib/ refuses the stage")
    git(repo, "checkout", "--", "lib/source.ml")
    (repo / "lib" / "new.ml").write_text("let x = 1\n")
    error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
    check(reason(error) == "stage_source_dirty", "an untracked file under lib/ refuses the stage")
    (repo / "lib" / "new.ml").unlink()
    (repo / "docs" / "draft.md").write_text("draft\n")
    error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
    check(reason(error) == "stage_source_dirty", "an untracked file under docs/, now bound, refuses the stage")
    (repo / "docs" / "draft.md").unlink()
    for path, text in (("docs/development.md", "development, revised\n"), (".github/workflows/ci.yml", "on: [push]\n")):
        description = path
        commit(repo, {path: text}, description)
        error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
        check(reason(error) == "stage_revision_mismatch",
              f"a commit changing only {description} refuses the stage (Amendment 6)")
        git(repo, "revert", "--no-edit", "HEAD")
        check(stage_manifest.check_source(stage, repo) is not None, f"reverting the {description} change restores it")
    commit(repo, {"lib/source.ml": "let source = \"committed\"\n"}, "lib")
    error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
    check(reason(error) == "stage_revision_mismatch", "a committed change under lib/ refuses the stage")
    git(repo, "revert", "--no-edit", "HEAD")
    check(stage_manifest.check_source(stage, repo) is not None,
          "reverting the lib/ change makes the same sources, and the stage, valid again")
    commit(repo, {"test/pq_containers/build_stage.py": "changed driver\n"}, "driver")
    error = raises(lambda: stage_manifest.check_source(stage, repo), stage_manifest.StageError)
    check(reason(error) == "stage_revision_mismatch", "a change to the stage build driver refuses the stage")
    git(repo, "revert", "--no-edit", "HEAD")
    forged = manifest(revision=OTHER, source_digest=digest)
    error = raises(lambda: stage_manifest.check_source(forged, repo), stage_manifest.StageError)
    check(reason(error) == "stage_revision_unknown", "a stage revision missing from the checkout is refused")
    error = raises(lambda: stage_manifest.check_source(manifest(revision=built), repo), stage_manifest.StageError)
    check(reason(error) == "stage_revision_mismatch", "a manifest naming other sources is refused")
    error = raises(lambda: stage_manifest.check_source(stage, root / "not-a-checkout"), stage_manifest.StageError)
    check(reason(error) == "stage_revision_unknown", "an unreadable HEAD is refused, not skipped")
    check(stage_manifest.source_digest(repo, "f" * 40) is None, "an unknown revision yields no digest")
    pin = {"revision": built, "profile": "dev", "source_digest": digest, "archive_sha256": "33" * 32,
           "source_exclusions": list(stage_manifest.EXCLUDED),
           "source_records_absent": list(stage_manifest.EXCLUDED),
           "digests": {name: "55" * 32 for name in stage_manifest.DIGESTS}}
    check(stage_manifest.check_pin(stage, pin) is None, "a manifest matching its pin is accepted")
    for key, value in (("revision", OTHER), ("profile", "release"), ("archive_sha256", "66" * 32),
                       ("source_digest", "77" * 32),
                       ("source_exclusions", ["docs/"]), ("source_records_absent", [RECORDS[1]]), ("digests", {**pin["digests"], "helper": "77" * 32})):
        error = raises(lambda: stage_manifest.check_pin(stage, {**pin, key: value}), stage_manifest.StageError)
        check(reason(error) == "stage_pin_mismatch", f"a manifest differing from its pin in {key} is refused")
    check(stage_manifest.volume_name(REV, "dev") == "fw-pq-stage-" + REV[:12] + "-dev"
          and stage_manifest.volume_name(REV, "release").endswith("-release"),
          "stage volumes are named by revision and profile")
    check(raises(lambda: stage_manifest.volume_name("x", "dev"), ValueError) is not None,
          "a malformed revision never names a volume")
    check(raises(lambda: stage_manifest.volume_name(REV, "debug"), ValueError) is not None,
          "an unknown profile never names a volume")
    return repo, built, digest


# --- fix round 2, I-1: whole-tree binding ---------------------------------------------

def outcome(stage, repo):
    """`READY` or the refusal reason of check_source; a crash is reported as its type."""
    try:
        stage_manifest.check_source(stage, repo)
    except stage_manifest.StageError as error:
        return error.reason
    except Exception as error:  # noqa: BLE001 - a crash is a failure of the case, not a pass
        return f"crash:{type(error).__name__}"
    return "READY"


def built_stage(root, name, extra=None):
    repo, built = checkout(root / "binding", extra, name)
    return repo, built, manifest(revision=built, source_digest=stage_manifest.source_digest(repo, built))


def symlink(repo, path, target):
    (repo / path).parent.mkdir(parents=True, exist_ok=True)
    (repo / path).symlink_to(target)


def gitlink(repo, path):
    """An uninitialised submodule: an empty directory in the working tree, a gitlink in the index."""
    head = git(repo, "rev-parse", "HEAD")
    (repo / path).mkdir(parents=True, exist_ok=True)
    git(repo, "update-index", "--add", "--cacheinfo", f"160000,{head},{path}")


def committed(repo, change, message="change"):
    change(repo)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "--allow-empty", "-m", message)


def write(path, text):
    def change(repo):
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text(text)
    return change


INSTALL = "(install (section lib) (package framework-db-pq) (files evil.ml))\n"
ESCAPES = [
    ("the installed operator doc under docs/", write("docs/verification/guard.md", "edited\n")),
    ("a schema under docs/ that bin/dune reads", write("docs/cli-output-v1.schema.json", "{\"x\": 1}\n")),
    ("the root README", write("README.md", "edited\n")),
    ("AGENTS.md", write("AGENTS.md", "edited\n")),
    ("a root .gitattributes", write(".gitattributes", "lib/** export-ignore\n")),
    ("a .gitattributes under docs/", write("docs/.gitattributes", "*.md export-subst\n")),
    ("a dune-workspace", write("dune-workspace", "(lang dune 3.0)\n(env (_ (flags (:standard -w -a))))\n")),
    ("a dune install stanza in examples/", lambda r: (write("examples/evil/dune", INSTALL)(r),
                                                     write("examples/evil/evil.ml", "let x = 1\n")(r))),
    ("a dune install stanza in another test directory", write("test/schedule/dune", INSTALL)),
    ("a dune install stanza in config/", write("config/postgresql/dune", INSTALL)),
    ("a dune install stanza in scripts/", write("scripts/dune", INSTALL)),
    ("a dune file under docs/", write("docs/dune", "(install (section doc) (package framework-db) (files guide.md))\n")),
    ("an opam file under docs/", write("docs/framework-db.opam", "opam-version: \"2.0\"\n")),
    ("a dune.inc under docs/", write("docs/rules/dune.inc", "(rule (alias x) (action (progn)))\n")),
    ("a symlink in examples/", lambda r: symlink(r, "examples/link.ml", "../lib/source.ml")),
    ("a symlink under docs/", lambda r: symlink(r, "docs/link.md", "../lib/source.ml")),
    ("a gitlink in lib/", lambda r: gitlink(r, "lib/vendor")),
    ("a gitlink under docs/", lambda r: gitlink(r, "docs/vendor")),
    ("a changed executable bit", lambda r: (r / "lib/source.ml").chmod(0o755)),
    ("a stray file in examples/", write("examples/notes.txt", "notes\n")),
    # Amendment 6: documentation, CI workflows and every other path are bound.
    ("docs/development.md", write("docs/development.md", "edited\n")),
    (".github/workflows/ci.yml", write(".github/workflows/ci.yml", "on: [push, pull_request]\n")),
    ("a new document under docs/", write("docs/sub/new.md", "new\n")),
    ("a deleted document under docs/", lambda r: (r / "docs/guide.md").unlink()),
    ("another document beside the verification record", write("docs/verification/other.md", "x\n")),
    ("a tracked file under .internal/", write(".internal/notes.md", "n\n")),
]
# Each (dune file and referenced document at build time, edit after it): a
# document a dune rule reads is bound (since fix round 4 every document is).
REFERENCES = [
    ("a glob_files reference", {"examples/g/dune": "(rule (target g.ml) (deps (glob_files ../../docs/data/*.json)) (action (with-stdout-to g.ml (echo \"\"))))\n",
                                "docs/data/a.json": "{}\n"}, write("docs/data/b.json", "{}\n")),
    ("a glob_files_rec reference", {"examples/r/dune": "(rule (target r.ml) (deps (glob_files_rec ../../docs/tree/*.md)) (action (with-stdout-to r.ml (echo \"\"))))\n",
                                    "docs/tree/a/b.md": "b\n"}, write("docs/tree/a/b.md", "edited\n")),
    ("a source_tree reference", {"examples/t/dune": "(rule (target t.ml) (deps (source_tree ../../docs/assets)) (action (with-stdout-to t.ml (echo \"\"))))\n",
                                 "docs/assets/x/a.txt": "a\n"}, write("docs/assets/x/a.txt", "edited\n")),
    ("a %{project_root} reference", {"examples/p/dune": "(rule (target p.ml) (deps %{project_root}/docs/p.txt) (action (with-stdout-to p.ml (echo \"\"))))\n",
                                     "docs/p.txt": "p\n"}, write("docs/p.txt", "edited\n")),
    ("a %{dep:...} reference in a string", {"examples/s/dune": "(rule (target s.ml) (action (with-stdout-to s.ml (system \"cat %{dep:../../docs/s.txt}\"))))\n",
                                            "docs/s.txt": "s\n"}, write("docs/s.txt", "edited\n")),
    ("a subdir stanza under docs/", {"docs/dune": "(subdir sub (rule (target n.ml) (deps notes.md) (action (with-stdout-to n.ml (echo \"\")))))\n",
                                     "docs/sub/notes.md": "n\n"}, write("docs/sub/notes.md", "edited\n")),
    ("include_subdirs in examples/", {"examples/dune": "(include_subdirs unqualified)\n"}, write("examples/demo/main.ml", "let () = print_newline ()\n")),
    ("a copy_files reference", {"examples/c/dune": "(copy_files ../../docs/code/*.ml)\n", "docs/code/a.ml": "let a = 1\n"},
     write("docs/code/b.ml", "let b = 2\n")),
]
# A dune file under docs/ that installs named documents, like the repository's
# docs/dune: it binds what it names and the sources dune reads unnamed, not the
# other documents beside it.
DOCS_DUNE = {"docs/dune": ("(install (section share) (package framework-db) (files guide.md))\n"
                           "(library (name docs_lib) (foreign_stubs (language c) (names stub)))\n"),
             "docs/stub.c": "int stub;\n", "docs/docs_lib.ml": "let x = 1\n"}
RUNTEST_ONLY = {"test/x/dune": ("(rule (alias runtest) (deps (source_tree ../..) ../../docs/development.md\n"
                                 "  (glob_files_rec ../../docs/**)) (action (run python3 %{dep:check.py} ../../docs)))\n"
                                 "(alias (name runtest) (deps ../../test/pq_containers/artifacts.json))\n"
                                 "(cram (deps (source_tree ../../docs)))\n"), "test/x/check.py": "pass\n"}
REFERENCES += [
    ("an alias rule that also writes a target", {"examples/w/dune": ("(rule (alias w) (deps ../../docs/w.txt)\n"
                                                                     " (action (with-stdout-to w.out (run cat %{deps}))))\n"),
                                                 "docs/w.txt": "w\n"}, write("docs/w.txt", "edited\n")),
    ("a rule with an alias and a target", {"examples/w/dune": ("(rule (alias w) (targets w.out) (deps ../../docs/w.txt)\n"
                                                               " (action (run cp %{deps} w.out)))\n"),
                                           "docs/w.txt": "w\n"}, write("docs/w.txt", "edited\n")),
    ("an extra_objects stem", {"examples/o/dune": "(executable (name o) (extra_objects ../../docs/blob/prebuilt))\n",
                               "docs/blob/prebuilt.o": "object\n"}, write("docs/blob/prebuilt.o", "other object\n")),
    ("a directory argument of a producing rule",
     {"examples/d/dune": "(rule (target d.ml) (action (with-stdout-to d.ml (run ls ../../docs/listing))))\n",
      "docs/listing/a.txt": "a\n"}, write("docs/listing/sub/b.txt", "b\n")),
    ("a ** glob at the end of a producing rule's word",
     {"examples/k/dune": "(rule (target k.ml) (deps ../../docs/deep/**) (action (with-stdout-to k.ml (echo \"\"))))\n",
      "docs/deep/a/b.md": "b\n"}, write("docs/deep/a/b.md", "edited\n")),
    ("an alias-only rule beside a producing one", {**RUNTEST_ONLY, "test/x/dune": RUNTEST_ONLY["test/x/dune"]
                                                    + "(rule (with-stdout-to y.ml (cat ../../docs/y.txt)))\n",
                                                    "docs/y.txt": "y\n"}, write("docs/y.txt", "edited\n")),

    ("an install stanza in docs/dune", DOCS_DUNE, write("docs/guide.md", "edited\n")),
    ("a module beside docs/dune", DOCS_DUNE, write("docs/other.ml", "let y = 2\n")),
    ("a foreign stub named in docs/dune", DOCS_DUNE, write("docs/stub.c", "int stub2;\n")),
    ("an odoc page beside docs/dune", DOCS_DUNE, write("docs/index.mld", "{0 Index}\n")),
]
# Amendment 6: an alias-only rule, alias or cram stanza may name a record file
# (test/pq_containers/dune does): it produces nothing the stage build installs.
UNBOUND_WITH = [
    ("artifacts.json read only by an alias stanza", RUNTEST_ONLY,
     write("test/pq_containers/artifacts.json", "{\"x\": 1}\n")),
    ("the verification record under a tree only alias-only rules read", RUNTEST_ONLY,
     write("docs/verification/pq-postgres-private-docker.md", "x\n")),
    ("artifacts.json named by alias-only rules like test/pq_containers/dune",
     {"test/pq_containers/dune": ("(rule (alias runtest) (deps engine.py artifacts.json)\n"
                                  " (action (run python3 -B %{dep:test_stage.py})))\n"),
      "test/pq_containers/engine.py": "pass\n", "test/pq_containers/test_stage.py": "pass\n"},
     write("test/pq_containers/artifacts.json", "{\"x\": 2}\n")),
    ("the verification record beside a docs/dune that does not name it", DOCS_DUNE,
     write("docs/verification/pq-postgres-private-docker.md", "x\n")),
]
UNBOUND = [
    ("the pq-postgres-private-docker verification record", write("docs/verification/pq-postgres-private-docker.md", "x\n")),
    ("test/pq_containers/artifacts.json", write("test/pq_containers/artifacts.json", "{\"stages\": {}}\n")),
    ("both record files", lambda r: (write("docs/verification/pq-postgres-private-docker.md", "y\n")(r),
                                     write("test/pq_containers/artifacts.json", "{\"stages\": 1}\n")(r))),
]


def binding(root):
    """Fix round 2, I-1: escapes outside the round-1 SOURCE_PATHS refuse the stage; excluded edits do not."""
    for description, change in ESCAPES:
        repo, built, stage = built_stage(root, "escape")
        committed(repo, change)
        found = outcome(stage, repo)
        check(found == "stage_revision_mismatch", f"a commit adding or changing {description} refuses the stage ({found})")
    for description, extra, change in REFERENCES:
        repo, built, stage = built_stage(root, "reference", extra)
        check(outcome(stage, repo) == "READY", f"a stage built with {description} is accepted at its revision")
        committed(repo, change)
        found = outcome(stage, repo)
        check(found == "stage_revision_mismatch", f"a document under docs/ read through {description} is bound ({found})")
    for description, change in UNBOUND:
        repo, built, stage = built_stage(root, "unbound")
        committed(repo, change)
        found = outcome(stage, repo)
        check(found == "READY", f"a commit changing only {description} keeps the stage valid ({found})")
    for description, extra, change in UNBOUND_WITH:
        repo, built, stage = built_stage(root, "unbound-with", extra)
        committed(repo, change)
        found = outcome(stage, repo)
        check(found == "READY", f"{description} stays unbound ({found})")
    repo, built, stage = built_stage(root, "exclusions")
    saved = getattr(stage_manifest, "EXCLUDED", None)
    try:
        stage_manifest.EXCLUDED = (*(saved or ()), "README.md")
        widened = stage_manifest.source_digest(repo, built)
    finally:
        if saved is None:
            del stage_manifest.EXCLUDED
        else:
            stage_manifest.EXCLUDED = saved
    check(widened is not None and widened != stage["source_digest"], "the exclusion list is part of the source digest")
    committed(repo, write("lib/source.ml", "let source = \"moved\"\n"))
    head = git(repo, "rev-parse", "HEAD")
    found = outcome({**stage, "source_digest": stage_manifest.source_digest(repo, head)}, repo)
    check(found == "stage_revision_mismatch",
          f"a manifest carrying HEAD's source digest under an older revision is refused ({found})")
    repo, built, stage = built_stage(root, "exclusions")
    found = outcome({**stage, "source_exclusions": [*stage["source_exclusions"], "examples/"]}, repo)
    check(found == "stage_revision_mismatch", f"a manifest recording another exclusion list is refused ({found})")
    lines = getattr(stage_manifest, "bound_paths", lambda *a: None)(repo, built)
    check(lines is not None and "docs/verification/guard.md" in lines and "docs/cli-output-v1.schema.json" in lines
          and "README.md" in lines and "docs/development.md" in lines and ".github/workflows/ci.yml" in lines
          and "docs/verification/run.log" in lines and not set(RECORDS) & set(lines),
          "bound_paths names every path but the two record files (Amendment 6)")
    repo, built, stage = built_stage(root, "internal")
    info_exclude(repo, ".internal/", ".internal/sdd/report.md", "notes\n")
    found = outcome(stage, repo)
    check(found == "READY", f"an ignored .internal/ directory is never listed, so it is not dirty ({found})")
    write(".internal/.gitignore", "*\n")(repo)
    (repo / ".git/info/exclude").write_text("")
    found = outcome(stage, repo)
    check(found == "READY", f"a .internal/ ignored by its own .gitignore, like the checkout's, is not dirty ({found})")
    (repo / ".internal/.gitignore").unlink()
    found = outcome(stage, repo)
    check(found == "stage_source_dirty", f"an untracked .internal/ file that is not ignored is dirty ({found})")


# --- fix round 3, I-1: fail closed on what the binder does not model --------------------------

def link_to(path, target):
    return lambda repo: symlink(repo, path, target)


COPY_PAYLOAD = "(rule (target c.ml) (action (copy {} c.ml)))\n"
# Each (description, files and links planted under lib/proof/ at build time).
# Commit A plants the construct and docs/proof/payload.md; commit B changes only
# that document. Round 2 gave A and B the same source digest (the reviewer's
# escapes); now the construct itself is refused.
UNMODELLED = [
    # (1) include: the included file's contents were bound but never scanned.
    ("an (include ...) stanza", {"lib/proof/dune": "(include rules.sexp)\n",
                                 "lib/proof/rules.sexp": COPY_PAYLOAD.format("../../docs/proof/payload.md")}),
    ("a (deps (include ...)) field", {"lib/proof/dune": ("(rule (target c.ml) (deps (include deps.sexp))\n"
                                                         " (action (with-stdout-to c.ml (cat %{deps}))))\n"),
                                      "lib/proof/deps.sexp": "(../../docs/proof/payload.md)\n"}),
    ("a dynamic_include stanza", {"lib/proof/dune": "(dynamic_include rules.sexp)\n"}),
    ("a committed file read by (:include ...)", {"lib/proof/dune": ("(library (name proof)\n"
                                                                    " (flags (:standard (:include flags.sexp))))\n"),
                                                 "lib/proof/flags.sexp": "(-I ../../docs/proof)\n"}),
    ("a committed document read by %{read:...}",
     {"lib/proof/dune": "(rule (target c.ml) (action (with-stdout-to c.ml (echo %{read:../../docs/proof/payload.md}))))\n"}),
    ("a committed file read by %{read:...}", {"lib/proof/dune": COPY_PAYLOAD.format("%{read:where.txt}"),
                                              "lib/proof/where.txt": "../../docs/proof/payload.md\n"}),
    # (2) links: a bound link whose target is not bound.
    ("a link to the verification record", {"lib/proof/dune": "(library (name proof))\n",
                                           "@lib/proof/payload.ml": "../../docs/verification/pq-postgres-private-docker.md"}),
    ("a link to a directory", {"lib/proof/dune": COPY_PAYLOAD.format("up/docs/proof/payload.md"),
                               "@lib/proof/up": "../.."}),
    ("a link to a directory that is not excluded", {"@lib/proof/examples": "../../examples"}),
    ("a link named dune", {"@lib/proof/dune": "../../examples/notes.txt",
                           "examples/notes.txt": COPY_PAYLOAD.format("../../docs/proof/payload.md")}),
    ("an absolute link", {"@lib/proof/payload.ml": "/etc/hosts"}),
    ("a link out of the tree", {"@lib/proof/payload.ml": "../../../outside.ml"}),
    ("a link through another link to artifacts.json", {"@lib/proof/payload.ml": "hop.ml",
                                                       "@lib/proof/hop.ml": "../../test/pq_containers/artifacts.json"}),
    ("a link loop", {"@lib/proof/a.ml": "b.ml", "@lib/proof/b.ml": "a.ml"}),
    ("a dangling link to a record file's path", {"@lib/proof/notes.json": "../../test/pq_containers/artifacts.json",
                                                 "test/pq_containers/artifacts.json": None}),
    # (3) string escapes, line continuations and block strings.
    ("a \\x2e string escape", {"lib/proof/dune": COPY_PAYLOAD.format('"\\x2e\\x2e/../docs/proof/payload.md"')}),
    ("a decimal string escape", {"lib/proof/dune": COPY_PAYLOAD.format('"../..\\047docs/proof/payload.md"')}),
    ("a line continuation", {"lib/proof/dune": COPY_PAYLOAD.format('"../../do\\\n   cs/proof/payload.md"')}),
    ("a \\| block string", {"lib/proof/dune": "(rule (target c.ml) (action (copy\n  \"\\| ../../docs/proof/payload.md\n  c.ml)))\n"}),
    ("a \\% string escape", {"lib/proof/dune": COPY_PAYLOAD.format('"\\%{env:P=../../docs/proof/payload.md}"')}),
    ("a backslash outside a string", {"lib/proof/dune": "(dirs :standard \\ x)\n"}),
    ("a block comment", {"lib/proof/dune": "#| ; |# " + COPY_PAYLOAD.format("../../docs/proof/payload.md")}),
    ("a character that is not printable ASCII", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/pay\u00a0load.md")}),
    ("a control character", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/pay\x1cload.md")}),
    # (4) variables inside a path word.
    ("%{profile} inside a path", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/%{profile}.sexp")}),
    ("%{system} inside a path", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/%{system}.sexp")}),
    ("a nested variable in %{read:...}", {"lib/proof/dune": ("(rule (target c.ml) (action (with-stdout-to c.ml\n"
                                                             " (echo %{read:../../docs/proof/%{profile}.sexp}))))\n")}),
    ("%{dep:...} followed by more of the path", {"lib/proof/dune": COPY_PAYLOAD.format("%{dep:../../docs/proof/pay}load.md")}),
    ("%{dep:...} after a partial name", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/pay%{dep:load.md}")}),
    ("%{ext_obj} inside a path", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/proof/x%{ext_obj}/payload.md")}),
    ("%{workspace_root} inside a path", {"lib/proof/dune": COPY_PAYLOAD.format("x%{workspace_root}/docs/proof/payload.md")}),
    ("%{ocaml_bin} with .. after it", {"lib/proof/dune": COPY_PAYLOAD.format("%{ocaml_bin}/../../src/docs/proof/payload.md")}),
    ("%{target} inside a path", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/%{target}")}),
    ("an unknown variable as a whole word", {"lib/proof/dune": COPY_PAYLOAD.format("%{read-dir}")}),
    ("an unknown variable with an argument", {"lib/proof/dune": COPY_PAYLOAD.format("%{lib-private:proof:../../docs/proof/payload.md}")}),
    ("%{dep:...} of an absolute path", {"lib/proof/dune": COPY_PAYLOAD.format("%{dep:/opt/framework-stage/src/docs/proof/payload.md}")}),
    ("%{exe:...} of a path above the root", {"lib/proof/dune": COPY_PAYLOAD.format("%{exe:../../../src/docs/proof/payload.md}")}),
    ("a malformed variable", {"lib/proof/dune": COPY_PAYLOAD.format("%{dep:../../docs/proof/payload.md")}),
    ("a variable nested in an %{env:...} default",
     {"lib/proof/dune": COPY_PAYLOAD.format("%{env:PROOF=%{env:Q=}../../docs/proof/payload.md}")}),
    # (5) an environment default.
    ("an %{env:...} default", {"lib/proof/dune": COPY_PAYLOAD.format("%{env:PROOF=../../docs/proof/payload.md}")}),
    ("an %{env:...} without a default", {"lib/proof/dune": COPY_PAYLOAD.format("%{env:PROOF}")}),
    # Paths the binder cannot follow lexically, and an unparsable file (M-c).
    ("an absolute path", {"lib/proof/dune": COPY_PAYLOAD.format("/opt/framework-stage/src/docs/proof/payload.md")}),
    ("a path above the root", {"lib/proof/dune": COPY_PAYLOAD.format("../../../src/docs/proof/payload.md")}),
    ("a glob in a directory part", {"lib/proof/dune": ("(rule (target c.ml) (deps (glob_files ../../doc[s]/proof/*.md))\n"
                                                       " (action (with-stdout-to c.ml (cat %{deps}))))\n")}),
    ("a glob_files_rec with a pattern in a directory part",
     {"lib/proof/dune": "(rule (target c.ml) (deps (glob_files_rec ../../d*/*.md)) (action (with-stdout-to c.ml (cat %{deps}))))\n"}),
    ("a ** glob in a directory part", {"lib/proof/dune": "(rule (target c.ml) (deps ../../docs/**/*.md) (action (with-stdout-to c.ml (echo \"\"))))\n"}),
    ("an unparsable dune file", {"lib/proof/dune": "(rule (alias x) (deps ../../docs/proof/payload.md)\n"}),
    ("an unbalanced dune file", {"lib/proof/dune": "(library (name proof)))\n"}),
    ("an unterminated string at the top level", {"lib/proof/dune": "(library (name proof))\n\"../../docs/proof/payload.md\n"}),
    ("an unterminated string", {"lib/proof/dune": "(rule (target c.ml) (action (copy \"../../docs/proof/payload.md c.ml)))\n"}),
    ("an include in a dune file under docs/", {"docs/proof/dune": "(include rules.sexp)\n"}),
    ("an include in dune-project", {"dune-project": "(lang dune 3.0)\n(include rules.sexp)\n"}),
    ("a string escape in a dune-workspace", {"dune-workspace": "(lang dune 3.0)\n(env (_ (flags \"\\x2d\")))\n"}),
]
# Forms the real tree uses, each accepted on its own (no refusal), and their documents still bound.
MODELLED = [
    ("%{ocaml_bin}/tool", "(rule (targets x.a) (action (run %{ocaml_bin}/ocamlmklib -o x)))\n"),
    ("a stem followed by %{ext_obj}", "(rule (targets y) (deps (:objects a%{ext_obj} b%{ext_lib} c%{ext_dll})) (action (run ld %{objects})))\n"),
    ("an option holding %{env:NAME=}", "(rule (target c.ml) (action (run t --chrome=%{env:FRAMEWORK_TEST_CHROME=} \"%{env:P=}\")))\n"),
    ("%{dep:...} after a directory part", "(executable (name m) (link_flags (-ccopt test/%{dep:x.o} ./%{exe:b.exe})))\n"),
    ("named dependencies", "(rule (target c.ml) (deps (:documents (glob_files ../docs/*.json))) (action (run e %{documents})))\n"),
    ("whole-word variables", "(rule (targets c.ml d.ml) (deps a) (action (run %{ocamlc} %{cc} %{deps} %{target} %{targets} %{system})))\n"),
    ("a root variable at the start of a word", "(rule (target c.ml) (action (run f --build-root %{workspace_root} %{project_root}/lib)))\n"),
    ("literal-argument variables", "(rule (target c.ml) (action (run %{bin:x} %{lib:p:f} %{lib-available:p} %{cmi:m} %{dep:../lib/source.ml})))\n"),
    ("%{read-strings:...} of a rule target", "(library (name l) (library_flags (%{read-strings:generated_flags})))\n"),
    ("(:include ...) of a rule target", "(library (name l) (flags (:standard (:include generated.sexp))))\n"),
    ("the \\n and \\\" string escapes", "(rule (with-stdout-to c.ml (echo \"open X\\n let s = \\\"s\\\"\")))\n"),
    ("a #; datum comment", "#;(rule (target c.ml) (action (copy ../docs/proof/payload.md c.ml)))\n(library (name l))\n"),
]


def plant(repo, files):
    for path, text in files.items():
        if path.startswith("@"):
            symlink(repo, path[1:], text)
        elif text is None:
            (repo / path).unlink()
        else:
            write(path, text)(repo)


def unmodelled(root):
    """Fix round 3, I-1, M-c: a construct the binder does not model is refused at the build and at preflight."""
    for description, files in UNMODELLED:
        repo, built, stage = built_stage(root, "unmodelled")
        committed(repo, lambda r: (plant(r, files), write("docs/proof/payload.md", "let v = 1\n")(r),
                                   write("docs/proof/dev.sexp", "let v = 1\n")(r)), "A")
        planted = git(repo, "rev-parse", "HEAD")
        error = raises(lambda: build_stage.stage_source_digest(repo, planted), Exception)
        refused_a = reason(error) == "stage_source_unmodelled" and isinstance(error, build_stage.StageBuildError)
        before = None if error else build_stage.stage_source_digest(repo, planted)
        committed(repo, lambda r: (write("docs/proof/payload.md", "let v = 2\n")(r),
                                   write("docs/proof/dev.sexp", "let v = 2\n")(r)), "B")
        after = raises(lambda: build_stage.stage_source_digest(repo, git(repo, "rev-parse", "HEAD")), Exception)
        if after is None:
            after = build_stage.stage_source_digest(repo, git(repo, "rev-parse", "HEAD"))
        check(refused_a and reason(after) == "stage_source_unmodelled",
              f"the build refuses {description} ({reason(error) or 'digest'}, "
              f"{'escape: a docs-only change kept the digest' if before == after else 'digest changed'})")
        found = outcome(stage, repo)
        check(found == "stage_source_unmodelled", f"preflight refuses a committed {description} ({found})")
        repo, built, stage = built_stage(root, "unmodelled-worktree")
        plant(repo, {**files, "docs/proof/payload.md": "let v = 1\n"})
        found = outcome(stage, repo)
        check(found == "stage_source_unmodelled", f"preflight refuses an uncommitted {description} ({found})")
    entries = [("100644", "blob", "0" * 40, path) for path in ("lib/source.ml", "lib/dune", "docs/proof/payload.md",
                                                                "docs/x.json", "docs/b.lib")]
    for description, text in MODELLED:
        error = raises(lambda: stage_manifest.bound_entries(entries, {"lib/dune": text}), Exception)
        check(error is None, f"the binder models {description} ({error!r})")
    bound = {e[3] for e in stage_manifest.bound_entries(entries, {"lib/dune": MODELLED[4][1]})}
    check("docs/x.json" in bound, "a named dependency's glob still binds the documents it names")
    bound = {e[3] for e in stage_manifest.bound_entries(entries, {"lib/dune": "(rule (targets y) (deps ../docs/b%{ext_lib}) (action (run t)))\n"})}
    check("docs/b.lib" in bound, "a stem followed by %{ext_lib} binds the files of that stem")
    link = [("120000", "blob", "0" * 40, "lib/alias.ml")]
    error = raises(lambda: stage_manifest.bound_entries(entries + link, {"lib/dune": "(library (name l))\n"}),
                   stage_manifest.StageError)
    check(reason(error) == "stage_source_unmodelled", "a link whose target was not read is refused")
    check(raises(lambda: stage_manifest.bound_entries(entries + link, {}, links={"lib/alias.ml": "source.ml"}),
                 Exception) is None, "a link to a file in the tree outside the exclusions is modelled")
    check(raises(lambda: stage_manifest.bound_entries(entries + link, {}, links={"lib/alias.ml": "../lib/./source.ml"}),
                 Exception) is None, "a link climbing out of and back into its directory is modelled")
    check({"stage_source_unmodelled"} <= set(engine_module.FAIL_CODES), "stage_source_unmodelled is a closed failure code")
    real_tree()


# --- fix round 4 (Amendment 6): what could still read a record file ---------------------------

PAYLOAD = "docs/proof/payload.md"
GEN = ("(rule (target gen) (action (with-stdout-to gen (progn (echo ../../do) (echo cs/proof/payload.md)))))\n")
# Each (description, files planted at commit A, the payload, a word the refusal must name or None).
# Commit A plants the construct and the payload, commit B changes only the payload.
# The I-1..I-4 cases are the round-3 review's escapes: the round-3 binder (docs/
# excluded) gave A and B the same source digest and the stage stayed READY. Now
# each construct is refused on its own (stage_source_unmodelled naming it), and
# the cases naming a record file are refused because the record is not bound.
ROUND4 = [
    ("I-1 chdir to the workspace root",
     {"lib/proof/dune": ("(rule (target c.ml)\n"
                         " (action (chdir %{workspace_root} (copy docs/proof/payload.md lib/proof/c.ml))))\n")},
     PAYLOAD, "chdir"),
    ("I-1 chdir up with with-stdin-from",
     {"lib/proof/dune": ("(rule (target c.ml) (action (chdir ../..\n"
                         "  (with-stdin-from docs/proof/payload.md (with-stdout-to lib/proof/c.ml (run cat))))))\n")},
     PAYLOAD, "chdir"),
    ("I-1 chdir naming the verification record",
     {"lib/proof/dune": ("(rule (target c.ml) (action (chdir %{workspace_root}\n"
                         "  (copy docs/verification/pq-postgres-private-docker.md lib/proof/c.ml))))\n")},
     RECORDS[0], None),
    ("I-2 a %{lib:...} file part leaving the library",
     {"lib/proof/dune": COPY_PAYLOAD.format("%{lib:proof:../../../../default/docs/proof/payload.md}")},
     PAYLOAD, "%{lib"),
    ("I-2 a %{lib:...} file part with a directory",
     {"lib/proof/dune": COPY_PAYLOAD.format("%{lib:proof:sub/payload.md}")}, PAYLOAD, "%{lib"),
    ("I-2 a %{lib:...} file part that is ..",
     {"lib/proof/dune": "(rule (target c.ml) (action (with-stdout-to c.ml (run cat %{lib:proof:..}))))\n"}, PAYLOAD, "%{lib"),
    ("I-2 a %{lib-available:...} with a path",
     {"lib/proof/dune": "(rule (target c.ml) (enabled_if %{lib-available:../docs}) (action (with-stdout-to c.ml (echo x))))\n"},
     PAYLOAD, "%{lib"),
    ("I-2 a %{lib:...} file part naming the verification record",
     {"lib/proof/dune": COPY_PAYLOAD.format("%{lib:proof:../../../../default/docs/verification/pq-postgres-private-docker.md}")},
     RECORDS[0], None),
    ("I-3 env-vars feeding %{env:...}",
     {"lib/proof/dune": "(env (_ (env-vars (P ../../do))))\n" + COPY_PAYLOAD.format("%{env:P=}cs/proof/payload.md")},
     PAYLOAD, "env-vars"),
    ("I-3 env-vars in a dune-workspace",
     {"dune-workspace": "(lang dune 3.0)\n(env (_ (env-vars (P ../../do))))\n",
      "lib/proof/dune": COPY_PAYLOAD.format("%{env:P=}cs/proof/payload.md")}, PAYLOAD, "env-vars"),
    ("I-3 env-vars with a value no %{env:...} reads",
     {"lib/proof/dune": "(env (_ (env-vars (OCAMLPARAM _,I=../../docs/proof))))\n(library (name proof))\n"},
     PAYLOAD, "env-vars"),
    ("I-3 a plain env-vars value read by %{env:...}",
     {"lib/proof/dune": "(env (_ (env-vars (P docs))))\n" + COPY_PAYLOAD.format("../../%{env:P=}/proof/payload.md")},
     PAYLOAD, "%{env:P=}"),
    ("I-3 env-vars feeding the record's name",
     {"lib/proof/dune": ("(env (_ (env-vars (P docs/verification/pq-postgres-private-))))\n"
                         "(rule (target c.ml) (action (chdir %{workspace_root} (copy %{env:P=}docker.md lib/proof/c.ml))))\n")},
     RECORDS[0], None),
    ("I-4 a generated %{read-lines:...} in deps",
     {"lib/proof/dune": GEN + "(rule (target c.ml) (deps %{read-lines:gen}) (action (with-stdout-to c.ml (cat %{deps}))))\n"},
     PAYLOAD, "flag field"),
    ("I-4 a generated %{read-lines:...} in a flags list inside deps",
     {"lib/proof/dune": GEN + "(rule (target c.ml) (deps (flags %{read-lines:gen})) (action (with-stdout-to c.ml (cat %{deps}))))\n"},
     PAYLOAD, "flag field"),
    ("I-4 a generated %{read:...} in an action",
     {"lib/proof/dune": GEN + COPY_PAYLOAD.format("%{read:gen}")}, PAYLOAD, "flag field"),
    ("I-4 a generated (:include ...) outside a flag field",
     {"lib/proof/dune": GEN + "(rule (target c.ml) (deps (:include gen)) (action (with-stdout-to c.ml (cat %{deps}))))\n"},
     PAYLOAD, "flag field"),
    ("I-4 a generated %{read-lines:...} of the record's name",
     {"lib/proof/dune": ("(rule (target gen) (action (with-stdout-to gen (progn (echo ../../docs/verification/)\n"
                         "  (echo pq-postgres-private-docker.md)))))\n"
                         "(rule (target c.ml) (deps %{read-lines:gen}) (action (with-stdout-to c.ml (cat %{deps}))))\n")},
     RECORDS[0], None),
    # Amendment 6: a producing stanza that names or covers a record file.
    ("a record named in a producing rule", {"lib/proof/dune": COPY_PAYLOAD.format("../../docs/verification/pq-postgres-private-docker.md")},
     RECORDS[0], "record file"),
    ("a record named in another case", {"lib/proof/dune": COPY_PAYLOAD.format("../../test/pq_containers/ARTIFACTS.json")},
     RECORDS[1], "record file"),
    ("artifacts.json in an install stanza",
     {"lib/proof/dune": "(install (section share) (package framework-db) (files ../../test/pq_containers/artifacts.json))\n"},
     RECORDS[1], "record file"),
    ("a record name split by a variable",
     {"lib/proof/dune": COPY_PAYLOAD.format("../../test/pq_containers/artifacts%{env:X=}.json")}, RECORDS[1], "record file"),
    ("a record name in an option, split by a variable",
     {"lib/proof/dune": "(rule (target c.ml) (action (with-stdout-to c.ml (run cat --file=../../test/pq_containers/artifacts%{env:X=}.json))))\n"},
     RECORDS[1], "record file"),
    ("a glob over the record's directory",
     {"lib/proof/dune": "(rule (target c.ml) (deps (glob_files ../../docs/verification/*.md)) (action (with-stdout-to c.ml (cat %{deps}))))\n"},
     RECORDS[0], "record file"),
    ("a copy_files over test/pq_containers", {"lib/proof/dune": "(copy_files ../../test/pq_containers/*.json)\n"},
     RECORDS[1], "record file"),
    ("an extra_objects stem naming artifacts", {"lib/proof/dune": "(executable (name o) (extra_objects ../../test/pq_containers/artifacts))\n"},
     RECORDS[1], "record file"),
    ("a directory argument holding a record",
     {"lib/proof/dune": "(rule (target d.ml) (action (with-stdout-to d.ml (run ls ../../docs/verification))))\n"},
     RECORDS[0], "record file"),
    ("a directory argument above a record",
     {"lib/proof/dune": "(rule (target d.ml) (action (with-stdout-to d.ml (run tar cf - ../../test))))\n"},
     RECORDS[1], "record file"),
    ("a source_tree over a record",
     {"lib/proof/dune": "(rule (target t.ml) (deps (source_tree ../../test)) (action (with-stdout-to t.ml (echo x))))\n"},
     RECORDS[1], "record file"),
    ("a subdir stanza at the root",
     {"dune": BASE_FILES["dune"] + "(subdir docs/verification (rule (target n.ml) (deps (glob_files *.md)) (action (with-stdout-to n.ml (cat %{deps})))))\n"},
     RECORDS[0], "record file"),
    ("a subdir stanza whose own rule reaches a record",
     {"docs/dune": "(subdir other (rule (target n.ml) (deps (glob_files ../verification/*.md)) (action (with-stdout-to n.ml (cat %{deps})))))\n"},
     RECORDS[0], "record file"),
    ("include_subdirs at the root", {"dune": BASE_FILES["dune"] + "(include_subdirs unqualified)\n"}, RECORDS[0], "record file"),
    ("a record name in dune-project", {"dune-project": "(lang dune 3.0)\n(package (name framework-db) (synopsis artifacts.json))\n"},
     RECORDS[1], "record file"),
    ("a %{read-strings:...} of a record in a flag field",
     {"lib/proof/dune": "(library (name proof) (library_flags (%{read-strings:../../test/pq_containers/artifacts.json})))\n"},
     RECORDS[1], None),
]
# Forms the real tree uses that Amendment 6 constrains, each still accepted.
ROUND4_MODELLED = [
    ("env-vars with a plain value no %{env:...} reads", "(env (_ (env-vars (OCAMLPARAM _))))\n(library (name l))\n"),
    ("a %{lib:...} file name", "(rule (target c.ml) (action (run t %{lib:framework-core:framework_core__Json_api.cmi})))\n"),
    ("%{read-strings:...} in a library flag field", "(library (name l) (library_flags (%{read-strings:generated_flags})))\n"),
    ("(:include ...) in foreign_stubs flags",
     "(library (name l) (foreign_stubs (language c) (names s) (flags (:standard (:include generated.sexp)))))\n"),
    ("a whole-tree read by an alias-only rule", "(rule (alias runtest) (deps (source_tree ..)) (action (run t ..)))\n"),
]


def round4(root):
    """Fix round 4 (Amendment 6): each construct is refused, and naming a record file is refused."""
    constructs_refused(root, ROUND4)
    round4_modelled()


def constructs_refused(root, cases):
    """Each (description, files, payload, word): commit A plants the files and the payload, commit B
    changes only the payload. The build refuses A (stage_source_unmodelled, its detail naming `word`),
    and preflight refuses the construct committed and uncommitted."""
    for description, files, payload, word in cases:
        repo, built, stage = built_stage(root, "round4")
        committed(repo, lambda r: (plant(r, files), write(payload, "let v = 1\n")(r)), "A")
        planted = git(repo, "rev-parse", "HEAD")
        error = raises(lambda: build_stage.stage_source_digest(repo, planted), Exception)
        at_a = None if error else manifest(revision=planted, source_digest=build_stage.stage_source_digest(repo, planted))
        committed(repo, write(payload, "let v = 2\n"), "B")
        later = outcome(at_a, repo) if at_a else None
        detail = getattr(error, "detail", "")
        check(isinstance(error, build_stage.StageBuildError) and reason(error) == "stage_source_unmodelled"
              and (word is None or word in detail),
              f"the build refuses {description} ({reason(error) or 'digest'}: {detail or 'not refused'}; "
              f"{'escape: after a payload-only commit the stage is ' + later if later else 'no stage'})")
        found = outcome(stage, repo)
        check(found == "stage_source_unmodelled", f"preflight refuses a committed {description} ({found})")
        repo, built, stage = built_stage(root, "round4-worktree")
        plant(repo, files)
        found = outcome(stage, repo)
        check(found == "stage_source_unmodelled", f"preflight refuses an uncommitted {description} ({found})")


def round4_modelled():
    entries = [("100644", "blob", "0" * 40, path) for path in ("lib/source.ml", "lib/dune", *RECORDS)]
    for description, text in ROUND4_MODELLED:
        error = raises(lambda: stage_manifest.bound_entries(entries, {"lib/dune": text}), Exception)
        check(error is None, f"the binder models {description} ({error!r})")
    bound = {e[3] for e in stage_manifest.bound_entries(entries, {"lib/dune": "(library (name l))\n"})}
    check(bound == {"lib/source.ml", "lib/dune"}, f"only the two record files are dropped ({sorted(bound)})")
    link = ("120000", "blob", "0" * 40, RECORDS[1])
    bound = {e[3] for e in stage_manifest.bound_entries(entries[:2] + [link], {}, links={RECORDS[1]: "../../lib/source.ml"})}
    check(RECORDS[1] in bound, "a link at a record path is bound, never dropped")


# Fix round 5: the round-4 review's escapes and minor findings. I-1: an empty glob
# prefix and a root variable alone resolved to nothing, so these covered a record
# unseen (the reviewer proved A and B, differing only in the record, had one
# digest). M-1: install `source_trees` and `dirs` naming the root. M-2: a
# producing stanza depending on an alias would run that alias's actions, which
# may read a record. M-3: an alias rule with `%{target}` or a mode.
RUNTEST = {"test/pq_containers/dune": "(rule (alias runtest) (deps artifacts.json) (action (run cat %{deps})))\n"}
ROUND5 = [
    ("I-1 a glob_files with an empty prefix beside artifacts.json",
     {"test/pq_containers/dune": "(rule (target all) (deps (glob_files *.json)) (action (with-stdout-to all (cat %{deps}))))\n"},
     RECORDS[1], "record file"),
    ("I-1 an install of (glob_files *.json) beside artifacts.json",
     {"test/pq_containers/dune": "(install (package framework-core) (section share) (files (glob_files *.json)))\n"},
     RECORDS[1], "record file"),
    ("I-1 a copy_files of *", {"test/pq_containers/dune": "(copy_files (files *))\n"}, RECORDS[1], "record file"),
    ("I-1 a brace glob with an empty prefix",
     {"test/pq_containers/dune": "(install (package framework-core) (section share) (files (glob_files {artifacts,x}.json)))\n"},
     RECORDS[1], "record file"),
    ("I-1 an install of (glob_files *.md) in docs/verification",
     {"docs/verification/dune": "(install (package framework-core) (section doc) (files (glob_files *.md)))\n"},
     RECORDS[0], "record file"),
    ("I-1 a source_tree of %{workspace_root}",
     {"lib/proof/dune": "(rule (target t.ml) (deps (source_tree %{workspace_root})) (action (with-stdout-to t.ml (echo x))))\n"},
     RECORDS[0], "record file"),
    ("I-1 a source_tree of %{project_root}/",
     {"lib/proof/dune": "(rule (target t.ml) (deps (source_tree %{project_root}/)) (action (with-stdout-to t.ml (echo x))))\n"},
     RECORDS[1], "record file"),
    ("I-1 a glob_files_rec of %{workspace_root}/**.json",
     {"lib/proof/dune": "(rule (target t.ml) (deps (glob_files_rec %{workspace_root}/**.json)) (action (with-stdout-to t.ml (echo x))))\n"},
     RECORDS[1], "record file"),
    ("I-1 an install of the source_trees %{workspace_root}",
     {"lib/proof/dune": "(install (package framework-core) (section share) (source_trees %{workspace_root}))\n"},
     RECORDS[0], "record file"),
    ("M-1 an install of the source_trees . at the root",
     {"dune": BASE_FILES["dune"] + "(install (package framework-core) (section share) (source_trees .))\n"},
     RECORDS[0], "record file"),
    ("M-1 an install of the source_trees ../.. from lib/proof",
     {"lib/proof/dune": "(install (package framework-core) (section share) (source_trees ../..))\n"}, RECORDS[1], "record file"),
    ("M-1 an install of the dirs . at the root",
     {"dune": BASE_FILES["dune"] + "(install (package framework-core) (section share) (dirs .))\n"}, RECORDS[0], "record file"),
    ("M-2 a producing rule depending on (alias_rec runtest)",
     {**RUNTEST, "dune": BASE_FILES["dune"] + "(rule (target x.ml) (deps (alias_rec runtest)) (action (with-stdout-to x.ml (echo x))))\n"},
     RECORDS[1], "alias_rec"),
    ("M-2 a producing rule depending on (alias test/pq_containers/runtest)",
     {**RUNTEST, "dune": BASE_FILES["dune"] + "(rule (target x.ml) (deps (alias test/pq_containers/runtest)) (action (with-stdout-to x.ml (echo x))))\n"},
     RECORDS[1], "(alias"),
    ("M-3 an alias rule writing %{target}",
     {"lib/proof/dune": "(rule (alias a) (deps ../../docs/verification/pq-postgres-private-docker.md) (action (run gen -o %{target})))\n"},
     RECORDS[0], "record file"),
    ("M-3 an alias rule with (mode promote)",
     {"lib/proof/dune": "(rule (alias a) (mode promote) (deps ../../test/pq_containers/artifacts.json) (action (run gen)))\n"},
     RECORDS[1], "record file"),
]
# Fix round 5, M-2 and M-3: binder-only checks. Each (description, dune text at lib/proof/dune, refused?).
ROUND5_UNITS = [
    ("an alias field of a producing rule", "(rule (targets x) (alias a) (action (with-stdout-to x (echo x))))\n", False),
    ("an alias field of copy_files", "(copy_files (alias a) (files ../src/*.ml))\n", False),
    ("an alias-only rule in a subdir stanza", "(subdir d (rule (alias runtest) (action (run t))))\n", False),
    ("an alias stanza depending on an alias", "(alias (name runtest) (deps (alias other)))\n", False),
    ("a producing rule in a subdir stanza depending on an alias",
     "(subdir d (rule (target x) (deps (alias y)) (action (with-stdout-to x (echo x)))))\n", True),
    ("a test stanza depending on an alias", "(test (name t) (deps (alias y)))\n", True),
    ("an executable with link_deps on an alias_rec", "(executable (name t) (link_deps (alias_rec y)))\n", True),
    # M-3: each atom of _PRODUCES and %{target} on its own makes an alias rule a producing one.
    ("an alias rule with only (mode standard)",
     "(rule (alias a) (mode standard) (deps ../../test/pq_containers/artifacts.json) (action (run gen)))\n", True),
    ("an alias rule with a (promote) field and no mode",
     "(rule (alias a) (promote) (deps ../../test/pq_containers/artifacts.json) (action (run gen)))\n", True),
    ("an alias rule with only %{targets}",
     "(rule (alias a) (deps ../../test/pq_containers/artifacts.json) (action (run gen %{targets})))\n", True),
    ("an alias rule with nothing producing",
     "(rule (alias a) (deps ../../test/pq_containers/artifacts.json) (action (run gen)))\n", False),
    # I-1: the shapes the round-4 binder resolved to nothing.
    ("a root variable followed by more than /", "(rule (target x) (action (with-stdout-to x (run ls %{workspace_root}x))))\n", True),
    ("an option holding a glob over a record's directory",
     "(rule (target x) (action (with-stdout-to x (run ls --file=../../test/pq_containers/*))))\n", True),
    ("the root as a run argument", "(rule (target x) (action (with-stdout-to x (run ls ../.. --root=../..))))\n", False),
    ("the root as a %{dep:...}", "(rule (target x) (action (with-stdout-to x (run cat %{dep:../..}))))\n", True),
    ("the root as a copy source", "(rule (target x) (action (copy ../.. x)))\n", True),
    ("an empty string as a dependency beside a record",
     None, True),
    ("a subdir stanza placed by a glob", "(subdir * (rule (target x) (action (with-stdout-to x (echo x)))))\n", True),
]


def round5(root):
    """Fix round 5: I-1, M-1, M-2 and M-3."""
    constructs_refused(root, ROUND5)
    paths = {*RECORDS, "lib/proof/x.txt"}
    for description, text, refused in ROUND5_UNITS:
        files = ({"lib/proof/dune": text} if text is not None
                 else {"test/pq_containers/dune": "(rule (target x) (deps \"\") (action (with-stdout-to x (echo x))))\n"})
        error = raises(lambda: stage_manifest.check_modelled(files, {}, paths), stage_manifest.StageError)
        check((error is not None) == refused and (error is None or reason(error) == "stage_source_unmodelled"),
              f"the binder {'refuses' if refused else 'models'} {description} ({error and error.detail})")
    # M-3: the digest header holds the format and the exclusion list.
    entries = [("100644", "blob", "0" * 40, "lib/source.ml")]
    first = stage_manifest._digest(entries)
    saved = stage_manifest.EXCLUDED, stage_manifest.DIGEST_FORMAT
    try:
        stage_manifest.EXCLUDED = saved[0] + ("docs/other.md",)
        other_list = stage_manifest._digest(entries)
        stage_manifest.EXCLUDED = (saved[0][1], saved[0][0])
        reordered = stage_manifest._digest(entries)
        stage_manifest.EXCLUDED, stage_manifest.DIGEST_FORMAT = saved[0], saved[1] + "x"
        other_format = stage_manifest._digest(entries)
    finally:
        stage_manifest.EXCLUDED, stage_manifest.DIGEST_FORMAT = saved
    check(len({first, other_list, reordered, other_format}) == 4 and stage_manifest._digest(entries) == first,
          "the source digest changes with the exclusion list, its order and the format line")


# --- fix round 6 (spec Amendment 7): records absent from the build tree, OCaml-syntax dune refused ------

# The round-5 review probe: dune 3.25 runs a dune file that starts with the
# tuareg marker as OCaml, while an s-expression reader sees one comment-hidden atom.
OCAML_PROBE = ("(* -*- tuareg -*- *)\nlet () = ignore 0; Jbuild_plugin.V1.send \"(rule (copy ../../test/pq_containers/"
               "artifacts.json x.txt)) (install (section share) (package framework-core) (files x.txt))\"\n")
ROUND6 = [
    ("the round-5 review's OCaml-syntax dune file (I-1)", {"lib/leak/dune": OCAML_PROBE}, "lib/leak/x.ml", "OCaml"),
    ("an OCaml-syntax dune file reading no record", {"lib/leak/dune": "(* -*- tuareg -*- *)\nlet () = ()\n"},
     "lib/leak/x.ml", "OCaml"),
]
ROUND6_UNITS = [
    ("the tuareg marker alone", "(* -*- tuareg -*- *)\n", True),
    ("the tuareg marker with no line end", "(* -*- tuareg -*- *)", True),
    ("the marker followed by s-expressions", "(* -*- tuareg -*- *)\n(library (name x))\n", True),
    ("a spaced marker (dune reads s-expressions, refused anyway)", "(*  -*- tuareg -*- *)\n(library (name x))\n", True),
    ("a marker on the second line", "(library (name x))\n(* -*- tuareg -*- *)\n", True),
    ("(* in a comment", "; (* hidden\n(library (name x))\n", True),
    ("(* in a string", "(rule (target o) (action (with-stdout-to o (echo \"(*\"))))\n", True),
    ("(* as a list head", "(* x)\n", True),
    ("a plain library", "(library (name x))\n", False),
    ("a star atom without (", "(rule (target o) (deps (glob_files *.ml)) (action (with-stdout-to o (echo x))))\n", False),
    ("( and * apart", "(rule (target o) (action (with-stdout-to o (echo \"( *\"))))\n", False),
]


def record_checks(tree, *calls):
    """Run build_stage.RECORD_CHECKS, then `calls` (shell lines, $1 = tree), under /bin/sh."""
    script = "set -eu\nfail() { echo \"stage: $*\" >&2; exit 1; }\n" + build_stage.RECORD_CHECKS + "\n".join(calls) + "\n"
    return subprocess.run(["/bin/sh", "-c", script, "sh", str(tree)], capture_output=True, text=True, timeout=60)


def record_tree(base, name):
    tree = base / name
    for path in (*RECORDS, "test/pq_containers/dune", "docs/verification/other.md", "docs/development.md"):
        (tree / path).parent.mkdir(parents=True, exist_ok=True)
        (tree / path).write_text(path + "\n")
    return tree


def round6(root):
    """Fix round 6, spec Amendment 7."""
    constructs_refused(root, ROUND6)
    paths = {*RECORDS, "lib/proof/x.txt"}
    for name in ("dune", "dune.inc", "dune-project", "dune-file", "dune-workspace"):
        for description, text, refused in ROUND6_UNITS:
            files = {f"lib/proof/{name}" if name not in ("dune-project", "dune-workspace") else name: text}
            error = raises(lambda: stage_manifest.check_modelled(files, {}, paths), stage_manifest.StageError)
            if refused or name == "dune":
                check((error is not None) == refused and (error is None or reason(error) == "stage_source_unmodelled"),
                      f"the binder {'refuses' if refused else 'models'} {description} in {name} "
                      f"({error and error.detail})")
    detail = getattr(raises(lambda: stage_manifest.check_modelled({"lib/leak/dune": OCAML_PROBE}, {}, paths),
                            stage_manifest.StageError), "detail", "")
    check("OCaml" in detail and "lib/leak/dune" in detail, f"the refusal names the OCaml-syntax file ({detail})")
    # The real tree: no dune-family file holds "(*" (none is OCaml syntax).
    source = source_root()
    holding = []
    count = 0
    for directory, dirs, files in os.walk(source):
        dirs[:] = sorted(d for d in dirs if not d.startswith((".", "_")) and not os.path.islink(os.path.join(directory, d)))
        for name in files:
            if stage_manifest._DUNE_FILE.fullmatch(name) and not os.path.islink(os.path.join(directory, name)):
                count += 1
                if b"(*" in Path(directory, name).read_bytes():
                    holding.append(os.path.relpath(os.path.join(directory, name), source))
    check(count > 100 and not holding, f"none of the {count} dune-family files of the source tree holds (* ({holding})")

    # The record absence check of the stage build, run under /bin/sh (fix round 7: nothing is removed;
    # the records are left out at extraction, see round7).
    base = root / "records"
    check(tuple(stage_manifest.EXCLUDED) == RECORDS, "the build leaves out exactly the two record files")
    check(not hasattr(build_stage, "remove_records") and "remove_records" not in build_stage.RECORD_CHECKS
          and "rm -f -- \"$1/$r\"" not in build_stage.RECORD_CHECKS,
          "fix round 7: the build removes no record file, since none is ever written")
    tree = record_tree(base, "both")
    for r in RECORDS:
        (tree / r).unlink()
    done = record_checks(tree, 'records_absent "$1"')
    check(done.returncode == 0, f"a tree without the record files passes the absence check ({done.stderr.strip()})")
    for index, record in enumerate(RECORDS):
        tree = record_tree(base, f"present-{index}")
        (tree / RECORDS[1 - index]).unlink()
        done = record_checks(tree, 'records_absent "$1"')
        check(done.returncode != 0 and record in done.stderr and (tree / record).exists(),
              f"a record file left in the build tree ({record}) fails the absence check ({done.stderr.strip()})")
        tree = record_tree(base, f"directory-{index}")
        (tree / RECORDS[1 - index]).unlink()
        (tree / record).unlink()
        (tree / record).mkdir()
        (tree / record / "inner").write_text("x\n")
        done = record_checks(tree, 'records_absent "$1"')
        check(done.returncode != 0 and (tree / record / "inner").exists() and record in done.stderr,
              f"a directory at {record} fails the absence check ({done.stderr.strip()})")
        for kind, target in (("link", "../../docs/development.md"), ("dangling link", "missing")):
            tree = record_tree(base, f"{kind.replace(' ', '-')}-{index}")
            (tree / RECORDS[1 - index]).unlink()
            (tree / record).unlink()
            os.symlink(target, tree / record)
            done = record_checks(tree, 'records_absent "$1"')
            check(done.returncode != 0 and (tree / record).is_symlink() and record in done.stderr,
                  f"a {kind} at {record} fails the absence check ({done.stderr.strip()})")
        # A linked ancestor (the record's own directory, an intermediate one or, M-1 of fix round 7, the
        # top-level docs/ or test/) is refused even when nothing at the record path resolves.
        for depth in range(1, record.count("/") + 1):
            parent = "/".join(record.split("/")[:depth])
            tree = record_tree(base, f"linked-parent-{index}-{depth}")
            for r in RECORDS:
                (tree / r).unlink()
            shutil.rmtree(tree / parent)
            (tree / "elsewhere").mkdir(exist_ok=True)
            os.symlink(os.path.relpath(tree / "elsewhere", (tree / parent).parent), tree / parent)
            done = record_checks(tree, 'records_absent "$1"')
            check(done.returncode != 0 and parent in done.stderr,
                  f"a linked record directory {parent}/ fails the absence check ({done.stderr.strip()})")
            tree = record_tree(base, f"file-parent-{index}-{depth}")
            for r in RECORDS:
                (tree / r).unlink()
            shutil.rmtree(tree / parent)
            (tree / parent).write_text("a file\n")
            done = record_checks(tree, 'records_absent "$1"')
            check(done.returncode != 0 and parent in done.stderr,
                  f"a file at the record directory {parent} fails the absence check ({done.stderr.strip()})")
    check(set(build_stage.RECORD_CHECKS.split("RECORD_PARENTS=\"", 1)[1].split("\"", 1)[0].split())
          == {"docs", "docs/verification", "test", "test/pq_containers"},
          "the record directories checked are every ancestor of both records, the top-level ones included")
    # The build script: absence verified right after the extraction, before dune runs and after the last build step.
    script = build_stage.BUILD_SCRIPT
    checks = [m.start() for m in re.finditer(r'records_absent "\$S/src"', script)]
    check(len(checks) >= 2 and any(script.find("dune printenv") > c > script.find("opam install") for c in checks)
          and script.find("check_driver_install.py") < checks[-1] < script.find('stage-manifest.json" <<PY'),
          "the absence is checked again before dune runs and after the last build step, before the manifest")
    check('"source_records_absent": ' + json.dumps(list(stage_manifest.EXCLUDED)) in script,
          "the stage manifest records the absent record files")
    import inspect
    body = inspect.getsource(build_stage.build)
    check('manifest["source_records_absent"]' in body and '"source_records_absent": list(stage_manifest.EXCLUDED)' in body,
          "build checks the absence in the manifest and records it")


# --- Fix round 7: no archive file and no record file in the build container ---------

FAKE_TAR = r"""#!/usr/bin/env python3
# A model of the GNU tar invocation extract_source makes: -xf - -C DIR --anchored --no-wildcards
# --exclude=PATH...; any other argument list fails. Excluded members (the name or a path below it)
# are never written. It reads the archive from standard input as a stream.
import os, sys, tarfile
args = sys.argv[1:]
if len(args) < 4 or args[:3] != ["-xf", "-", "-C"]:
    sys.exit("fake tar: unexpected arguments %r" % args)
target, rest = args[3], args[4:]
if rest[:2] != ["--anchored", "--no-wildcards"] or not all(a.startswith("--exclude=") for a in rest[2:]):
    sys.exit("fake tar: unexpected arguments %r" % args)
excluded = [a[len("--exclude="):] for a in rest[2:]]
log = os.environ.get("FAKE_TAR_LOG")
if log:
    open(log, "a").write(" ".join(excluded) + "\n")
# Fix round 8 failure models: FAKE_TAR_STOP=N writes N members, then exits 0 without reading on;
# FAKE_TAR_EXIT=S exits S after a whole extraction; FAKE_TAR_EXTRA=PATH also writes PATH.
stop = int(os.environ.get("FAKE_TAR_STOP", "-1"))
written = 0
try:
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as archive:
        for member in archive:
            if any(member.name == e or member.name.startswith(e + "/") for e in excluded):
                continue
            if written == stop:
                sys.exit(0)
            archive.extract(member, target, filter="tar")
            written += 1
except tarfile.TarError as error:
    sys.exit("fake tar: %s" % error)
if os.environ.get("FAKE_TAR_EXTRA"):
    open(os.path.join(target, os.environ["FAKE_TAR_EXTRA"]), "w").write("extra\n")
sys.exit(int(os.environ.get("FAKE_TAR_EXIT", "0")))
"""
FAKE_SHA256SUM = r"""#!/usr/bin/env python3
# sha256sum on standard input, or `-c --quiet [FILE]` on a sha256sum listing (FILE or standard input).
import hashlib, sys
args = sys.argv[1:]
if args[:2] == ["-c", "--quiet"] and len(args) <= 3:
    text = open(args[2]).read() if len(args) == 3 else sys.stdin.read()
    bad = 0
    for line in text.splitlines():
        digest, name = line.split("  ", 1)
        try:
            ok = hashlib.sha256(open(name, "rb").read()).hexdigest() == digest
        except OSError:
            ok = False
        if not ok:
            print(name + ": FAILED")
            bad = 1
    sys.exit(bad)
if args:
    sys.exit("fake sha256sum: unexpected arguments %r" % args)
print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest() + "  -")
"""
FAKE_UNAME = """#!/bin/sh
test "$1" = -m && echo aarch64
"""


def source_archive(files, links=None, executable=()):
    """A ustar archive (bytes) of {path: text} and {path: link target}, as git archive writes it; the files
    named in `executable` get mode 0755."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        directories = sorted({"/".join(p.split("/")[:i]) for p in [*files, *(links or {})] for i in range(1, p.count("/") + 1)})
        for directory in directories:
            info = tarfile.TarInfo(directory)
            info.type, info.mode = tarfile.DIRTYPE, 0o755
            archive.addfile(info)
        for path, text in sorted(files.items()):
            data = text.encode()
            info = tarfile.TarInfo(path)
            info.size, info.mode = len(data), 0o755 if path in executable else 0o644
            archive.addfile(info, io.BytesIO(data))
        for path, target in sorted((links or {}).items()):
            info = tarfile.TarInfo(path)
            info.type, info.linkname = tarfile.SYMTYPE, target
            archive.addfile(info)
    return buffer.getvalue()


def fake_tools(base):
    tools = base / "tools"
    tools.mkdir(parents=True, exist_ok=True)
    for name, text in (("tar", FAKE_TAR), ("sha256sum", FAKE_SHA256SUM), ("uname", FAKE_UNAME)):
        (tools / name).write_text(text.replace("/usr/bin/env python3", sys.executable + " -IB"))
        (tools / name).chmod(0o755)
    return tools


def expected_tree(archive):
    """The fix round 8 listing digest of `archive` minus the record members, computed here independently of
    build_stage: one NUL-terminated (path, kind, detail) triple per directory (d), file (f, or x when the owner
    may execute it, with its SHA-256) and link (l, with its target), sorted by path."""
    entries = []
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as members:
        for member in members:
            name = member.name.rstrip("/")
            if name in RECORDS or any(name.startswith(r + "/") for r in RECORDS):
                continue
            path = name.encode("utf-8", "surrogateescape")
            if member.isdir():
                entries.append((path, b"d", b""))
            elif member.issym():
                entries.append((path, b"l", member.linkname.encode("utf-8", "surrogateescape")))
            else:
                data = members.extractfile(member).read()
                entries.append((path, b"x" if member.mode & 0o100 else b"f", hashlib.sha256(data).hexdigest().encode()))
    listing = b"framework-stage-tree 1\n" + b"".join(b"\0".join(e) + b"\0" for e in sorted(entries))
    return hashlib.sha256(listing).hexdigest()


def extract(base, name, archive, digest, stdin=None, after="", tree_digest=None, stdin_path=None, env_extra=None):
    """Run build_stage.RECORD_CHECKS' extract_source on `archive` streamed into standard input (or read from
    the regular file `stdin_path`, which a process could rewind)."""
    tree, tmp = base / name / "src", base / name / "tmp"
    tree.mkdir(parents=True)
    tmp.mkdir()
    tools = fake_tools(base)
    script = ("set -eu\nfail() { echo \"stage: $*\" >&2; exit 1; }\n" + build_stage.RECORD_CHECKS
              + 'extract_source "$1" "$2" "$3"\n' + after)
    env = {"PATH": f"{tools}:{Path(sys.executable).parent}:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(tmp),
           "LC_ALL": "C", "FAKE_TAR_LOG": str(base / name / "tar.log"), **(env_extra or {})}
    argv = ["/bin/sh", "-c", script, "sh", str(tree), digest,
            expected_tree(archive) if tree_digest is None else tree_digest]
    if stdin_path is not None:
        with open(stdin_path, "rb") as handle:
            done = subprocess.run(argv, stdin=handle, capture_output=True, env=env, timeout=120)
    else:
        done = subprocess.run(argv, input=archive if stdin is None else stdin, capture_output=True, env=env, timeout=120)
    return done, tree, tmp


def scan(base, name, layout, digests=(), root=None):
    """Run no_record_copies on a fabricated root built from {path: bytes} (or a callable) under /bin/sh."""
    top = root or base / name
    if root is None:
        for path, data in layout.items():
            (top / path).parent.mkdir(parents=True, exist_ok=True)
            (top / path).write_bytes(data)
    script = ("set -eu\nfail() { echo \"stage: $*\" >&2; exit 1; }\n" + build_stage.RECORD_CHECKS
              + 'COPY_DIGESTS="' + " ".join(digests) + '"\nno_record_copies "$1"\n')
    return subprocess.run(["/bin/sh", "-c", script, "sh", str(top)], capture_output=True, text=True,
                          env={"PATH": f"{Path(sys.executable).parent}:/usr/bin:/bin", "LC_ALL": "C"}, timeout=300)


MOUNTINFO = """\
343 291 0:42 / / rw,relatime - overlay overlay rw,lowerdir=/var/lib/containerd/s/37/fs:/var/lib/containerd/s/33/fs,upperdir=/var/lib/containerd/s/1208/fs,workdir=/var/lib/containerd/s/1208/work,nouserxattr
349 343 0:64 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
350 343 0:65 / /dev rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
351 350 0:66 / /dev/pts rw,nosuid,noexec,relatime - devpts devpts rw,gid=5,mode=620,ptmxmode=666
352 343 0:67 / /sys ro,nosuid,nodev,noexec,relatime - sysfs sysfs ro
353 352 0:30 / /sys/fs/cgroup ro,nosuid,nodev,noexec,relatime - cgroup2 cgroup rw,nsdelegate,memory_recursiveprot
354 350 0:53 / /dev/mqueue rw,nosuid,nodev,noexec,relatime - mqueue mqueue rw
355 350 0:68 / /dev/shm rw,nosuid,nodev,noexec,relatime - tmpfs shm rw,size=65536k,inode64
356 343 253:17 /docker/volumes/fw-pq-inputs-x/_data /inputs ro,relatime master:134 - ext4 /dev/vdb1 rw
357 343 253:17 /docker/volumes/fw-pq-native-y/_data /opt/framework-pq ro,relatime master:134 - ext4 /dev/vdb1 rw
358 343 253:17 /docker/volumes/fw-pq-stage-z/_data /opt/framework-stage rw,relatime master:134 - ext4 /dev/vdb1 rw
359 343 253:17 /docker/containers/9157/resolv.conf /etc/resolv.conf rw,relatime - ext4 /dev/vdb1 rw
360 343 253:17 /docker/containers/9157/hostname /etc/hostname rw,relatime - ext4 /dev/vdb1 rw
361 343 253:17 /docker/containers/9157/hosts /etc/hosts rw,relatime - ext4 /dev/vdb1 rw
292 349 0:64 /bus /proc/bus ro,nosuid,nodev,noexec,relatime - proc proc rw
293 349 0:64 /fs /proc/fs ro,nosuid,nodev,noexec,relatime - proc proc rw
294 349 0:64 /irq /proc/irq ro,nosuid,nodev,noexec,relatime - proc proc rw
295 349 0:64 /sys /proc/sys ro,nosuid,nodev,noexec,relatime - proc proc rw
296 349 0:64 /sysrq-trigger /proc/sysrq-trigger ro,nosuid,nodev,noexec,relatime - proc proc rw
297 349 0:69 / /proc/acpi ro,relatime - tmpfs tmpfs ro,inode64
298 349 0:65 /null /proc/interrupts rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
299 349 0:65 /null /proc/kcore rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
300 349 0:65 /null /proc/keys rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
301 349 0:65 /null /proc/latency_stats rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
302 349 0:70 / /proc/scsi ro,relatime - tmpfs tmpfs ro,inode64
303 349 0:65 /null /proc/timer_list rw,nosuid - tmpfs tmpfs rw,size=65536k,mode=755,inode64
304 352 0:71 / /sys/firmware ro,relatime - tmpfs tmpfs ro,inode64
"""


def container_check(base, name, mountinfo, interfaces=("lo",)):
    where = base / name
    (where / "net").mkdir(parents=True)
    for interface in interfaces:
        (where / "net" / interface).mkdir()
    (where / "mountinfo").write_text(mountinfo)
    script = ("set -eu\nfail() { echo \"stage: $*\" >&2; exit 1; }\n" + build_stage.RECORD_CHECKS
              + 'build_container "$1" "$2"\n')
    return subprocess.run(["/bin/sh", "-c", script, "sh", str(where / "mountinfo"), str(where / "net")],
                          capture_output=True, text=True, timeout=60)


def round7(root, repo, built):
    """Fix round 7: from the moment any build step runs, no readable copy of record content exists in
    the build container. The archive is streamed into standard input, hashed on the stream and extracted
    without the record members; nothing is copied into /stage-inputs that holds a record."""
    import inspect
    base = root / "round7"
    base.mkdir()
    bound = {"dune-project": "(lang dune 3.0)\n", "lib/x.ml": "let x = 1\n", "docs/development.md": "dev\n",
             "docs/verification/other.md": "other\n", "test/pq_containers/dune": "; rules\n",
             "test/pq_containers/artifacts.json.bak": "near\n", "docs/verification/pq-postgres-private-docker.md.d/x": "near\n"}
    records = {RECORDS[0]: "RECORD-ZERO verification record\n", RECORDS[1]: '{"RECORD-ONE": 1}\n'}
    archive = source_archive({**bound, **records})
    digest = hashlib.sha256(archive).hexdigest()

    # extract_source: the stream is hashed and extracted with the record members left out.
    try:
        done, tree, tmp = extract(base, "good", archive, digest, after='echo "stdin=$(cat | wc -c)"\n')
        written = {p.relative_to(tree).as_posix(): p.read_text() for p in tree.rglob("*") if p.is_file()}
        check(done.returncode == 0 and written == bound,
              f"the streamed archive is extracted with exactly the bound files ({done.returncode}: "
              f"{done.stderr.decode(errors='replace').strip()[-200:]}; {sorted(set(written) ^ set(bound))})")
        check(not any((tree / r).exists() or (tree / r).is_symlink() for r in RECORDS)
              and not any(b"RECORD-" in p.read_bytes() for p in (base / "good").rglob("*") if p.is_file()),
              "no record byte is written anywhere by the extraction")
        check(list(tmp.iterdir()) == [], "the FIFO and the stream digest are removed after the extraction")
        check(b"stdin=0" in done.stdout or b"stdin=       0" in done.stdout or re.search(rb"stdin=\s*0\b", done.stdout),
              f"standard input is /dev/null after the extraction ({done.stdout[-80:]!r})")
        log = base / "good" / "tar.log"
        check(log.exists() and log.read_text().split() == list(RECORDS),
              "tar is told to leave out exactly the two record members")
        done, tree, _ = extract(base, "wrong-digest", archive, "0" * 64)
        check(done.returncode != 0 and b"not the pinned git archive" in done.stderr,
              f"a stream whose SHA-256 is not the checked archive's fails ({done.stderr.strip()[-160:]!r})")
        done, tree, _ = extract(base, "truncated", archive, digest, stdin=archive[:len(archive) // 2])
        check(done.returncode != 0, f"a truncated stream fails ({done.stderr.strip()[-160:]!r})")
        done, tree, _ = extract(base, "empty", archive, digest, stdin=b"")
        check(done.returncode != 0, "an empty stream fails")
        extra = source_archive({**bound, **records, "lib/y.ml": "let y = 2\n"})
        done, tree, _ = extract(base, "other-archive", extra, digest)
        check(done.returncode != 0 and b"not the pinned git archive" in done.stderr,
              "another archive streamed in place of the checked one fails")
        linked = source_archive({p: v for p, v in bound.items() if not p.startswith("docs/")}, {"docs": "lib"})
        done, tree, _ = extract(base, "linked-docs", linked, hashlib.sha256(linked).hexdigest())
        check(done.returncode != 0 and b"docs" in done.stderr, "an archive whose docs/ is a link fails the absence check")
        check("extract_source" in build_stage.RECORD_CHECKS and "exec < /dev/null" in build_stage.RECORD_CHECKS
              and 'tee "$fifo" | { tar -xf - -C "$1" --anchored --no-wildcards $RECORD_EXCLUDES; cat > /dev/null; }'
              in build_stage.RECORD_CHECKS and 'sha256sum < "$fifo"' in build_stage.RECORD_CHECKS,
              "extract_source tees standard input into sha256sum and tar, drains it and closes it")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    # record_digests (host): the record members' digests, and a record path that is not a regular file refused.
    try:
        check(build_stage.record_digests(archive) == [hashlib.sha256(records[r].encode()).hexdigest() for r in RECORDS],
              "the host hands the build the record files' digests, in EXCLUDED order")
        check(build_stage.record_digests(source_archive(bound)) == [], "a revision without record files has no record digests")
        for index, record in enumerate(RECORDS):
            error = raises(lambda: build_stage.record_digests(source_archive(bound, {record: "../x"})), build_stage.StageBuildError)
            check(reason(error) == "record_not_regular", f"a link at {record} is refused, not silently left out")
            error = raises(lambda: build_stage.record_digests(source_archive({**bound, record + "/inner": "x\n"})),
                           build_stage.StageBuildError)
            check(reason(error) == "record_not_regular", f"a directory at {record} (a gitlink) is refused")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    # stage_inputs (host): nothing copied into /stage-inputs is the archive or a record file.
    try:
        pins = opam_root(repo)
        toolchain = {}
        for name in build_stage.TOOLCHAIN:
            (base / name).write_bytes(name.encode())
            toolchain[name] = base / name
        files, streamed, streamed_sha, digests = build_stage.stage_inputs(repo, built, toolchain, pins)
        check(hashlib.sha256(streamed).hexdigest() == streamed_sha and len(streamed) > 1024,
              "stage_inputs returns the checked archive for streaming")
        check("source.tar" not in files and not any(data == streamed for data in files.values())
              and not any(hashlib.sha256(data).hexdigest() in {streamed_sha, *digests} for data in files.values()),
              "no file copied into /stage-inputs is the source archive or a record file")
        copied = build_stage.input_tar(files)
        members = tarfile.open(fileobj=io.BytesIO(copied))
        names = [m.name for m in members.getmembers()]
        check(not any(n.endswith("source.tar") for n in names) and not any(r in n for n in names for r in RECORDS),
              f"the copied input tar holds no archive and no record member ({[n for n in names if 'tar' in n]})")
        check(len(digests) == 2, "the fabricated revision's two record digests are passed to the build")
        source = inspect.getsource(build_stage.stage_inputs)
        check('"source.tar" in files' in source and "record_in_inputs" in source,
              "stage_inputs refuses a copied input that is the archive or a record file")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    finally:
        shutil.rmtree(repo / ".opam-root", ignore_errors=True)
    # build(): --interactive on create and start, the archive as the start's standard input, the record digests as $5.
    try:
        body = inspect.getsource(build_stage.build)
        check('"container", "create", "--pull=never", "--interactive"' in body
              and '"container", "start", "--attach", "--interactive", created' in body and "data=archive, binary=True" in body
              and 'data=input_tar(files)' in body and '" ".join(records)' in body,
              "build streams the archive into the build script's standard input and copies only the other inputs")
        check(body.count("data=archive") == 1 and "files[\"source.tar\"]" not in body,
              "the archive is sent once, only as the build's standard input")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    # no_record_copies: a fabricated root, scanned by the same Python as in the build.
    try:
        clean = {"stage-inputs/opam": b"\x7fELF", "stage-inputs/repo/default.tar.gz": b"\x1f\x8b gzip",
                 "opt/framework-stage/src/lib/x.ml": b"let x = 1\n", "usr/lib/x.so": b"lib"}
        record_digest = hashlib.sha256(records[RECORDS[1]].encode()).hexdigest()
        wanted = (digest, record_digest)
        done = scan(base, "scan-clean", clean, wanted)
        check(done.returncode == 0 and re.search(r"check no copy of the source archive or a record file in 4 files", done.stdout),
              f"a container without an archive or a record copy passes the scan ({done.stdout.strip()} {done.stderr.strip()[-200:]})")
        planted_tar = source_archive({"x/" + RECORDS[1]: "y\n"})
        plain_tar = source_archive({"lib/x.ml": "let x = 1\n"})
        cases = [
            ("the archive at /stage-inputs/source.tar", {"stage-inputs/source.tar": archive}),
            ("the archive at /stage-inputs/source.tar, empty", {"stage-inputs/source.tar": b""}),
            ("a copy of the archive elsewhere", {"tmp/a.bin": archive}),
            ("a copy of the archive in the extracted tree", {"opt/framework-stage/src/lib/a.dat": archive}),
            ("a copy of a record file in the build tree", {"opt/framework-stage/src/_stage/default/leak.txt": records[RECORDS[1]].encode()}),
            ("a copy of a record file in the image", {"usr/share/leak.json": records[RECORDS[1]].encode()}),
            ("an uncompressed tar in /stage-inputs", {"stage-inputs/download-cache/x": plain_tar}),
            ("a tar elsewhere holding a record member", {"var/cache/t.tar": planted_tar}),
            ("an unreadable tar elsewhere", {"var/cache/t.tar": b"\0" * 257 + b"ustar" + b"\xff" * 300}),
        ]
        for description, planted in cases:
            done = scan(base, "scan-" + re.sub(r"\W+", "-", description), {**clean, **planted}, wanted)
            check(done.returncode != 0 and "stage:" in done.stderr, f"the scan refuses {description} ({done.stderr.strip()[-160:]})")
        done = scan(base, "scan-plain-tar", {**clean, "var/cache/t.tar": plain_tar}, wanted)
        check(done.returncode == 0, f"a tar outside /stage-inputs without a record member passes ({done.stderr.strip()[-160:]})")
        done = scan(base, "scan-proc", {**clean, "proc/1/a": archive, "sys/a": archive}, wanted)
        check(done.returncode == 0, "the scan skips the root's /proc and /sys, whose mounts the container check pins")
        done = scan(base, "scan-nested-proc", {**clean, "opt/proc/a": archive}, wanted)
        check(done.returncode != 0, "only the root's /proc is skipped, not a nested proc directory")
        linkroot = base / "scan-link"
        for path, data in clean.items():
            (linkroot / path).parent.mkdir(parents=True, exist_ok=True)
            (linkroot / path).write_bytes(data)
        (base / "outside").mkdir()
        (base / "outside" / "a").write_bytes(archive)
        os.symlink(base / "outside", linkroot / "usr" / "linked")
        done = scan(base, "scan-link", {}, wanted, root=linkroot)
        check(done.returncode == 0, "the scan does not follow links (their targets are scanned where they lie)")
        script = build_stage.BUILD_SCRIPT
        check('COPY_DIGESTS="$archive $record_digests"' in script and "record_digests=${5:-}" in script,
              "the scan looks for the archive's and both record files' digests")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    # build_container: the mount table and the interfaces.
    try:
        done = container_check(base, "mounts-good", MOUNTINFO)
        check(done.returncode == 0, f"the build container's expected mounts pass ({done.stderr.strip()})")
        bad = [
            ("a bind mount of the home directory", MOUNTINFO + "15 1 0:9 /Users/me /Users/me rw - virtiofs mount0 rw\n"),
            ("an extra volume", MOUNTINFO + "15 1 254:1 /docker/volumes/x/_data /extra ro - ext4 /dev/vdb1 rw\n"),
            ("a writable inputs volume", MOUNTINFO.replace("/inputs ro,relatime", "/inputs rw,relatime")),
            ("a writable native volume", MOUNTINFO.replace("/opt/framework-pq ro,relatime", "/opt/framework-pq rw,relatime")),
            ("no native volume", "".join(l + "\n" for l in MOUNTINFO.splitlines() if "/opt/framework-pq " not in l)),
            ("no stage volume", "".join(l + "\n" for l in MOUNTINFO.splitlines() if "/opt/framework-stage " not in l)),
            ("a mount inside the stage", MOUNTINFO + "15 9 254:1 /x /opt/framework-stage/src ro - ext4 /dev/vdb1 rw\n"),
            ("a mount at /stage-inputs", MOUNTINFO + "15 1 254:1 /x /stage-inputs ro - ext4 /dev/vdb1 rw\n"),
        ]
        for description, text in bad:
            done = container_check(base, "mounts-" + re.sub(r"\W+", "-", description), text)
            check(done.returncode != 0, f"the build container check refuses {description} ({done.stderr.strip()})")
        done = container_check(base, "network", MOUNTINFO, ("eth0", "lo"))
        check(done.returncode != 0 and "network" in done.stderr, "a network interface other than lo is refused")
        check("--network" in build_stage.container_arguments()
              and build_stage.container_arguments()[build_stage.container_arguments().index("--network") + 1] == "none",
              "the build container has no network")

    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")
    # The build script's order: container, inputs, stream, scan, then the first build step; the scan again
    try:
        # before dune and after the last build step.
        at = {name: script.find(needle) for name, needle in (
            ("container", "build_container /proc/self/mountinfo /sys/class/net\n"),
            ("inputs", "sha256sum -c --quiet stage-inputs.sha256"), ("extract", 'extract_source "$S/src" "$archive" "$tree_digest"\n'),
            ("scan", "no_record_copies /\n"), ("configure", "./configure"), ("opam", "opam init"),
            ("printenv", "dune printenv"))}
        check(-1 not in at.values() and at["container"] < at["inputs"] < at["extract"] < at["scan"]
              < min(at["configure"], at["opam"], at["printenv"]),
              f"the stage build checks its container, then its inputs, extracts the stream and scans before any build step ({at})")
        scans = [m.start() for m in re.finditer(r"no_record_copies /\n", script)]
        check(len(scans) == 3 and script.find("opam install") < scans[1] < script.find("dune printenv")
              and script.find("check_driver_install.py") < scans[2] < script.find('stage-manifest.json" <<PY'),
              "the container is scanned again before dune first runs and after the last build step")
        check(script.replace(build_stage.RECORD_CHECKS, "").count("source.tar") == 0
              and build_stage.RECORD_CHECKS.count("stage-inputs/source.tar") == 2,
              "the build never names a source.tar except to check that none exists")
        check("tar -xf \"$I/source.tar\"" not in script and "test \"$(sha source.tar)\"" not in script,
              "the build no longer reads an archive file")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 7 part raised {type(error).__name__}: {error}")


# --- Fix round 8: behavioural pins for the secondary layers (review M-a, M-b, M-c) ----------

STDIN_PROBE = r"""python3 -I -B -c '
import os, sys
fd, null = os.fstat(0), os.stat("/dev/null")
same = (fd.st_dev, fd.st_ino, fd.st_rdev) == (null.st_dev, null.st_ino, null.st_rdev)
try:
    os.lseek(0, 0, os.SEEK_SET)
except OSError:
    pass
print("stdin-null=%s rewound=%d" % (same, len(os.read(0, 1 << 20))))'
"""


def build_prefix(base, name, archive, records, plant=None, mountinfo=None, after=""):
    """Run build_stage.BUILD_SCRIPT itself, unchanged up to its first container scan, on a fabricated root.

    Only the fixed container paths (/opt/framework-stage, /opt/framework-pq, /stage-inputs, /inputs, the
    mount table and the interface directory) are moved into the fabricated root, outside LINKAGE and
    RECORD_CHECKS; the argument handling, the container check, the input checks, the streamed extraction
    and the first scan run as written. The script stops after that scan and prints REACHED."""
    where = base / name
    fake = where / "root"
    stage_files = {"opam": b"\x7fELF opam", "packages": b"dune\n", "repo/default.tar.gz": b"\x1f\x8b snapshot"}
    for rel, data in stage_files.items():
        (fake / "stage-inputs" / rel).parent.mkdir(parents=True, exist_ok=True)
        (fake / "stage-inputs" / rel).write_bytes(data)
    (fake / "stage-inputs" / build_stage.INPUTS_MANIFEST).write_text(build_stage.inputs_manifest(stage_files))
    (fake / "inputs").mkdir(parents=True)
    pg = b"BZh postgresql"
    (fake / "inputs" / "postgresql-15.20.tar.bz2").write_bytes(pg)
    (fake / "inputs" / "inputs.sha256").write_text(hashlib.sha256(pg).hexdigest() + "  postgresql-15.20.tar.bz2\n")
    (fake / "opt/framework-pq/openssl-client/lib").mkdir(parents=True)
    for rel in ("framework-verified", "openssl-client/lib/libssl.a", "openssl-client/lib/libcrypto.a"):
        (fake / "opt/framework-pq" / rel).write_bytes(b"x")
    (fake / "opt/framework-stage").mkdir(parents=True)
    for rel, data in (plant or {}).items():
        (fake / rel).parent.mkdir(parents=True, exist_ok=True)
        (fake / rel).write_bytes(data)
    (where / "net" / "lo").mkdir(parents=True)
    (where / "mountinfo").write_text(MOUNTINFO if mountinfo is None else mountinfo)
    checks = build_stage.LINKAGE + build_stage.RECORD_CHECKS
    head, tail = build_stage.BUILD_SCRIPT.split(checks)
    first = "no_record_copies /\n"

    def relocate(text):
        text = text.replace("/proc/self/mountinfo", str(where / "mountinfo")).replace("/sys/class/net", str(where / "net"))
        for path in ("/opt/framework-stage", "/opt/framework-pq", "/stage-inputs"):
            text = text.replace(path, str(fake) + path)
        return re.sub(r"(?<![\w./-])/inputs(?=[/\s\"']|$)", str(fake) + "/inputs", text)
    tail = relocate(tail[:tail.index(first)]) + 'no_record_copies "$FAKE_ROOT"\necho REACHED\n' + after
    script = relocate(head) + checks + tail
    tools = fake_tools(base)
    env = {"PATH": f"{tools}:{Path(sys.executable).parent}:/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
           "FAKE_ROOT": str(fake)}
    argv = ["/bin/sh", "-c", script, "sh", "dev", REV, hashlib.sha256(archive).hexdigest(), "0" * 64,
            " ".join(records), expected_tree(archive)]
    return subprocess.run(argv, input=archive, capture_output=True, env=env, timeout=300)


def round8(root, repo, built):
    """Fix round 8: the scan, the inputs guard, the record digests handed to the scan, the container check, the
    standard input and the extraction are each pinned by behaviour, not by the script's text (review M-a); the
    container check allows only the engine's own mounts by path and filesystem type (M-b); and the extracted
    tree must be exactly the archive without the record members (M-c)."""
    base = root / "round8"
    base.mkdir()
    bound = {"dune-project": "(lang dune 3.0)\n", "lib/x.ml": "let x = 1\n", "lib/y.ml": "let y = 2\n",
             "docs/development.md": "dev\n", "docs/verification/other.md": "other\n", "test/pq_containers/dune": "; r\n",
             ".dotfile": "hidden\n", ".github/workflows/x.yml": "on: push\n"}
    records = {RECORDS[0]: "RECORD-ZERO verification record\n", RECORDS[1]: '{"RECORD-ONE": 1}\n'}
    bound["bin/run.sh"] = "#!/bin/sh\n"
    archive = source_archive({**bound, **records}, {"lib/z.ml": "x.ml"}, executable=("bin/run.sh",))
    digest = hashlib.sha256(archive).hexdigest()
    record_sha = [hashlib.sha256(records[r].encode()).hexdigest() for r in RECORDS]

    # M-a (m1) and M-c: the extraction fails unless tar succeeds and writes exactly the archive minus the records.
    try:
        done, tree, _ = extract(base, "x-good", archive, digest)
        check(done.returncode == 0, f"the whole tree, without the records, passes ({done.stderr.decode(errors='replace')[-200:]})")
        done, _, _ = extract(base, "x-tar-fails", archive, digest, env_extra={"FAKE_TAR_EXIT": "2"})
        check(done.returncode != 0, "a tar that writes the whole tree and then exits non-zero fails the extraction")
        done, _, _ = extract(base, "x-partial", archive, digest, env_extra={"FAKE_TAR_STOP": "3"})
        check(done.returncode != 0 and b"extracted tree" in done.stderr,
              f"a tar that writes part of the tree and exits 0 fails the extraction ({done.stderr[-160:]!r})")
        done, _, _ = extract(base, "x-extra", archive, digest, env_extra={"FAKE_TAR_EXTRA": "lib/planted.ml"})
        check(done.returncode != 0 and b"extracted tree" in done.stderr, "a tar that writes an extra file fails the extraction")
        done, _, _ = extract(base, "x-other-tree", archive, digest,
                             tree_digest=expected_tree(source_archive({**bound, "lib/x.ml": "let x = 2\n", **records})))
        check(done.returncode != 0 and b"extracted tree" in done.stderr,
              "a tree digest other than the archive's (a changed file) fails the extraction")
        done, _, _ = extract(base, "x-extra-dotfile", archive, digest, env_extra={"FAKE_TAR_EXTRA": ".planted"})
        check(done.returncode != 0 and b"extracted tree" in done.stderr,
              "a tar that writes an extra dotfile at the top of the tree fails the extraction")
        done, _, _ = extract(base, "x-other-dotfile", archive, digest,
                             tree_digest=expected_tree(source_archive({**bound, ".dotfile": "changed\n", **records},
                                                                      {"lib/z.ml": "x.ml"}, executable=("bin/run.sh",))))
        check(done.returncode != 0 and b"extracted tree" in done.stderr,
              "a tree digest whose dotfile differs from the archive's fails the extraction")
        relinked = source_archive({**bound, **records}, {"lib/z.ml": "y.ml"})
        done, _, _ = extract(base, "x-other-link", archive, digest, tree_digest=expected_tree(relinked))
        check(done.returncode != 0 and b"extracted tree" in done.stderr, "a link with another target fails the extraction")
        done, _, _ = extract(base, "x-no-tree", archive, digest, tree_digest="")
        check(done.returncode != 0, "an extraction without the expected tree digest fails")
        check(build_stage.extracted_tree_digest(archive) == expected_tree(archive),
              "the host computes the extracted tree's digest as the listing of the archive minus the record members")
        plain = source_archive({**bound, **records}, {"lib/z.ml": "x.ml"})
        check(build_stage.extracted_tree_digest(plain) != build_stage.extracted_tree_digest(archive),
              "the host's tree digest covers whether a file is executable")
        done, _, _ = extract(base, "x-exec-bit", archive, digest, tree_digest=expected_tree(plain))
        check(done.returncode != 0 and b"extracted tree" in done.stderr,
              "an extracted tree whose executable bits differ from the expected listing fails the extraction")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")

    # M-a (m2): after the extraction, standard input is /dev/null and the archive cannot be read again, even
    # when the engine hands the stream over as a regular file that a build step could rewind.
    try:
        held = base / "stdin.tar"
        held.write_bytes(archive)
        for label, kind in (("a pipe", {}), ("a regular file", {"stdin_path": held})):
            done, _, _ = extract(base, "x-stdin-" + label.replace(" ", "-"), archive, digest, after=STDIN_PROBE, **kind)
            check(done.returncode == 0 and b"stdin-null=True rewound=0" in done.stdout,
                  f"standard input given as {label} is /dev/null after the extraction ({done.stdout[-80:]!r} "
                  f"{done.stderr[-160:]!r})")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")

    # M-a (m3) and M-b: every directory of the root is scanned except /proc and /sys; /dev is scanned.
    try:
        clean = {"usr/lib/x.so": b"lib", "stage-inputs/opam": b"\x7fELF"}
        for top in ("bin", "boot", "dev", "dev/shm", "dev/mqueue", "etc", "home", "home/user", "lib", "media", "mnt",
                    "opt", "root", "run", "sbin", "srv", "tmp", "usr", "var", "inputs", "stage-inputs/x",
                    "opt/framework-pq", "opt/framework-stage", "lost+found", "unknown"):
            for label, data in (("archive", archive), ("record", records[RECORDS[0]].encode())):
                done = scan(base, f"s8-{top.replace('/', '-')}-{label}", {**clean, f"{top}/leak.bin": data},
                            (digest, *record_sha))
                check(done.returncode != 0 and "stage:" in done.stderr, f"the scan finds a copy of the {label} in /{top}")
        done = scan(base, "s8-clean", clean, (digest, *record_sha))
        check(done.returncode == 0, "a root without a copy passes")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")

    # M-a (m4): stage_inputs refuses a copied input that is the archive or a record file, by content.
    try:
        pins = opam_root(repo)
        toolchain = {}
        for name in build_stage.TOOLCHAIN:
            (base / ("tc-" + name)).write_bytes(name.encode())
            toolchain[name] = base / ("tc-" + name)
        _, real, real_sha, _ = build_stage.stage_inputs(repo, built, toolchain, pins)
        payloads = [("the source archive", real)] + [
            (f"the record file {r}", build_stage.git_show(repo, built, r, text=False)) for r in RECORDS]
        for slot in ("opam-2.6.1-arm64-linux", "ocaml-5.5.2.tar.gz"):
            for label, data in payloads:
                (base / ("tc-" + slot)).write_bytes(data)
                error = raises(lambda: build_stage.stage_inputs(repo, built, toolchain, pins), build_stage.StageBuildError)
                check(reason(error) == "record_in_inputs", f"a copied input ({slot}) holding {label} is refused")
            (base / ("tc-" + slot)).write_bytes(slot.encode())
        check(raises(lambda: build_stage.stage_inputs(repo, built, toolchain, pins), build_stage.StageBuildError) is None,
              "the inputs pass again once no copied input is the archive or a record file")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")
    finally:
        shutil.rmtree(repo / ".opam-root", ignore_errors=True)

    # M-a (m5) and the build's order: BUILD_SCRIPT itself runs to its first scan on a fabricated root, with the
    # record digests as $5; a record copy anywhere in the root fails it before any build step.
    try:
        done = build_prefix(base, "p-clean", archive, record_sha, after=STDIN_PROBE)
        check(done.returncode == 0 and b"REACHED" in done.stdout and b"stdin-null=True rewound=0" in done.stdout,
              f"the build script reaches its first scan on a clean root ({done.stdout[-300:]!r} {done.stderr[-300:]!r})")
        for label, plant in (("a record file in the image", {"usr/share/leak.json": records[RECORDS[1]].encode()}),
                             ("the other record file in /tmp", {"tmp/leak.md": records[RECORDS[0]].encode()}),
                             ("the archive in /var", {"var/a.bin": archive}),
                             ("a record file in /dev/shm", {"dev/shm/leak": records[RECORDS[0]].encode()})):
            done = build_prefix(base, "p-" + re.sub(r"\W+", "-", label), archive, record_sha, plant)
            check(done.returncode != 0 and b"REACHED" not in done.stdout and b"copy of the source archive" in done.stderr,
                  f"the build script's first scan finds {label} ({done.stderr[-200:]!r})")
        done = build_prefix(base, "p-mounts", archive, record_sha,
                            mountinfo=MOUNTINFO + "400 343 0:99 /Users/me /dev/home rw - virtiofs mount0 rw\n")
        check(done.returncode != 0 and b"REACHED" not in done.stdout, "the build script checks its mount table first")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")

    # M-a (m6) and M-b: only the engine's own mounts, by path and filesystem type.
    try:
        done = container_check(base, "m8-real", MOUNTINFO)
        check(done.returncode == 0, f"the mount table of the real build container passes ({done.stderr.strip()[-300:]})")
        line = "{} 343 {} {} {} {} - {} {} rw\n"
        bind = []
        for point in ("/tmp", "/root", "/home", "/home/user", "/etc", "/etc/passwd", "/usr", "/var", "/run", "/mnt",
                      "/srv", "/opt", "/stage-inputs", "/dev/home", "/dev/disk", "/sys/x", "/sys/kernel", "/proc/x",
                      "/proc/1", "/opt/framework-stage/src", "/inputs/x", "/x"):
            for fstype, device, source, src in (("virtiofs", "0:99", "mount0", "/Users/me"),
                                                ("ext4", "253:17", "/dev/vdb1", "/docker/volumes/x/_data"),
                                                ("tmpfs", "0:98", "tmpfs", "/"), ("proc", "0:64", "proc", "/")):
                bind.append((f"a {fstype} mount at {point}", MOUNTINFO + line.format(400, device, src, point, "ro", fstype, source)))
        engine_paths = [
            ("/dev/shm as a host share", "355 350 0:68 / /dev/shm", "355 350 0:99 /Users/me /dev/shm", "tmpfs shm", "virtiofs mount0"),
            ("/dev/shm as an ext4 bind", "355 350 0:68 / /dev/shm", "355 350 253:17 /docker/volumes/x/_data /dev/shm", "tmpfs shm", "ext4 /dev/vdb1"),
            ("/dev/shm with the /dev tmpfs source", "355 350 0:68 / /dev/shm", "355 350 0:68 / /dev/shm", "tmpfs shm", "tmpfs tmpfs"),
            ("/dev/shm from a subdirectory", "355 350 0:68 / /dev/shm", "355 350 0:68 /x /dev/shm", "", ""),
            ("/proc/kcore from another file of the /dev tmpfs", "299 349 0:65 /null /proc/kcore", "299 349 0:65 /zero /proc/kcore", "", ""),
            ("/proc/sys from another proc directory", "295 349 0:64 /sys /proc/sys", "295 349 0:64 /fs /proc/sys", "", ""),
            ("/proc/sys from the proc root", "295 349 0:64 /sys /proc/sys", "295 349 0:64 / /proc/sys", "", ""),
            ("/dev/pts as tmpfs", "351 350 0:66 / /dev/pts", "351 350 0:66 / /dev/pts", "devpts devpts", "tmpfs tmpfs"),
            ("/dev/mqueue as a host share", "354 350 0:53 / /dev/mqueue", "354 350 0:99 /Users /dev/mqueue", "mqueue mqueue", "virtiofs mount0"),
            ("/dev as a host share", "350 343 0:65 / /dev", "350 343 0:99 / /dev", "tmpfs tmpfs", "virtiofs mount0"),
            ("/sys/fs/cgroup as ext4", "353 352 0:30 / /sys/fs/cgroup", "353 352 253:17 /x /sys/fs/cgroup", "cgroup2 cgroup", "ext4 /dev/vdb1"),
            ("/sys as tmpfs", "352 343 0:67 / /sys", "352 343 0:67 / /sys", "sysfs sysfs", "tmpfs tmpfs"),
            ("/proc as tmpfs", "349 343 0:64 / /proc", "349 343 0:64 / /proc", "proc proc", "tmpfs tmpfs"),
            ("/proc/sys as tmpfs", "295 349 0:64 /sys /proc/sys", "295 349 0:69 / /proc/sys", "proc proc", "tmpfs tmpfs"),
            ("/proc/sys writable", "295 349 0:64 /sys /proc/sys ro,", "295 349 0:64 /sys /proc/sys rw,", "", ""),
            ("/proc/acpi writable", "297 349 0:69 / /proc/acpi ro,", "297 349 0:69 / /proc/acpi rw,", "", ""),
            ("/proc/sys from another proc", "295 349 0:64 /sys /proc/sys", "295 349 0:77 /sys /proc/sys", "proc proc", "proc proc"),
            ("/proc/kcore as a host file", "299 349 0:65 /null /proc/kcore", "299 349 0:99 /Users/me/f /proc/kcore", "tmpfs tmpfs", "virtiofs mount0"),
            ("/proc/kcore from another tmpfs", "299 349 0:65 /null /proc/kcore", "299 349 0:69 /null /proc/kcore", "tmpfs tmpfs", "tmpfs tmpfs"),
            ("/proc/acpi as a host share", "297 349 0:69 / /proc/acpi", "297 349 0:99 / /proc/acpi", "tmpfs tmpfs", "virtiofs mount0"),
            ("/sys/firmware as ext4", "304 352 0:71 / /sys/firmware", "304 352 253:17 /x /sys/firmware", "tmpfs tmpfs", "ext4 /dev/vdb1"),
            ("/etc/hosts as a host file", "361 343 253:17 /docker/containers/9157/hosts /etc/hosts",
             "361 343 0:99 /Users/me/hosts /etc/hosts", "ext4 /dev/vdb1", "virtiofs mount0"),
            ("/etc/hosts from another device", "361 343 253:17 /docker/containers/9157/hosts /etc/hosts",
             "361 343 253:18 /docker/containers/9157/hosts /etc/hosts", "ext4 /dev/vdb1", "ext4 /dev/vdb2"),
            ("/etc/resolv.conf from a volume", "359 343 253:17 /docker/containers/9157/resolv.conf",
             "359 343 253:17 /docker/volumes/x/_data/resolv.conf", "ext4 /dev/vdb1", "ext4 /dev/vdb1"),
            ("/inputs as a host share", "356 343 253:17 /docker/volumes/fw-pq-inputs-x/_data /inputs",
             "356 343 0:99 /Users/me /inputs", "ext4 /dev/vdb1", "virtiofs mount0"),
            ("/inputs as a bind of a host path", "356 343 253:17 /docker/volumes/fw-pq-inputs-x/_data /inputs",
             "356 343 253:17 /home/me /inputs", "ext4 /dev/vdb1", "ext4 /dev/vdb1"),
            ("/inputs from another device", "356 343 253:17 /docker/volumes/fw-pq-inputs-x/_data /inputs",
             "356 343 253:18 /docker/volumes/fw-pq-inputs-x/_data /inputs", "ext4 /dev/vdb1", "ext4 /dev/vdb2"),
            ("/opt/framework-stage on another device", "358 343 253:17 /docker/volumes/fw-pq-stage-z/_data /opt/framework-stage",
             "358 343 253:18 /docker/volumes/fw-pq-stage-z/_data /opt/framework-stage", "ext4 /dev/vdb1", "ext4 /dev/vdb2"),
            ("/opt/framework-stage read-only", "/opt/framework-stage rw,relatime", "/opt/framework-stage ro,relatime", "", ""),
            ("the root as a host share", "343 291 0:42 / / rw,relatime - overlay overlay", "343 291 0:99 / / rw,relatime - virtiofs mount0", "", ""),
        ]
        for description, old, new, old_type, new_type in engine_paths:
            text = MOUNTINFO
            assert text.count(old) == 1, old
            start = text.index(old)
            end = text.index("\n", start)
            row = text[start:end].replace(old, new, 1)
            if old_type:
                assert (" - " + old_type + " ") in row, (description, row)
                row = row.replace(" - " + old_type + " ", " - " + new_type + " ")
            bind.append((description, text[:start] + row + text[end:]))
        bind += [
            ("the volumes and /etc files on one host share", MOUNTINFO.replace(" 253:17 ", " 0:99 ")
             .replace(" - ext4 /dev/vdb1 ", " - virtiofs mount0 ")),
            ("the volumes and /etc files on one FUSE file system", MOUNTINFO.replace(" 253:17 ", " 0:99 ")
             .replace(" - ext4 /dev/vdb1 ", " - fuse.sshfs me@host ")),
            ("/inputs mounted twice", MOUNTINFO + "400 343 253:17 /docker/volumes/x/_data /inputs ro - ext4 /dev/vdb1 rw\n"),
            ("a mount with an escaped point", MOUNTINFO + "400 343 0:99 /x /dev/a\\040b ro - tmpfs tmpfs rw\n"),
            ("an unparsable line", MOUNTINFO + "400 343 0:99 /x /dev/x ro tmpfs tmpfs rw\n"),
            ("no /proc", "".join(l + "\n" for l in MOUNTINFO.splitlines() if " / /proc " not in l)),
        ]
        for description, text in bind:
            done = container_check(base, "m8-" + re.sub(r"\W+", "-", description), text)
            check(done.returncode != 0 and "stage:" in done.stderr, f"the container check refuses {description}")
    except Exception as error:  # a crash fails this part only, so every part reports
        check(False, f"round 8 part raised {type(error).__name__}: {error}")


def source_root():
    """The checkout these tests come from: the parent of _build when dune runs them, else two levels up."""
    parts = HERE.parts
    if "_build" in parts:
        return Path(*parts[:parts.index("_build")])
    return HERE.parents[1]


def real_tree():
    """Fix round 3, I-1: the repository's own dune-family files and links are all modelled (zero refusals)."""
    root = source_root()
    check((root / "dune-project").is_file(), f"the source tree is found at {root}")
    texts, links, paths = {}, {}, set()
    for directory, dirs, files in os.walk(root):
        linked = [d for d in dirs if os.path.islink(os.path.join(directory, d))]
        dirs[:] = sorted(d for d in dirs if d not in linked and not d.startswith((".", "_")))
        for name in sorted(files) + linked:
            full = os.path.join(directory, name)
            path = os.path.relpath(full, root)
            paths.add(path)
            if os.path.islink(full):
                links[path] = os.readlink(full)
            elif stage_manifest._DUNE_FILE.fullmatch(name):
                texts[path] = Path(full).read_bytes().decode("utf-8", "replace")
    error = raises(lambda: stage_manifest.check_modelled(texts, links, paths), stage_manifest.StageError)
    check(len(texts) > 100 and error is None,
          f"every one of the {len(texts)} dune-family files and {len(links)} links of the source tree is modelled "
          f"({error and error.detail})")
    inside = subprocess.run(["git", "-C", str(root), "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                            env=stage_manifest.git_env())
    if inside.returncode == 0 and Path(inside.stdout.strip()).resolve() == root.resolve():
        head = stage_manifest.head_revision(root)
        error = raises(lambda: stage_manifest.source_digest(root, head), stage_manifest.StageError)
        check(error is None, f"HEAD of the source checkout is modelled ({error and error.detail})")
        error = raises(lambda: stage_manifest.worktree_digest(root), stage_manifest.StageError)
        check(error is None, f"the working tree of the source checkout is modelled ({error and error.detail})")
    else:
        print(f"note the source tree at {root} is not a git checkout; its files were checked above")


# --- fix round 5: every dune field that takes a path, against every token shape --------------

# Each (field, a stanza with {t} for the token): every dune field that takes a
# file, glob, directory or tree. Dependencies (plain, file, glob_files,
# glob_files_rec, source_tree, named, alias, alias_rec, env_var, include), rule
# targets, locks and promotion, the actions that take a path (copy, copy#, cat,
# diff, with-stdin-from, %{dep:...}, run, system, bash, setenv, dynamic-run,
# write-file), install files, dirs and source_trees, copy_files and copy_files#,
# the directory stanzas, executable and library path fields, documentation,
# env binaries, test, cram and alias deps.
_RULE = "(rule (target o.txt) {f} (action (with-stdout-to o.txt (echo x))))"
FIELDS = [
    ("deps", _RULE.replace("{f}", "(deps {t})")),
    ("deps file", _RULE.replace("{f}", "(deps (file {t}))")),
    ("deps glob_files", _RULE.replace("{f}", "(deps (glob_files {t}))")),
    ("deps glob_files_rec", _RULE.replace("{f}", "(deps (glob_files_rec {t}))")),
    ("deps source_tree", _RULE.replace("{f}", "(deps (source_tree {t}))")),
    ("deps named", _RULE.replace("{f}", "(deps (:n {t}))")),
    ("deps alias", _RULE.replace("{f}", "(deps (alias {t}))")),
    ("deps alias_rec", _RULE.replace("{f}", "(deps (alias_rec {t}))")),
    ("deps env_var", _RULE.replace("{f}", "(deps (env_var {t}))")),
    ("deps include", _RULE.replace("{f}", "(deps (include {t}))")),
    ("rule target", "(rule (target {t}) (action (with-stdout-to %{target} (echo x))))"),
    ("rule locks", _RULE.replace("{f}", "(locks {t})")),
    ("rule promote into", _RULE.replace("{f}", "(mode (promote (into {t})))")),
    ("action copy", "(rule (target o.txt) (action (copy {t} o.txt)))"),
    ("action copy#", "(rule (target o.txt) (action (copy# {t} o.txt)))"),
    ("action cat", "(rule (target o.txt) (action (with-stdout-to o.txt (cat {t}))))"),
    ("action diff", "(rule (target o.txt) (action (progn (diff {t} {t}) (with-stdout-to o.txt (echo x)))))"),
    ("action with-stdin-from", "(rule (target o.txt) (action (with-stdin-from {t} (with-stdout-to o.txt (run cat)))))"),
    ("action %{dep:...}", "(rule (target o.txt) (action (with-stdout-to o.txt (run cat %{dep:{t}}))))"),
    ("action run program", "(rule (target o.txt) (action (with-stdout-to o.txt (run {t}))))"),
    ("action run argument", "(rule (target o.txt) (action (with-stdout-to o.txt (run ls {t}))))"),
    ("action run option", "(rule (target o.txt) (action (with-stdout-to o.txt (run ls --path={t}))))"),
    ("action system", '(rule (target o.txt) (action (with-stdout-to o.txt (system "ls {t}"))))'),
    ("action bash", '(rule (target o.txt) (action (with-stdout-to o.txt (bash "ls {t}"))))'),
    ("action setenv", "(rule (target o.txt) (action (setenv P {t} (with-stdout-to o.txt (run printenv P)))))"),
    ("action dynamic-run", "(rule (target o.txt) (action (progn (dynamic-run {t}) (with-stdout-to o.txt (echo x)))))"),
    ("action write-file", "(rule (target o.txt) (action (write-file o.txt {t})))"),
    ("install files", "(install (section share) (files {t}))"),
    ("install files as", "(install (section share) (files ({t} as x)))"),
    ("install glob_files", "(install (section share) (files (glob_files {t})))"),
    ("install glob_files_rec", "(install (section share) (files (glob_files_rec {t})))"),
    ("install dirs", "(install (section share) (dirs {t}))"),
    ("install source_trees", "(install (section share) (source_trees {t}))"),
    ("copy_files", "(copy_files {t})"),
    ("copy_files files", "(copy_files (files {t}))"),
    ("copy_files#", "(copy_files# {t})"),
    ("executable link_deps", "(executable (name m) (modules m) (link_deps {t}))"),
    ("executable preprocessor_deps", "(executable (name m) (modules m) (preprocessor_deps {t}))"),
    ("executable extra_objects", "(executable (name m) (modules m) (extra_objects {t}))"),
    ("executable foreign_archives", "(executable (name m) (modules m) (foreign_archives {t}))"),
    ("library foreign_stubs", "(library (name l) (modules) (foreign_stubs (language c) (names {t})))"),
    ("data_only_dirs", "(data_only_dirs {t})"),
    ("vendored_dirs", "(vendored_dirs {t})"),
    ("dirs", "(dirs {t})"),
    ("subdir", "(subdir {t} (rule (target o.txt) (deps (glob_files *)) (action (with-stdout-to o.txt (echo x)))))"),
    ("documentation mld_files", "(documentation (package framework-core) (mld_files {t}))"),
    ("env binaries", "(env (_ (binaries ({t} as tool))))"),
    ("test deps", "(test (name m) (modules m) (deps {t}))"),
    ("cram deps", "(cram (deps {t}))"),
    ("alias stanza deps", "(alias (name a) (deps {t}))"),
    ("alias-only rule deps", "(rule (alias a) (deps {t}) (action (run cat %{deps})))"),
]
# Each location (the directory of the dune file) and its token shapes: every one
# names a record file or a directory, glob or tree holding one, from there.
# `""` is an empty string atom. (A flat `*` at the root holds no record: see ANCESTOR_GLOBS.)
SHAPES = {
    "test/pq_containers": [
        "artifacts.json", "./artifacts.json", "ARTIFACTS.json", "artifacts", '""', ".", "./", "*", "*.json",
        "{artifacts,x}.json", "[a]rtifacts.json", "?rtifacts.json", "a*", "**", "**.json", "./*", "..", "../",
        "../pq_containers", "../pq_containers/*", "../..", "../../", "%{workspace_root}", "%{workspace_root}/",
        "%{project_root}", "%{project_root}/", "%{workspace_root}/test/pq_containers",
        "%{workspace_root}/test/pq_containers/*.json", "%{project_root}/test"],
    "docs/verification": [
        "pq-postgres-private-docker.md", "PQ-postgres-private-docker.MD", '""', ".", "*", "*.md", "p*",
        "{p,q}*.md", "**", "../verification/*", "..", "../..", "%{workspace_root}",
        "%{workspace_root}/docs/verification/*.md"],
    "lib/core": [
        "../..", "../../", "../../.", "%{workspace_root}", "%{workspace_root}/", "%{project_root}", "%{project_root}/",
        "../../test", "../../test/", "../../test/pq_containers", "../../test/pq_containers/",
        "../../test/pq_containers/*", "../../test/pq_containers/*.json", "../../test/pq_containers/a*",
        "../../test/pq_containers/{a,b}*", "../../test/pq_containers/[a-z]*", "%{workspace_root}/test/pq_containers/*",
        "%{workspace_root}/**.json", "%{workspace_root}/**", "../../**", "../../docs", "../../docs/verification",
        "../../docs/verification/*.md", "../../docs/verification/p*", "../../TEST/pq_containers/*",
        "../../Docs/Verification", "../../test/pq_containers/../pq_containers/*", "../../test/./pq_containers/*",
        "../../test//pq_containers/*", "../core/../../test/pq_containers/*"],
    "": [".", "./", '""', "**", "test", "test/", "test/pq_containers", "test/pq_containers/*",
         "%{workspace_root}", "%{workspace_root}/", "%{project_root}/docs/verification", "docs",
         "docs/verification/*", "Docs", "./docs/../test/pq_containers/*"],
}
# The shapes naming the root itself.
ROOT_SHAPES = {"../..", "../../", "../../.", "%{workspace_root}", "%{workspace_root}/", "%{project_root}",
               "%{project_root}/", ".", "./", '""'}
# Stanzas the stage build never builds (alias-only rules, alias and cram): they may name the records.
NOT_BUILT = {"cram deps", "alias stanza deps", "alias-only rule deps"}
# The root as a plain `run` argument after the program (alone or after an option's `=`) is handed to
# the program; dune copies nothing for it. A root variable after `=` is not modelled.
RUN_ARGUMENT = {"action run argument", "action run option"}
# Shapes that name a record only as a stem (`artifacts` + an extension) or a directory name: a
# subdir stanza places its stanzas in a directory of that name, which holds no record.
NOT_COVERING = {("subdir", "artifacts")}
# Flat globs over a directory above a record's directory: they hold a record only
# as a tree, so a tree field (the dependencies source_tree and glob_files_rec, the
# install fields glob_files_rec, source_trees and dirs, the dirs stanza) must refuse them, and the
# other fields may accept them (a subdir stanza placed by a glob, an include and an
# alias dependency are refused whatever the token).
ANCESTOR_GLOBS = {"test/pq_containers": ["../*"], "docs/verification": ["../*.md"],
                  "lib/core": ["../../*", "../../test/*.json", "../../docs/*"], "": ["*", "test/*", "docs/*.md"]}
TREE_FIELDS = {"deps glob_files_rec", "deps source_tree", "install glob_files_rec", "install dirs",
               "install source_trees", "dirs"}
ALWAYS_REFUSED = {"deps alias", "deps alias_rec", "deps include", "subdir"}
# Stanzas without a token, at each location above a record.
FIXED = [("include_subdirs", path, "(include_subdirs unqualified)") for path in ("", "test", "docs", "test/pq_containers")]
FIXED += [("dune-project package field", "", "(lang dune 3.20)\n(package (name framework-core) (synopsis {t}))".replace("{t}", t))
          for t in ("artifacts.json", "test/pq_containers", "docs")]


def field_rows():
    """(location, field, shape, dune file path, text, expected) for every field and shape."""
    for location, shapes in SHAPES.items():
        path = posixpath.join(location, "dune") if location else "dune"
        for field, template in FIELDS:
            for shape in shapes:
                if '"' in shape and ('"' in template or "%{dep:" in template):
                    continue
                root = shape in ROOT_SHAPES and (location == "" or shape not in (".", "./", '""'))
                accepted = (field in NOT_BUILT or (field in RUN_ARGUMENT and root
                                                   and not (field == "action run option" and "%{" in shape))
                            or (field, shape) in NOT_COVERING)
                yield location, field, shape, path, template.replace("{t}", shape) + "\n", accepted
    for location, shapes in ANCESTOR_GLOBS.items():
        path = posixpath.join(location, "dune") if location else "dune"
        for field, template in FIELDS:
            for shape in shapes:
                accepted = field in NOT_BUILT or (field not in TREE_FIELDS and field not in ALWAYS_REFUSED)
                yield location, field, shape, path, template.replace("{t}", shape) + "\n", accepted
    for field, location, text in FIXED:
        path = "dune-project" if field.startswith("dune-project") else posixpath.join(location, "dune") if location else "dune"
        yield location, field, "", path, text + "\n", False


def field_table():
    """Fix round 5: each field and shape that names or covers a record is refused, or accepted only
    as an alias-only stanza or the root handed to `run`; the same fields over another path are modelled."""
    paths = {*RECORDS, "lib/core/m.ml", "lib/proof/x.txt", "test/pq_containers/m.ml"}
    wrong = []
    rows = 0
    for location, field, shape, path, text, accepted in field_rows():
        rows += 1
        # Fix round 6: any "(*" is refused (OCaml-syntax dune files), e.g. a `*` glob opening a list.
        accepted = accepted and "(*" not in text
        error = raises(lambda: stage_manifest.check_modelled({path: text}, {}, paths), stage_manifest.StageError)
        if (error is None) != accepted or (error is not None and reason(error) != "stage_source_unmodelled"):
            wrong.append(f"{path} {field} {shape!r}: {'accepted' if error is None else error.detail}")
    check(rows > 2500 and not wrong, f"{rows} field and shape rows: each covering a record is refused "
          f"({len(wrong)} wrong: {wrong[:8]})")
    for field, template in FIELDS:
        if field in ("deps alias", "deps alias_rec", "deps include"):
            continue
        text = template.replace("{t}", "../proof/x.txt") + "\n"
        error = raises(lambda: stage_manifest.check_modelled({"lib/core/dune": text}, {}, paths), stage_manifest.StageError)
        check(error is None, f"{field} over another path is modelled ({error and error.detail})")


# --- fix round 2, M-1: the working tree, not the index's view of it ------------------------

def objects_listing(repo):
    return sorted(str(p.relative_to(repo / ".git/objects")) for p in (repo / ".git/objects").rglob("*"))


def skip_worktree(repo):
    git(repo, "update-index", "--skip-worktree", "lib/source.ml")
    (repo / "lib/source.ml").write_text("let source = \"hidden\"\n")


def assume_unchanged(repo):
    git(repo, "update-index", "--assume-unchanged", "lib/source.ml")
    (repo / "lib/source.ml").write_text("let source = \"hidden\"\n")


def info_exclude(repo, pattern, path, text="let hidden = 1\n"):
    (repo / ".git/info").mkdir(exist_ok=True)
    with open(repo / ".git/info/exclude", "a") as handle:
        handle.write(pattern + "\n")
    (repo / path).parent.mkdir(parents=True, exist_ok=True)
    (repo / path).write_text(text)


def ignore_stat(repo):
    git(repo, "config", "core.ignoreStat", "true")
    (repo / "lib/source.ml").write_text("let source = \"hidden\"\n")


def replaced_by_link(repo):
    (repo / "lib/source.ml").unlink()
    (repo / "lib/source.ml").symlink_to("../bin/source.ml")


def clean_filter(repo):
    """Fix round 3, M-b: a clean filter that turns the edited file back into HEAD's bytes."""
    git(repo, "config", "filter.hide.clean", "git show HEAD:lib/source.ml")
    git(repo, "config", "filter.hide.smudge", "cat")
    (repo / ".git/info").mkdir(exist_ok=True)
    (repo / ".git/info/attributes").write_text("lib/source.ml filter=hide\n")
    (repo / "lib/source.ml").write_text("let source = \"hidden by a clean filter\"\n")


def crlf_text(repo):
    """A text attribute: git add would store the CRLF file as HEAD's LF bytes."""
    (repo / ".git/info").mkdir(exist_ok=True)
    (repo / ".git/info/attributes").write_text("lib/source.ml text\n")
    (repo / "lib/source.ml").write_bytes(b"let source = \"lib\"\r\n")


def ident_attribute(repo):
    """An ident attribute: git add would collapse `$Id: ... $` back to `$Id$`."""
    (repo / ".git/info").mkdir(exist_ok=True)
    (repo / ".git/info/attributes").write_text("lib/ident.ml ident\n")
    (repo / "lib/ident.ml").write_text("(* $Id: changed in the working tree $ *)\n")


DIRTY = [
    ("a skip-worktree file changed under lib/", skip_worktree),
    ("an assume-unchanged file changed under lib/", assume_unchanged),
    ("core.ignoreStat with a changed file", ignore_stat),
    ("an untracked lib/ file ignored by .git/info/exclude", lambda r: info_exclude(r, "lib/new.ml", "lib/new.ml")),
    ("an untracked lib/ file hidden by an untracked lib/.gitignore",
     lambda r: (write("lib/.gitignore", "*\n")(r), write("lib/new.ml", "let x = 1\n")(r))),
    ("an ignored untracked dune install stanza in examples/",
     lambda r: info_exclude(r, "examples/evil/", "examples/evil/dune", INSTALL)),
    ("an ignored untracked top-level directory", lambda r: info_exclude(r, "/evil/", "evil/dune", INSTALL)),
    ("a changed root README", write("README.md", "edited\n")),
    ("a changed installed doc under docs/", write("docs/verification/guard.md", "edited\n")),
    ("an untracked dune-workspace", write("dune-workspace", "(lang dune 3.0)\n")),
    ("a deleted lib/ file", lambda r: (r / "lib/source.ml").unlink()),
    ("a lib/ file replaced by a symlink", replaced_by_link),
    ("a changed executable bit", lambda r: (r / "lib/source.ml").chmod(0o755)),
    ("an ignored untracked log under lib/ beside a tracked ignored log", write("lib/run.log", "log\n")),
    # Fix round 3, M-a: only directories starting with "." or "_" are skipped, never such files.
    ("an ignored untracked lib/core/_proof.ml", lambda r: info_exclude(r, "lib/core/_proof.ml", "lib/core/_proof.ml")),
    ("an ignored untracked lib/.proof.ml", lambda r: info_exclude(r, "lib/.proof.ml", "lib/.proof.ml")),
    # Fix round 3, M-b: files are hashed as raw bytes, never through filters or attributes.
    ("a lib/ change hidden by a clean filter", clean_filter),
    ("a lib/ file with CRLF line ends under a text attribute", crlf_text),
    ("a lib/ change hidden by an ident attribute", ident_attribute),
]
DIRTY += [
    ("an untracked document under docs/", write("docs/draft.md", "draft\n")),
    ("a changed docs/development.md", write("docs/development.md", "edited\n")),
    ("a changed .github/ workflow", write(".github/workflows/ci.yml", "on: [pull_request]\n")),
]
CLEAN = [
    ("a changed artifacts.json", write("test/pq_containers/artifacts.json", "{\"x\": 1}\n")),
    ("a changed verification record", write("docs/verification/pq-postgres-private-docker.md", "edited\n")),
    ("ignored build output under _build/", write("_build/default/lib/x.ml", "let x = 1\n")),
    ("ignored files in an underscore directory", lambda r: info_exclude(r, "_opam/", "_opam/lib/x.ml")),
    ("ignored files in a dot directory", lambda r: info_exclude(r, ".cache/", "lib/.cache/x.ml")),
]


def dirty(root):
    """Fix round 2, M-1: the dirty check builds the working tree in a temporary index and object store."""
    for description, change in DIRTY:
        repo, built, stage = built_stage(root, "dirty")
        change(repo)
        found = outcome(stage, repo)
        check(found == "stage_source_dirty", f"{description} refuses the stage as dirty ({found})")
    for description, change in CLEAN:
        repo, built, stage = built_stage(root, "clean")
        change(repo)
        found = outcome(stage, repo)
        check(found == "READY", f"{description} keeps the stage valid ({found})")
    for description, change in (("an untracked nested repository under lib/",
                                 lambda r: git(r, "init", "-q", str(r / "lib/nested"))),):
        repo, built, stage = built_stage(root, "unreadable")
        change(repo)
        found = outcome(stage, repo)
        check(found == "stage_revision_unknown", f"{description} is refused, never skipped ({found})")
    repo, built, stage = built_stage(root, "side-effects")
    (repo / "lib/new.ml").write_text("let x = 1\n")
    objects, index = objects_listing(repo), (repo / ".git/index").read_bytes()
    found = outcome(stage, repo)
    check(found == "stage_source_dirty" and objects_listing(repo) == objects
          and (repo / ".git/index").read_bytes() == index,
          f"the dirty check writes no object and leaves the index alone ({found})")
    saved = {key: os.environ.get(key) for key in ("GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_DIR")}
    os.environ.update({"GIT_INDEX_FILE": str(root / "foreign-index"), "GIT_OBJECT_DIRECTORY": str(root / "foreign"),
                       "GIT_DIR": str(root / "foreign.git")})
    try:
        (repo / "lib/new.ml").unlink()
        found = outcome(stage, repo)
        check(found == "READY", f"the dirty check ignores an inherited GIT_INDEX_FILE or GIT_DIR ({found})")
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


# --- fix round 2, I-1: the streamed archive is the tree ---------------------------------------

def archive_tree(root):
    """The streamed `git archive` must hold exactly the revision's tree (no export-ignore or export-subst)."""
    check_archive = getattr(build_stage, "check_archive", None)
    repo, built = checkout(root / "archive", {"lib/run.sh": "#!/bin/sh\n"}, "plain")
    (repo / "lib/run.sh").chmod(0o755)
    symlink(repo, "lib/alias.ml", "source.ml")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "exec and link")
    built = git(repo, "rev-parse", "HEAD")
    archive = build_stage.git_archive(repo, built)
    error = raises(lambda: check_archive(repo, built, archive), Exception)
    check(check_archive is not None and error is None, f"the archive of a plain revision matches its tree ({error!r})")
    cases = [
        ("an export-ignore attribute", {".gitattributes": "lib/** export-ignore\n"}, None),
        ("an export-subst attribute", {".gitattributes": "lib/subst.ml export-subst\n",
                                       "lib/subst.ml": "let v = \"$Format:%H$\"\n"}, None),
        ("an export-ignore in .git/info/attributes", {}, "lib/source.ml export-ignore\n"),
    ]
    for description, files, info in cases:
        repo, built = checkout(root / "archive", files, "attributes")
        if info:
            (repo / ".git/info").mkdir(exist_ok=True)
            (repo / ".git/info/attributes").write_text(info)
        archive = build_stage.git_archive(repo, built)
        error = raises(lambda: check_archive(repo, built, archive), Exception)
        check(reason(error) == "archive_not_tree", f"the build refuses an archive changed by {description} ({error!r})")
    # Fix round 3, M-b: an attribute with which git converts bytes is refused whether or not it changed them.
    converting = [
        ("a filter attribute in .git/info/attributes", {}, "lib/source.ml filter=hide\n",
         {"filter.hide.smudge": "cat", "filter.hide.clean": "cat"}),
        ("a text eol=crlf attribute", {}, "lib/source.ml text eol=crlf\n", {}),
        ("an ident attribute", {}, "lib/ident.ml ident\n", {}),
        ("a -text attribute in the tree", {".gitattributes": "*.ml -text\n"}, None, {}),
        ("a working-tree-encoding attribute", {}, "lib/source.ml working-tree-encoding=ISO-8859-1\n", {}),
        ("a crlf attribute", {}, "lib/source.ml crlf\n", {}),
        ("an eol attribute", {}, "lib/source.ml eol=lf\n", {}),
    ]
    for description, files, info, config in converting:
        repo, built = checkout(root / "archive", files, "converting")
        for key, value in config.items():
            git(repo, "config", key, value)
        if info:
            (repo / ".git/info").mkdir(exist_ok=True)
            (repo / ".git/info/attributes").write_text(info)
        archive = build_stage.git_archive(repo, built)
        error = raises(lambda: check_archive(repo, built, archive), Exception)
        check(reason(error) == "archive_not_tree", f"the build refuses {description} ({error!r})")
    repo, built = checkout(root / "archive", {".gitattributes": "/config/**/*.patch whitespace=-blank-at-eol\n"}, "whitespace")
    error = raises(lambda: check_archive(repo, built, build_stage.git_archive(repo, built)), Exception)
    check(error is None, f"a whitespace attribute, which converts nothing, is accepted ({error!r})")
    repo, built = checkout(root / "archive", {".gitattributes": "lib/** export-ignore\n"}, "inputs")
    error = raises(lambda: build_stage.stage_inputs(repo, built, {}, {}), Exception)
    check(reason(error) == "archive_not_tree",
          f"stage_inputs refuses an archive that is not the tree before reading any other input ({error!r})")
    repo, built = checkout(root / "archive", {}, "tampered")
    archive = bytearray(build_stage.git_archive(repo, built))
    at = archive.find(b"let source")
    archive[at:at + 3] = b"LET"
    error = raises(lambda: check_archive(repo, built, bytes(archive)), Exception)
    check(reason(error) == "archive_not_tree", f"the build refuses an archive whose bytes differ ({error!r})")


def scrubbed_git(root):
    """Fix round 1, M8: an inherited GIT_DIR or GIT_WORK_TREE never redirects the build's git calls."""
    repo, built = checkout(root / "scrub")
    saved = {key: os.environ.get(key) for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
    os.environ.update({"GIT_DIR": str(root / "elsewhere.git"), "GIT_WORK_TREE": str(root),
                       "GIT_INDEX_FILE": str(root / "index")})
    try:
        check(raises(lambda: build_stage.commit_revision(repo, built), build_stage.StageBuildError) is None,
              "commit_revision ignores an inherited GIT_DIR")
        archive = raises(lambda: build_stage.git_archive(repo, built), Exception)
        names = []
        if archive is None:
            names = tarfile.open(fileobj=io.BytesIO(build_stage.git_archive(repo, built))).getnames()
        check("lib/source.ml" in names, "git_archive archives the named checkout despite an inherited GIT_DIR")
        shown = raises(lambda: build_stage.git_show(repo, built, "docs/guide.md"), Exception)
        check(shown is None and build_stage.git_show(repo, built, "docs/guide.md") == "guide\n",
              "git_show reads the named checkout despite an inherited GIT_DIR")
        check(stage_manifest.head_revision(repo) == built, "head_revision ignores an inherited GIT_DIR")
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


class StageEngine:
    def __init__(self, text, fail_artifact=False, labels=None):
        self.text, self.fail_artifact, self.calls, self.residuals = text, fail_artifact, [], ()
        self.labels = labels or {}

    def artifact(self, image_id, name, volume, manifest_name, sha256, sealed=False):
        self.calls.append(("artifact", name, volume, sealed))
        if self.fail_artifact:
            raise engine_module.Refused(f"artifact_digest_mismatch:{name}")

    def run(self, *argv, check=True, timeout=45, data=None, binary=False):
        argv = tuple(map(str, argv))
        self.calls.append(argv)
        text = self.text

        class Result:
            returncode, stdout, stderr = 0, text, ""
        if argv[:2] == ("volume", "inspect"):
            Result.stdout = json.dumps([{"Name": argv[2], "Labels": self.labels.get(argv[2], {})}])
            return Result()
        assert "--pull" in argv and "none" in argv and "--read-only" in argv and "ALL" in argv, argv
        assert all(",readonly" in a for a in argv if a.startswith("type=volume")), argv
        return Result()


def preflight_stage(repo, built, digest):
    pin = {"name": "stage-dev", "kind": "stage", "volume": stage_manifest.volume_name(built, "dev"),
           "manifest": engine_module.TREE_MANIFEST, "sha256": "88" * 32, "sealed": True,
           "revision": built, "profile": "dev", "source_digest": digest, "archive_sha256": "33" * 32,
           "source_exclusions": list(stage_manifest.EXCLUDED),
           "source_records_absent": list(stage_manifest.EXCLUDED),
           "digests": {name: "55" * 32 for name in stage_manifest.DIGESTS}}
    good = json.dumps(manifest(revision=built, source_digest=digest))
    fake = StageEngine(good)
    stage_manifest.check_stage(fake, IMAGE, pin, repo)
    check(fake.calls[0] == ("artifact", "stage-dev", pin["volume"], True),
          "a stage is checked as a sealed volume before its manifest is read")
    fake = StageEngine(good, fail_artifact=True)
    error = raises(lambda: stage_manifest.check_stage(fake, IMAGE, pin, repo), engine_module.Refused)
    check(error is not None and len(fake.calls) == 1,
          "an unsealed or changed stage is refused before its manifest is trusted")
    fake = StageEngine(good)
    check(preflight.check_artifacts(fake, IMAGE, [pin], root=repo) is None, "preflight accepts a current stage")
    other = json.dumps(manifest(revision=built, source_digest="77" * 32))
    other_pin = {**pin, "source_digest": "77" * 32}
    fake = StageEngine(other)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [other_pin], root=repo), engine_module.Refused)
    check(reason(error) == "stage_revision_mismatch:stage-dev",
          f"preflight refuses a stage built from other sources ({reason(error)})")
    fake = StageEngine(good)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [pin], root=repo.parent / "none"),
                   engine_module.Refused)
    check(reason(error) == "stage_revision_unknown:stage-dev", "preflight refuses a stage when HEAD cannot be read")
    fake = StageEngine(json.dumps(manifest(revision=built, source_digest=digest, archive_sha256="66" * 32)))
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [pin], root=repo), engine_module.Refused)
    check(reason(error) == "artifact_digest_mismatch:stage-dev",
          "preflight refuses a stage whose manifest differs from its pin")
    (repo / "lib" / "dirty.ml").write_text("let x = 1\n")
    fake = StageEngine(good)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [pin], root=repo), engine_module.Refused)
    check(reason(error) == "stage_source_dirty:stage-dev", "preflight refuses a stage over a dirty lib/")
    (repo / "lib" / "dirty.ml").unlink()
    (repo / "lib" / "dune").write_text("(include rules.sexp)\n")
    fake = StageEngine(good)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [pin], root=repo), engine_module.Refused)
    check(reason(error) == "stage_source_unmodelled:stage-dev",
          f"preflight refuses a stage over a working tree it does not model ({reason(error)})")
    (repo / "lib" / "dune").unlink()
    check({"stage_revision_mismatch", "stage_revision_unknown", "stage_source_dirty"} <= set(engine_module.FAIL_CODES),
          "the stage source failures are closed failure codes")
    # Fix round 1, I2 (b): the caller cannot opt out of the stage check by leaving out "kind".
    bare = {key: value for key, value in other_pin.items() if key != "kind"}
    fake = StageEngine(other)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [bare], root=repo), engine_module.Refused)
    check(reason(error) == "stage_revision_mismatch:stage-dev",
          f"a fw-pq-stage- volume gets the stage check without \"kind\" ({reason(error)})")
    renamed = {**bare, "volume": "renamed-volume"}
    fake = StageEngine(other, labels={"renamed-volume": {stage_manifest.ARTIFACT_LABEL[0]: "stage"}})
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [renamed], root=repo), engine_module.Refused)
    check(reason(error) == "stage_revision_mismatch:stage-dev",
          f"a volume labelled artifact=stage gets the stage check under any name ({reason(error)})")
    named = {**other_pin, "volume": "renamed-volume"}
    fake = StageEngine(other)
    error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [named], root=repo), engine_module.Refused)
    check(reason(error) == "stage_revision_mismatch:stage-dev",
          f"\"kind\": \"stage\" adds the stage check to an unlabelled volume ({reason(error)})")
    for kind in ("native", "plain", None):
        disguised = {**bare, "kind": kind} if kind else bare
        fake = StageEngine(other)
        error = raises(lambda: preflight.check_artifacts(fake, IMAGE, [disguised], root=repo), engine_module.Refused)
        check(reason(error) == "stage_revision_mismatch:stage-dev", f"\"kind\": {kind!r} cannot disable the stage check")
    plain = {"name": "native", "volume": "fw-pq-native-x", "manifest": engine_module.TREE_MANIFEST,
             "sha256": "88" * 32, "sealed": True}
    fake = StageEngine(good, labels={"fw-pq-native-x": {stage_manifest.ARTIFACT_LABEL[0]: "native"}})
    check(preflight.check_artifacts(fake, IMAGE, [plain], root=repo) is None
          and ("artifact", "native", "fw-pq-native-x", True) in fake.calls
          and not any(call[:1] == ("run",) for call in fake.calls),
          "a native volume is checked as a sealed artifact and no stage manifest is read")


# --- the build driver -------------------------------------------------------------

def opam_root(root):
    """A fabricated checkout .opam-root with a snapshot, cached files and an opam-style link. Returns pins."""
    opam = root / ".opam-root"
    shutil.rmtree(opam, ignore_errors=True)
    (opam / "repo").mkdir(parents=True)
    (opam / "repo" / "default.tar.gz").write_bytes(b"snapshot")
    cache = opam / "download-cache"
    (cache / "sha256" / "aa").mkdir(parents=True)
    (cache / "md5" / "bb").mkdir(parents=True)
    (cache / "sha256" / "aa" / "aa11").write_bytes(b"archive")
    (cache / "md5" / "bb" / "bb22").symlink_to("../../sha256/aa/aa11")
    listing = build_stage.cache_listing({"sha256/aa/aa11": b"archive"}, {"md5/bb/bb22": "../../sha256/aa/aa11"})
    return {"opam_repository": {"path": ".opam-root/repo/default.tar.gz",
                                "sha256": hashlib.sha256(b"snapshot").hexdigest()},
            "download_cache": {"path": ".opam-root/download-cache",
                               "listing_sha256": hashlib.sha256(listing.encode()).hexdigest()}}


def pinned_opam_inputs(root, repo, built):
    """Fix round 1, I3: the snapshot and the download cache are checked against artifacts.json before streaming."""
    pins = opam_root(root)
    snapshot, cache = build_stage.opam_inputs(root, pins)
    check(snapshot == b"snapshot" and cache == {"sha256/aa/aa11": b"archive"},
          "pinned opam inputs are read once; opam's links are listed, never streamed")
    cases = [
        ("a changed snapshot", lambda: (root / ".opam-root/repo/default.tar.gz").write_bytes(b"other"),
         "opam_snapshot_mismatch"),
        ("a changed cached file", lambda: (root / ".opam-root/download-cache/sha256/aa/aa11").write_bytes(b"x"),
         "download_cache_mismatch"),
        ("an added cached file", lambda: (root / ".opam-root/download-cache/sha256/aa/aa12").write_bytes(b"x"),
         "download_cache_mismatch"),
        ("a retargeted link", lambda: ((root / ".opam-root/download-cache/md5/bb/bb22").unlink(),
                                       (root / ".opam-root/download-cache/md5/bb/bb22").symlink_to("/etc/passwd")),
         "download_cache_mismatch"),
        ("a removed cached file", lambda: (root / ".opam-root/download-cache/sha256/aa/aa11").unlink(),
         "download_cache_mismatch"),
        ("a fifo in the cache", lambda: os.mkfifo(root / ".opam-root/download-cache/sha256/aa/fifo"),
         "download_cache_mismatch"),
    ]
    for description, change, expected in cases:
        pins = opam_root(root)
        change()
        error = raises(lambda: build_stage.opam_inputs(root, pins), build_stage.StageBuildError)
        check(reason(error) == expected, f"opam inputs refuse {description} ({reason(error)})")
    pins = opam_root(root)
    (root / ".opam-root/repo/default.tar.gz").write_bytes(b"other")
    shutil.copytree(root / ".opam-root", repo / ".opam-root", symlinks=True, dirs_exist_ok=True)
    error = raises(lambda: build_stage.stage_inputs(repo, built, {}, pins), build_stage.StageBuildError)
    check(reason(error) == "opam_snapshot_mismatch", "stage_inputs refuses before streaming a changed snapshot")
    shutil.rmtree(repo / ".opam-root")
    artifacts = json.loads((HERE / "artifacts.json").read_text())["stage_inputs"]
    check(artifacts["opam_repository"]["path"] == ".opam-root/repo/default.tar.gz"
          and len(artifacts["opam_repository"]["sha256"]) == 64
          and artifacts["download_cache"]["path"] == ".opam-root/download-cache"
          and len(artifacts["download_cache"]["listing_sha256"]) == 64,
          "artifacts.json pins the opam-repository snapshot and the download cache listing")
    stages = json.loads((HERE / "artifacts.json").read_text()).get("stages", {})
    for profile, record in stages.items():
        check(record["profile"] == profile and record["volume"] == stage_manifest.volume_name(record["revision"], profile)
              and len(record["source_digest"]) == 64 and record["sealed"] is True
              and record["container"] == build_stage.container_arguments(),
              f"the recorded {profile} stage pin names its volume, source digest, seal and container arguments")


FAKE_GPG = """#!/bin/sh
for a in "$@"; do
  case "$a" in
    --import) exit 0 ;;
    --verify) cat "@DIR@/status"; exit 0 ;;
    --list-keys) cat "@DIR@/colons"; exit 0 ;;
  esac
done
exit 2
"""
FAKE_GPGCONF = """#!/bin/sh
echo "$@" >> "@DIR@/gpgconf.log"
"""


def colons(expiry=KEY_EXPIRY, fingerprint=FINGERPRINT):
    return (f"pub:-:4096:1:ED4CF1CA67CBAA92:1598011724:{expiry}::-:::scSC::::::23::0:\n"
            f"fpr:::::::::{fingerprint}:\n"
            "sub:e:4096:1:3C33809E7E2CA45D:1598011724:1721127535:::::e::::::23:\n"
            "fpr:::::::::F68C586276DF0EDE181B3B073C33809E7E2CA45D:\n")


def status(kind="GOODSIG", created=SIGNED, signer=FINGERPRINT, primary=FINGERPRINT, extra=""):
    return ("[GNUPG:] NEWSIG\n"
            f"[GNUPG:] {kind} ED4CF1CA67CBAA92 opam dev team <opam@ocaml.org>\n"
            f"[GNUPG:] VALIDSIG {signer} 2026-10-07 {created} 0 4 0 1 8 00 {primary}\n" + extra)


def signatures(root):
    """Fix round 1, M5: the opam key expires 2027-02-04; EXPKEYSIG only for a signature made before that."""
    verdict = build_stage.signature_verdict
    check(raises(lambda: verdict(status(), colons(), 0), build_stage.StageBuildError) is None,
          "GOODSIG and VALIDSIG by the pinned fingerprint are accepted")
    check(raises(lambda: verdict(status("EXPKEYSIG"), colons(), 0), build_stage.StageBuildError) is None,
          "EXPKEYSIG is accepted for a signature made before the key expired")
    error = raises(lambda: verdict(status("EXPKEYSIG", created=KEY_EXPIRY + 86400), colons(), 0),
                   build_stage.StageBuildError)
    check(reason(error) == "opam_signature_after_key_expiry", "EXPKEYSIG is refused for a signature made after expiry")
    error = raises(lambda: verdict(status("EXPKEYSIG", created=KEY_EXPIRY), colons(), 0), build_stage.StageBuildError)
    check(reason(error) == "opam_signature_after_key_expiry", "EXPKEYSIG is refused for a signature made at expiry")
    error = raises(lambda: verdict(status("EXPKEYSIG"), colons(fingerprint="A" * 40), 0), build_stage.StageBuildError)
    check(reason(error) == "opam_signature_after_key_expiry", "EXPKEYSIG is refused when the key's expiry is unknown")
    error = raises(lambda: verdict(status("EXPKEYSIG"), colons(expiry=""), 0), build_stage.StageBuildError)
    check(error is not None, "EXPKEYSIG is refused for a key listed without an expiry")
    for description, text, code in [
        ("another signing key", status(signer="B" * 40), 0),
        ("another primary key", status(primary="B" * 40), 0),
        ("another key with EXPKEYSIG", status("EXPKEYSIG", signer="B" * 40, primary="B" * 40), 0),
        ("a revoked key", status("REVKEYSIG"), 0),
        ("an expired signature", status("EXPSIG"), 0),
        ("a bad signature", "[GNUPG:] BADSIG ED4CF1CA67CBAA92 opam\n", 1),
        ("a BADSIG next to a VALIDSIG", status(extra="[GNUPG:] BADSIG ED4CF1CA67CBAA92 x\n"), 0),
        ("a REVKEYSIG next to a GOODSIG", status(extra="[GNUPG:] REVKEYSIG ED4CF1CA67CBAA92 x\n"), 0),
        ("an EXPSIG next to a GOODSIG", status(extra="[GNUPG:] EXPSIG ED4CF1CA67CBAA92 x\n"), 0),
        ("an ERRSIG next to a GOODSIG", status(extra="[GNUPG:] ERRSIG ED4CF1CA67CBAA92 1 8 00 1 9\n"), 0),
        ("two signatures", status() + status(), 0),
        ("a non-zero gpg status", status(), 2),
        ("no GOODSIG or EXPKEYSIG", status("NOTASIG"), 0),
    ]:
        error = raises(lambda: verdict(text, colons(), code), build_stage.StageBuildError)
        check(error is not None, f"the opam signature check refuses {description}")
    tools = root / "gpg"
    tools.mkdir()
    for name, text in (("gpg", FAKE_GPG), ("gpgconf", FAKE_GPGCONF)):
        (tools / name).write_text(text.replace("@DIR@", str(tools)))
        (tools / name).chmod(0o755)
    (tools / "status").write_text(status("EXPKEYSIG"))
    (tools / "colons").write_text(colons())
    key, sig, binary = tools / "key", tools / "sig", tools / "bin"
    key.write_bytes(b"key")
    sig.write_bytes(b"sig")
    binary.write_bytes(b"bin")
    saved = build_stage.OPAM_KEY_SHA256, build_stage.OPAM_SIGNATURE
    build_stage.OPAM_KEY_SHA256 = hashlib.sha256(b"key").hexdigest()
    build_stage.OPAM_SIGNATURE = ("sig", hashlib.sha256(b"sig").hexdigest())
    try:
        found = build_stage.verify_signature(binary, sig, key, gpg=str(tools / "gpg"), gpgconf=str(tools / "gpgconf"))
        log = (tools / "gpgconf.log").read_text() if (tools / "gpgconf.log").exists() else ""
        check(found == FINGERPRINT, "verify_signature accepts an EXPKEYSIG made before the key expired")
        check(log.startswith("--homedir ") and log.rstrip().endswith("--kill all"),
              f"verify_signature stops every GnuPG daemon of its throwaway home ({log.strip()!r})")
        (tools / "status").write_text(status("EXPKEYSIG", created=KEY_EXPIRY + 1))
        error = raises(lambda: build_stage.verify_signature(binary, sig, key, gpg=str(tools / "gpg"),
                                                            gpgconf=str(tools / "gpgconf")), build_stage.StageBuildError)
        check(reason(error) == "opam_signature_after_key_expiry",
              "verify_signature refuses an EXPKEYSIG made after the key expired")
    finally:
        build_stage.OPAM_KEY_SHA256, build_stage.OPAM_SIGNATURE = saved


def building(root, repo, built, digest):
    check(set(build_stage.PROFILES) == {"dev", "release"}, "dev and release stages")
    args = build_stage.container_arguments()
    joined = " ".join(args)
    for flag in ("--network none", "--memory 3g", "--memory-swap 3g", "--cpus 2", "--security-opt no-new-privileges",
                 "--cap-drop ALL", "--env TAR_OPTIONS=--no-same-owner", "--restart no"):
        check(flag in joined, f"stage container uses {flag}")
    check("--cap-add" not in args and "--privileged" not in args, "the stage container adds no capability back")
    mounts = build_stage.mounts("fw-pq-inputs-x", "fw-pq-native-y", "fw-pq-stage-z")
    check(mounts == ["--mount", "type=volume,src=fw-pq-inputs-x,dst=/inputs,readonly",
                     "--mount", "type=volume,src=fw-pq-native-y,dst=/opt/framework-pq,readonly",
                     "--mount", f"type=volume,src=fw-pq-stage-z,dst={build_stage.STAGE}"],
          "inputs and native volumes are read-only; only the stage volume is writable")
    check(build_stage.recipe(IMAGE, REV, "dev", {"a": "1"}) != build_stage.recipe(IMAGE, REV, "release", {"a": "1"})
          and build_stage.recipe(IMAGE, REV, "dev", {"a": "1"}) != build_stage.recipe(IMAGE, OTHER, "dev", {"a": "1"})
          and build_stage.recipe(IMAGE, REV, "dev", {"a": "1"}) != build_stage.recipe(IMAGE, REV, "dev", {"a": "2"}),
          "the recipe depends on the profile, the revision and the inputs")
    pins = build_stage.TOOLCHAIN
    check(pins["uring-2.15.1.tbz"]["sha256"] == "8fb8af40f2836ce22a8f27249d0b1223e7908eb02fdd4ebab569842144ddc0b1"
          and pins["uring-2.15.1.tbz"]["sha512"].startswith("077b848b"), "uring is pinned by SHA-256 and SHA-512")
    check(pins["opam-2.6.1-arm64-linux"]["sha256"] == "8b24ef2f3f44a31763f54878454fb52afa1f2db7e00abed58b8d4e7ee7e290a6"
          and pins["ocaml-5.5.2.tar.gz"]["sha256"] == "bb3ffef5e4fce4f04915b9f254f570663311e1f227fd669aa87a5ef7de9a1523",
          "the opam binary and the compiler source are pinned")
    check(build_stage.OPAM_KEY_FINGERPRINT == FINGERPRINT, "the opam release key fingerprint is pinned")
    source = root / "toolchain"
    source.mkdir()
    fake_pins = {}
    for name in ("a.bin", "b.tgz"):
        data = name.encode() * 3
        (source / name).write_bytes(data)
        fake_pins[name] = {"sha256": hashlib.sha256(data).hexdigest(), "sha512": hashlib.sha512(data).hexdigest()}
    found = build_stage.verify_toolchain(source, fake_pins)
    check(sorted(found) == ["a.bin", "b.tgz"], "verified toolchain files map to their pins")
    original = (source / "b.tgz").read_bytes()
    (source / "b.tgz").write_bytes(b"tampered")
    error = raises(lambda: build_stage.verify_toolchain(source, fake_pins), build_stage.StageBuildError)
    check(reason(error) == "digest_mismatch:b.tgz", "a tampered toolchain file is refused")
    (source / "b.tgz").write_bytes(original)
    bad = {**fake_pins, "b.tgz": {**fake_pins["b.tgz"], "sha512": "0" * 128}}
    error = raises(lambda: build_stage.verify_toolchain(source, bad), build_stage.StageBuildError)
    check(reason(error) == "digest_mismatch:b.tgz", "a SHA-512 mismatch alone is refused")
    (source / "c").symlink_to(source / "a.bin")
    error = raises(lambda: build_stage.verify_toolchain(source, {"c": fake_pins["a.bin"]}), build_stage.StageBuildError)
    check(reason(error) == "not_regular:c", "a linked toolchain file is refused")
    error = raises(lambda: build_stage.verify_toolchain(source, {"d": fake_pins["a.bin"]}), build_stage.StageBuildError)
    check(reason(error) == "missing:d", "a missing toolchain file is refused")
    check(build_stage.cache_path({"sha256": "8fb8" + "0" * 60}) == "sha256/8f/8fb8" + "0" * 60,
          "authorized archives enter the download cache under their SHA-256")
    error = raises(lambda: build_stage.commit_revision(root, "HEAD"), build_stage.StageBuildError)
    check(reason(error) == "revision_not_committed", "only a committed revision is staged")
    check(build_stage.stage_source_digest(repo, built) == digest,
          "the build records the source digest preflight recomputes")
    import inspect
    body = inspect.getsource(build_stage.build)
    order = [body.find(call) for call in ("commit_revision(root, revision)", "driver_committed(root, revision)",
                                          "stage_source_digest(root, revision)", "stage_inputs(root, revision",
                                          'engine.run("volume", "create"')]
    check(-1 not in order and order == sorted(order),
          "build checks the revision, its own driver and the source digest before streaming or creating a volume")
    check('source_digest, " ".join(records),\n                                extracted_tree_digest(archive)).strip()' in body and '"source_digest": source_digest' in body
          and 'manifest["source_digest"]' in body and 'manifest["source_exclusions"]' in body
          and '"source_exclusions": list(stage_manifest.EXCLUDED)' in body,
          "build passes the source digest into the container, checks it in the manifest and records it")
    driver = root / "driver.py"
    driver.write_text(BASE_FILES["test/pq_containers/build_stage.py"])
    check(raises(lambda: build_stage.driver_committed(repo, built, driver), build_stage.StageBuildError) is None,
          "a driver equal to the revision's build_stage.py may build it")
    driver.write_text("an edited driver\n")
    error = raises(lambda: build_stage.driver_committed(repo, built, driver), build_stage.StageBuildError)
    check(reason(error) == "driver_not_committed", "an uncommitted driver change is refused")
    files = {"a": b"1", "sub/b": b"22"}
    tar = build_stage.input_tar(files)
    members = {m.name: m for m in tarfile.open(fileobj=io.BytesIO(tar)).getmembers()}
    check({build_stage.INPUT_DIR.strip("/") + "/a", build_stage.INPUT_DIR.strip("/") + "/sub/b"} <= set(members)
          and all(m.uid == 0 and m.mtime == 0 for m in members.values()),
          "stage inputs stream as a root-owned tar dated 0")
    listing = build_stage.inputs_manifest(files)
    check(listing.splitlines() == [hashlib.sha256(b"1").hexdigest() + "  a", hashlib.sha256(b"22").hexdigest() + "  sub/b"],
          "the streamed inputs carry a sha256sum manifest checked inside the container")
    script = build_stage.BUILD_SCRIPT
    for needle in ("sha256sum -c --quiet stage-inputs.sha256 || fail", 'extract_source "$S/src" "$archive"',
                   "--without-openssl", "USE_OPENSSL", "opam init --bare", "--disable-sandboxing",
                   "opam repository add framework-local", "ocaml-base-compiler.5.5.2", "postgresql.5.4.0+framework1",
                   "--profile \"$profile\"", "check_router_types.py", "check_operator_install.py",
                   "check_driver_install.py", "private-relay-bridge-probe", "private-sql-bridge-probe",
                   "-warn-error +8+74", "Error (warning 8", "Error (warning 74", "build-complete",
                   "stage-manifest.json", "source_digest=$4", "\"source_digest\": \"$source_digest\"",
                   '"source_exclusions": ["docs/verification/pq-postgres-private-docker.md", "test/pq_containers/artifacts.json"]',
                   "export PKG_CONFIG_LIBDIR=\"$S/libpq/lib/pkgconfig\"", "-Wl,-rpath,${libdir}",
                   "unset LD_LIBRARY_PATH PKG_CONFIG_PATH",
                   "linkage \"$OPAM_SWITCH_PREFIX/lib/stublibs/dllpostgresql_stubs.so\" libpq",
                   "for f in $LIBPQ_USERS; do linkage \"$f\" libpq; done", "for f in $NO_SSL; do linkage \"$f\"; done"):
        check(needle in script, f"the stage build script contains {needle!r}")
    check(re.search(r"(?<![A-Z_])LD_LIBRARY_PATH=", script) is None, "the stage build never sets LD_LIBRARY_PATH")
    check("curl" not in script and "wget" not in script and "git clone" not in script,
          "the stage build script never fetches")


# --- VERIFY on a fabricated tree (fix round 1, M6) ---------------------------------

FAKE_LDD = """#!/bin/sh
if [ -n "${LD_LIBRARY_PATH:-}" ]; then
  printf '\\tlibpq.so.5 => /usr/lib/aarch64-linux-gnu/libpq.so.5 (0x0000ffff00000000)\\n'; exit 0
fi
cat "$FAKE_LDD_DIR/$(basename "$1").ldd"
"""
EXECUTABLES = ("prefix/libexec/private-relay-bridge-probe", "prefix/libexec/private-sql-bridge-probe",
               "prefix/libexec/private-standby-reader-probe", "prefix/libexec/private-standby-fence-probe",
               "prefix/libexec/private-tenant-standby-probe", "prefix/libexec/private-router-bridge-probe",
               "prefix/libexec/operator-router-probe", "prefix/libexec/driver-probe",
               "prefix/libexec/generation-probe", "prefix/bin/framework-pq-deployment-probe",
               "prefix/bin/framework-pq-pack-generation", "prefix/lib/framework-db-pq/framework-pq-transport-helper",
               "prefix/lib/framework-db-pq-wal/framework-pq-physical-relay")
LIBPQ_USERS = ("prefix/libexec/private-relay-bridge-probe", "prefix/libexec/private-sql-bridge-probe",
               "prefix/libexec/private-standby-reader-probe", "prefix/libexec/private-standby-fence-probe",
               "prefix/libexec/private-tenant-standby-probe", "prefix/libexec/private-router-bridge-probe",
               "prefix/libexec/operator-router-probe", "prefix/libexec/driver-probe",
               "prefix/libexec/generation-probe", "prefix/bin/framework-pq-deployment-probe",
               "prefix/bin/framework-pq-wal-receiver", "opam-root/fw/lib/stublibs/dllpostgresql_stubs.so")
NO_SSL = ("prefix/bin/framework-pq-pack-generation", "prefix/lib/framework-db-pq/framework-pq-transport-helper",
          "prefix/lib/framework-db-pq-wal/framework-pq-physical-relay", "libpq/lib/libpq.so")


def elf(tag, dynamic=True, elf_class=2, elf_type=3):
    """A minimal little-endian ELF header with one program header (PT_DYNAMIC or PT_LOAD), then `tag`."""
    import struct
    ident = b"\x7fELF" + bytes([elf_class, 1, 1]) + bytes(9)
    header = ident + struct.pack("<HHIQQQIHHHHHH", elf_type, 183, 1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    program = struct.pack("<IIQQQQQQ", 2 if dynamic else 1, 4, 0, 0, 0, 0, 0, 8)
    return header + program + tag.encode()


def stage_tree(base):
    """A fabricated /opt/framework-stage that passes VERIFY, with a fake ldd. Returns (stage, env, ldd dir)."""
    shutil.rmtree(base, ignore_errors=True)
    stage = base / "opt" / "framework-stage"
    tools, ldd = base / "tools", base / "ldd"
    for directory in (stage, tools, ldd):
        directory.mkdir(parents=True)
    (tools / "ldd").write_text(FAKE_LDD)
    (tools / "ldd").chmod(0o755)
    libc = "\tlibc.so.6 => /lib/aarch64-linux-gnu/libc.so.6 (0x0000ffff00000000)\n"
    for name in set(EXECUTABLES) | set(LIBPQ_USERS) | set(NO_SSL):
        path = stage / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(elf(f"binary {name}\n"))
        path.chmod(0o755)
        pq = f"\tlibpq.so.5 => {stage}/libpq/lib/libpq.so.5 (0x0000ffff00000000)\n" if name in LIBPQ_USERS else ""
        (ldd / (Path(name).name + ".ldd")).write_text(pq + libc)
    for package in stage_manifest.PACKAGES:
        (stage / "prefix/lib" / package).mkdir(parents=True, exist_ok=True)
        (stage / "prefix/lib" / package / "dune-package").write_text("(lang dune 3.25)\n")
    (stage / "libpq/include").mkdir(parents=True)
    (stage / "libpq/include/pg_config.h").write_text("/* #undef USE_OPENSSL */\n")
    (stage / "libpq/bin").mkdir(parents=True)
    (stage / "libpq/bin/pg_config").write_text("#!/bin/sh\necho 'PostgreSQL 15.20'\n")
    (stage / "libpq/bin/pg_config").chmod(0o755)
    (stage / "stage-manifest.json").write_text(json.dumps(manifest()))
    (stage / "stage-artifacts.sha256").write_text("".join(
        f"{hashlib.sha256((stage / name).read_bytes()).hexdigest()}  {stage / name}\n"
        for name in (*EXECUTABLES, "libpq/lib/libpq.so")))
    (stage / "build-complete").write_text("")
    for path in ("src/dune-project", "src/test/pq_containers/dune", "src/docs/verification/other.md"):
        (stage / path).parent.mkdir(parents=True, exist_ok=True)
        (stage / path).write_text("x\n")
    python = Path(sys.executable).resolve().parent
    env = {"PATH": f"{tools}:{python}:/usr/bin:/bin:/usr/sbin:/sbin", "FAKE_LDD_DIR": str(ldd), "LC_ALL": "C",
           "HOME": str(base)}
    return stage, env, ldd


def run_sh(script, env):
    return subprocess.run(["/bin/sh", "-c", script], capture_output=True, text=True, env=env, timeout=120)


def verify_offline(root):
    base = root / "verify"
    stage, env, ldd = stage_tree(base)
    good = run_sh(build_stage.verify_script(str(stage)), env)
    check(good.returncode == 0 and "check every probe and tool loads" in good.stdout,
          f"VERIFY passes a well-formed stage tree ({good.returncode}: {good.stderr.strip()[-200:]})")
    check("check the record files" in good.stdout, "VERIFY reports the record files absent from the stage source tree")
    for record in RECORDS:
        stage, env, ldd = stage_tree(base)
        (stage / "src" / record).write_text("planted\n")
        planted = run_sh(build_stage.verify_script(str(stage)), env)
        check(planted.returncode != 0 and record in planted.stderr,
              f"VERIFY refuses a stage whose source tree holds {record} ({planted.stderr.strip()[-160:]})")
    stage, env, ldd = stage_tree(base)
    shutil.rmtree(stage / "src")
    missing = run_sh(build_stage.verify_script(str(stage)), env)
    check(missing.returncode != 0 and "no extracted source tree" in missing.stderr,
          "VERIFY refuses a stage without its source tree (the absence would prove nothing)")
    stage, env, ldd = stage_tree(base)
    inherited = run_sh(build_stage.verify_script(str(stage)), {**env, "LD_LIBRARY_PATH": "/usr/lib"})
    check(inherited.returncode == 0, "VERIFY checks linkage without an inherited LD_LIBRARY_PATH "
          f"({inherited.returncode}: {inherited.stderr.strip()[-160:]})")
    system = "\tlibpq.so.5 => /lib/aarch64-linux-gnu/libpq.so.5 (0x0000ffff00000000)\n"

    def ldd_line(name, text, replace=True):
        path = ldd / (name + ".ldd")
        path.write_text(text if replace else path.read_text() + text)

    def edit(path, old, new):
        path.write_text(path.read_text().replace(old, new))

    cases = [
        ("no build-complete marker", lambda: (stage / "build-complete").unlink(), "no build-complete marker"),
        ("no stage manifest", lambda: (stage / "stage-manifest.json").unlink(), "no stage-manifest.json"),
        ("a tampered artifact", lambda: (stage / "prefix/libexec/driver-probe").write_text("other\n"),
         "stage-artifacts.sha256 does not match"),
        ("a helper that is not executable",
         lambda: (stage / "prefix/lib/framework-db-pq/framework-pq-transport-helper").chmod(0o644),
         "missing executable"),
        ("a package that is not installed", lambda: (stage / "prefix/lib/framework-db-pq-wal/dune-package").unlink(),
         "package framework-db-pq-wal is not installed"),
        ("libpq configured with OpenSSL",
         lambda: (stage / "libpq/include/pg_config.h").write_text("#define USE_OPENSSL 1\n"), "libpq has SSL"),
        ("libpq of another version",
         lambda: edit(stage / "libpq/bin/pg_config", "15.20", "17.12"), "libpq is not 15.20"),
        ("a probe that resolves the image's libpq", lambda: ldd_line("driver-probe", system),
         "resolves libpq outside"),
        ("the relay bridge probe resolving the image's libpq", lambda: ldd_line("private-relay-bridge-probe", system),
         "resolves libpq outside"),
        ("the bytecode stubs resolving the image's libpq", lambda: ldd_line("dllpostgresql_stubs.so", system),
         "resolves libpq outside"),
        ("the WAL receiver resolving the image's libpq", lambda: ldd_line("framework-pq-wal-receiver", system),
         "resolves libpq outside"),
        ("a probe whose libpq is not found",
         lambda: ldd_line("operator-router-probe", "\tlibpq.so.5 => not found\n"), "resolves libpq outside"),
        ("a probe that loads libssl",
         lambda: ldd_line("private-sql-bridge-probe", "\tlibssl.so.3 => /lib/libssl.so.3 (0x1)\n", False),
         "loads an SSL or GSSAPI library"),
        ("a probe that loads libcrypto",
         lambda: ldd_line("generation-probe", "\tlibcrypto.so.3 => /lib/libcrypto.so.3 (0x1)\n", False),
         "loads an SSL or GSSAPI library"),
        ("a probe that loads libk5crypto",
         lambda: ldd_line("framework-pq-deployment-probe", "\tlibk5crypto.so.3 => /lib/libk5crypto.so.3 (0x1)\n",
                          False), "loads an SSL or GSSAPI library"),
        ("a probe that loads libgssapi",
         lambda: ldd_line("driver-probe", "\tlibgssapi_krb5.so.2 => /lib/libgssapi_krb5.so.2 (0x1)\n", False),
         "loads an SSL or GSSAPI library"),
        ("libpq itself loading libssl", lambda: ldd_line("libpq.so", "\tlibssl.so.3 => /lib/libssl.so.3 (0x1)\n", False),
         "loads an SSL or GSSAPI library"),
        ("the transport helper loading libssl",
         lambda: ldd_line("framework-pq-transport-helper", "\tlibssl.so.3 => /lib/libssl.so.3 (0x1)\n", False),
         "loads an SSL or GSSAPI library"),
        ("the transport helper resolving the image's libpq", lambda: ldd_line("framework-pq-transport-helper", system),
         "resolves libpq outside"),
        ("a probe that does not load libpq",
         lambda: ldd_line("private-sql-bridge-probe", "\tlibc.so.6 => /lib/libc.so.6 (0x1)\n"),
         "does not load the stage libpq"),
        ("the bytecode stubs not loading libpq",
         lambda: ldd_line("dllpostgresql_stubs.so", "\tlibc.so.6 => /lib/libc.so.6 (0x1)\n"),
         "does not load the stage libpq"),
        ("ldd failing on a probe", lambda: (ldd / "driver-probe.ldd").unlink(), "ldd"),
        # Fix round 2, M-2: every dynamic ELF object in the stage, not only the named ones.
        ("an unnamed stub library loading libssl",
         lambda: extra_elf("opam-root/fw/lib/stublibs/dllssl_stubs.so", "\tlibssl.so.3 => /lib/libssl.so.3 (0x1)\n"),
         "loads an SSL or GSSAPI library"),
        ("an unnamed plugin loading libcrypto",
         lambda: extra_elf("prefix/lib/framework-db/plugin.cmxs", "\tlibcrypto.so.3 => /lib/libcrypto.so.3 (0x1)\n"),
         "loads an SSL or GSSAPI library"),
        ("an unnamed tool loading libk5crypto",
         lambda: extra_elf("opam-root/fw/bin/tool", "\tlibk5crypto.so.3 => /lib/libk5crypto.so.3 (0x1)\n"),
         "loads an SSL or GSSAPI library"),
        ("an unnamed tool loading libgssapi",
         lambda: extra_elf("src/_extra/tool", "\tlibgssapi_krb5.so.2 => /lib/libgssapi_krb5.so.2 (0x1)\n"),
         "loads an SSL or GSSAPI library"),
        ("an unnamed executable resolving the image's libpq", lambda: extra_elf("prefix/bin/other", system),
         "resolves libpq outside"),
        ("an unnamed executable without a .so suffix whose ldd fails", lambda: extra_elf("home/x", None), "ldd"),
        ("an ELF object of an unknown class", lambda: extra_elf("prefix/lib/odd.so", "", elf_class=3),
         "ELF sweep"),
        ("an empty ELF sweep", lambda: hide_elves(), "ELF sweep"),
        # Fix round 3, M-d: a link whose target leaves the stage.
        ("a link to a file outside the stage", lambda: os.symlink(base / "tools" / "ldd", stage / "prefix/lib/out.so"),
         "a link leaves the stage"),
        ("a relative link climbing out of the stage",
         lambda: os.symlink("../../../../tools/ldd", stage / "prefix/lib/up.so"), "a link leaves the stage"),
        ("a link to a directory outside the stage", lambda: os.symlink(base / "tools", stage / "opam-root/tools"),
         "a link leaves the stage"),
        ("a dangling link outside the stage", lambda: os.symlink("/nonexistent/libssl.so.3", stage / "prefix/lib/x.so"),
         "a link leaves the stage"),
    ]

    def extra_elf(name, listing, elf_class=2):
        path = stage / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(elf(f"extra {name}\n", elf_class=elf_class))
        if listing is not None:
            ldd_line(Path(name).name, listing)

    def hide_elves():
        for path in stage.rglob("*"):
            if path.is_file() and path.read_bytes()[:4] == b"\x7fELF":
                path.write_bytes(b"#!" + path.read_bytes()[4:])
        (stage / "stage-artifacts.sha256").write_text("".join(
            f"{hashlib.sha256((stage / n).read_bytes()).hexdigest()}  {stage / n}\n"
            for n in (*EXECUTABLES, "libpq/lib/libpq.so")))
    for description, change, message in cases:
        stage, env, ldd = stage_tree(base)
        change()
        result = run_sh(build_stage.verify_script(str(stage)), env)
        check(result.returncode != 0 and message in result.stderr and "check every probe" not in result.stdout,
              f"VERIFY refuses {description} ({result.returncode}, {result.stderr.strip()[-120:]!r})")
    stage, env, ldd = stage_tree(base)
    ssl = "\tlibssl.so.3 => /lib/libssl.so.3 (0x1)\n"
    for name, data in (("bin/opam", elf("static", dynamic=False, elf_type=2)),
                       ("opam-root/fw/lib/ocaml/libasmrun.o", elf("relocatable", elf_type=1)),
                       ("opam-root/fw/lib/notes.so", b"not an ELF object\n")):
        (stage / name).parent.mkdir(parents=True, exist_ok=True)
        (stage / name).write_bytes(data)
        (ldd / (Path(name).name + ".ldd")).write_text(ssl)
    os.mkfifo(stage / "opam-root/fw/lib/pipe.so")
    os.symlink("libpq.so", stage / "libpq/lib/libpq.so.5")
    os.symlink(stage / "prefix/libexec", stage / "prefix/bin/libexec")
    os.symlink("missing.so", stage / "prefix/lib/dangling.so")
    swept = run_sh(build_stage.verify_script(str(stage)), env)
    check(swept.returncode == 0 and re.search(r"check (\d+) dynamic ELF objects", swept.stdout),
          "the ELF sweep skips static executables, relocatable objects, FIFOs, non-ELF files and links inside the stage "
          f"({swept.returncode}: {swept.stderr.strip()[-160:]})")
    found = re.search(r"check (\d+) dynamic ELF objects", swept.stdout)
    check(found is not None and int(found.group(1)) == len(set(EXECUTABLES) | set(LIBPQ_USERS) | set(NO_SSL)),
          f"the ELF sweep counts every dynamic ELF object of the stage ({found and found.group(1)})")
    build = build_stage.BUILD_SCRIPT
    check(build.count("\nelf_sweep\n") == 1 and build_stage.VERIFY.count("\nelf_sweep\n") == 1
          and build.index("\nelf_sweep\n") > build.index("for f in $NO_SSL; do linkage"),
          "the build (after the probes are built) and VERIFY both sweep every ELF object")
    check(build_stage.LINKAGE in build and build_stage.LINKAGE in build_stage.VERIFY,
          "the build and VERIFY run the same linkage checks")


def main():
    root = Path(tempfile.mkdtemp(prefix="fwst-"))
    sections = [("parsing", lambda: parsing())]
    state = {}

    def run_sources():
        state["repo"], state["built"], state["digest"] = sources(root)
    sections += [("sources", run_sources),
                 ("binding", lambda: binding(root)),
                 ("unmodelled", lambda: unmodelled(root)),
                 ("round 4", lambda: round4(root)),
                 ("round 5", lambda: round5(root)),
                 ("field table", lambda: field_table()),
                 ("round 6", lambda: round6(root)),
                 ("round 7", lambda: round7(root, state["repo"], state["built"])),
                 ("round 8", lambda: round8(root, state["repo"], state["built"])),
                 ("dirty", lambda: dirty(root)),
                 ("archive", lambda: archive_tree(root)),
                 ("scrubbed git", lambda: scrubbed_git(root)),
                 ("preflight", lambda: preflight_stage(state["repo"], state["built"], state["digest"])),
                 ("opam inputs", lambda: pinned_opam_inputs(root, state["repo"], state["built"])),
                 ("signatures", lambda: signatures(root)),
                 ("building", lambda: building(root, state["repo"], state["built"], state["digest"])),
                 ("verify", lambda: verify_offline(root))]
    try:
        for name, section in sections:
            try:
                section()
            except Exception as error:  # a crash is a failure, not a pass
                import traceback
                traceback.print_exc()
                check(False, f"{name} raised {type(error).__name__}: {error}")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    if FAILURES:
        print(f"{len(FAILURES)} failed")
        sys.exit(1)
    print("all stage checks passed")


if __name__ == "__main__":
    main()
