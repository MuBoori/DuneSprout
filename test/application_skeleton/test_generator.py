"""Run the installed scaffolder and exercise its independent generated project."""
import argparse
from contextlib import contextmanager, ExitStack, nullcontext
import hashlib
import http.client
import json
import os
from pathlib import Path
import resource
import select
import shutil
import signal
import subprocess
import sys
import tempfile

from cli_fatal import capped_starter, invalid_backend

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ["framework-core", "framework-view", "framework-http", "framework-policy",
            "framework-db", "framework-migrate", "framework-queue", "framework-crypto",
            "framework-console-eio", "framework-audit", "framework-kit"]
STARTER_CONTRACTS = ("audit-output-v2", "audit-output-v3", "audit-output-v4", "capabilities-output-v1", "cli-output-v1", "db-columns-v1", "db-columns-v2", "db-columns-v3", "db-columns-v4", "db-has-index-v1", "db-has-index-v2", "db-has-index-v3", "db-has-index-v4", "db-indexes-v1", "db-indexes-v2", "db-indexes-v3", "db-indexes-v4", "db-show-v1", "db-show-v2", "db-show-v3", "db-show-v4", "db-table-v1", "db-table-v2", "db-table-v3", "db-table-v4", "docs-output-v1", "inspect-output-v13", "inspect-output-v14", "inspect-output-v15", "inspect-output-v16", "inspect-output-v17", "inspect-output-v18", "inspect-output-v19", "inspect-output-v20", "inspect-output-v21", "inspect-output-v22", "inspect-output-v23", "inspect-output-v24", "inspect-output-v25", "inspect-output-v27", "inspect-output-v28", "inspect-output-v7", "make-job-output-v1", "make-migration-output-v1", "make-migration-output-v2", "make-package-output-v1", "make-policy-output-v1", "make-repository-output-v1", "make-resource-output-v1",
                     "migrate-bootstrap-v1", "migrate-output-v1", "migrate-snapshots-v1", "notes-output-v1", "notes-output-v2", "notes-output-v3", "notes-output-v4", "schema-output-v1", "verify-output-v1")


def run(args, cwd, env, code=0):
    result = subprocess.run(args, cwd=cwd, env=env, text=True, capture_output=True, timeout=180)
    assert result.returncode == code, (args, result.returncode, result.stderr[-4000:])
    return result.stdout


def snapshot(path):
    return {str(p.relative_to(path)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in path.rglob("*") if p.is_file()}


def files_by_path(output):
    return {entry["path"]: entry["content"] for entry in json.loads(output)["data"]["files"]}


STARTER_TERMS = {
    "LICENSES/DuneSprout-Apache-2.0.txt": ROOT / "LICENSE",
    "LICENSES/DuneSprout.md": ROOT / "bin/scaffold_licensing.md",
}


def check_starter_terms(directory):
    for path, source in STARTER_TERMS.items():
        assert (directory / path).read_bytes() == source.read_bytes(), path


def generate(generator, base, env):
    def new(*args, code=0, cwd=base):
        return run([generator, *args], cwd, env, code)

    assert "--check-recipient-form" in new("--help=plain")
    assert "dsprout new" in new("--help=plain")
    assert new("new", "sample-notes", "--preview", "--json") == new("sample-notes", "--preview", "--json")
    for cmd in ("serve", "migrate", "list", "make:job"):
        assert json.loads(new(cmd, "--json", code=2))["error"]["code"] == "application_required"
        assert not (base / cmd).exists()
    before = snapshot(base)
    for topic, markers in {
        "queue": ["Queue_native.job", "App_jobs.dispatch", "App_jobs.receipt_present", "queue:work", "Queue_bootstrap.bind", "Queue_producer.bind", "Queue_worker.claim_one", "Queue_worker.perform", "Queue_worker.settle"],
        "data": ["Schema.Owner_scoped", "Schema.Foreign_key", "Postgres.Work", "make:migration"],
        "account": ["Account_page", "O.find", "W.find_opt", "O.compare_and_set", "O.insert_pair", "run_owned", "access_owned",
                    "Queue_native.job", "FRAMEWORK_QUEUE_WORKER_DATABASE_URL", "queue:work"],
        "web": ["recipient_change", "owner_notes_browser.ml"],
    }.items():
        output = new("--guide", topic, "--json")
        doc = json.loads(output)
        assert doc["ok"] and doc["operation"] == "guide" and doc["schema_version"] == 1
        assert doc["data"]["topic"] == topic and len(output.encode()) < 2400
        assert all(marker in output for marker in markers)
        assert json.loads(new("--guide", topic)) == doc["data"]
    for args in [("unknown",), ("account", "--authenticated"), ("queue", "unwanted"), ("queue", "--preview"),
                 ("web", "--authenticated"), ("web", "--check-recipient-form"),
                 ("data", "--field", "x:8")]:
        error = json.loads(new("--guide", *args, "--json", code=2))
        assert not error["ok"] and error["operation"] == "guide"
    assert snapshot(base) == before

    def check_form(*args, code=0):
        response = json.loads(new("--check-recipient-form", "--json", *args, code=code))
        assert response["schema_version"] == 1 and response["operation"] == "check:recipient-form"
        assert response["ok"] == (code == 0)
        return response["data"] if code == 0 else response["error"]

    limits = check_form()["limits"]
    assert limits == dict(max_fields=3, max_name_bytes=32, max_value_bytes=64, max_body_bytes=4096,
                          name_pattern="^[a-z_]+$", reserved=["_token"])
    assert check_form("--field", "key:41", "--field", "title:64", "--field", "stage:5")["field_count"] == 3
    assert check_form("--field", "a"*32+":64")["field_count"] == 1
    desk = [arg for name in "abcdefgh" for arg in ("--field", name + ":256")]
    wide = check_form("--extended", *desk)
    assert wide["field_count"] == 8
    assert wide["limits"] == dict(max_fields=8, max_name_bytes=32, max_value_bytes=256,
                                  max_total_value_bytes=2048, max_body_bytes=8192,
                                  name_pattern="^[a-z_]+$", reserved=["_token"])
    for args, reason in [
        ([*desk, "--field", "i:1"], "too_many_fields"),
        (["--field", "note:257"], "value_too_large"),
        (["--field", "a:1", "--field", "a:256"], "duplicate_field"),
        (["--field", "_token:2"], "reserved_field"),
        (["--field", "owner-id:9"], "invalid_field_name"),
    ]:
        assert check_form("--extended", *args, code=2)["code"] == reason
    assert not json.loads(new("unwanted", "--extended", "--json", code=2))["ok"]
    for fields, reason in [
        (["id:19", "revision:19", "title:64", "stage:5"], "too_many_fields"),
        (["title:140"], "value_too_large"), (["title:65"], "value_too_large"),
        (["title:1", "title:2"], "duplicate_field"), (["_token:1"], "reserved_field"),
        (["a"*33+":1"], "invalid_field_name"), (["x1:1"], "invalid_field_name"),
        (["Title:4"], "invalid_field_name"), ([":1"], "invalid_field_name"),
        (["title"], "invalid_field_spec"), (["title:0x10"], "invalid_field_spec"),
        (["title:-1"], "invalid_field_spec"), (["title:1:2"], "invalid_field_spec"),
        (["title:"+"9"*100], "invalid_field_spec")]:
        args = [item for field in fields for item in ("--field", field)]
        assert check_form(*args, code=2)["code"] == reason
    for args in [("unwanted",), ("--authenticated",), ("--preview",)]:
        assert check_form(*args, code=2)["code"] == "invalid_profile"
    assert not json.loads(new("unwanted", "--field", "title:64", "--json", code=2))["ok"]
    assert snapshot(base) == before
    assert "--preview" in new("--help=plain")
    recovery = json.loads(new("recovery-notes", "--authenticated", "--registration", "--frontend", "--recovery", "--preview", "--json"))
    auth_docs = {f["path"]: f["content"] for f in recovery["data"]["files"]}
    assert "BUILD.md" in auth_docs and "OPERATIONS.md" in auth_docs
    assert "framework-policy verify-inputs" in auth_docs["BUILD.md"]
    assert "Native PostgreSQL jobs" in auth_docs["OPERATIONS.md"]
    for path in ["AGENTS.md", "README.md"]:
        assert "dsprout --guide queue" in auth_docs[path]
        assert "dsprout --check-recipient-form" in auth_docs[path]
        assert "64 bytes" in auth_docs[path] and "_token" in auth_docs[path]
    assert "bootstrap/recovery_bootstrap.ml" in {entry["path"] for entry in recovery["data"]["files"]}
    refused_recovery = json.loads(new("recovery-notes", "--recovery", "--json", code=2))
    assert refused_recovery["error"]["code"] == "invalid_profile"
    frontend = json.loads(new("browser-notes", "--authenticated", "--frontend", "--preview", "--json"))
    assert "public/static/notes.js" in {entry["path"] for entry in frontend["data"]["files"]}
    assert not (base / "browser-notes").exists()
    refused_frontend = json.loads(new("browser-notes", "--frontend", "--json", code=2))
    assert refused_frontend["error"]["code"] == "invalid_profile"
    assert not (base / "browser-notes").exists()
    assert new("--version").strip() == "0.1.0"
    preview = new("sample-notes", "--preview", "--json")
    assert preview == new("sample-notes", "--preview", "--json")
    plan = json.loads(preview)["data"]
    files = {entry["path"]:entry["content"] for entry in plan["files"]}
    assert "http-domains" in files["bootstrap/main.ml"], "generated serve has no domain count"
    assert "bootstrap/cli_schemas.ml" in files
    assert "dsprout context" in files["AGENTS.md"] and "dsprout verify" in files["AGENTS.md"]
    assert "dsprout inspect --json" in files["AGENTS.md"]
    assert "commit_unknown" in files["AGENTS.md"]
    assert "docs --json" in files["AGENTS.md"]
    conventions = files["AGENTS.md"]
    assert len(conventions.encode()) <= 3400
    assert "Schema.Owner_scoped" in conventions and "~belongs_to" in conventions
    assert "dsprout --guide account" in conventions
    assert "App_jobs.receipt_present" in conventions
    assert "migrate:snapshots --json" in conventions
    assert "migrate:bootstrap NAME --expect-checksum SHA256 --pretend --json" in conventions
    for flags, version in ((["--authenticated"], 7), (["--authenticated", "--registration"], 11),
                           (["--authenticated", "--frontend"], 7),
                           (["--authenticated", "--registration", "--frontend"], 11),
                           (["--authenticated", "--recovery"], 12),
                           (["--authenticated", "--registration", "--frontend", "--recovery"], 12)):
        files = json.loads(new("sample-notes", *flags, "--preview", "--json"))["data"]["files"]
        sources = {entry["path"]: entry["content"] for entry in files}
        reference = sources["ACCOUNT.md"]
        assert len(reference.encode()) < 4200
        assert "Framework_core.Workflow.Make" in reference and "64 actions" in reference
        assert "64 actions" in sources["AGENTS.md"]
        assert "framework-core" in sources["app/repositories/dune"]
        assert all(api in reference for api in ("access_owned", "run_owned", "compare_and_set", "Account_page.routes"))
        assert "ACCOUNT.md" in sources["AGENTS.md"]
        assert "Account_page" in sources["bootstrap/owner_notes_browser.ml"]
        assert "N.max_body_bytes" in sources["bootstrap/owner_notes_browser.ml"]
        assert "--extended --field id:19 --field revision:19 --field body:160" in sources["README.md"]
        assert "recipient_change" in sources["bootstrap/account_page.ml"]
        assert "let private_pages = [owned_notes]" in sources["bootstrap/main.ml"]
        assert "account_page" in sources["bootstrap/dune"]
        assert len(sources["bootstrap/owner_notes_browser.ml"].encode()) < 2600
        assert next(entry["content"] for entry in files if entry["path"] == "AGENTS.md") == conventions
        readme = next(entry["content"] for entry in files if entry["path"] == "README.md")
        assert f"schema inspect-output-v{version} --json" in readme
        assert "OPERATIONS.md" in readme and "BUILD.md" in readme
        assert len(readme.encode()) < 3000
    assert "bootstrap/online_index_plans.ml" not in files_by_path(preview)
    # Every Dune build file the generator writes, every source of its
    # build-time programs (tools/) and the root package file are pinned with
    # their digests (policy-02 Amendment 8): any of them can run code during
    # the build.
    for flags in ([], ["--authenticated", "--registration", "--frontend", "--recovery", "--online-indexes",
                       "--templates", "--feature-flags"]):
        generated = files_by_path(new("pin-check", *flags, "--preview", "--json"))
        for path, source in STARTER_TERMS.items():
            assert path in generated and generated[path].encode() == source.read_bytes(), path
        assert "LICENSE" not in generated, "leave the application license to the author"
        build_files = {path for path in generated if path.rsplit("/", 1)[-1] in BUILD_FILE_NAMES}
        assert {"tools/dune", "app/jobs/dune", "database/migrations/dune"} <= build_files, build_files
        listed = {line.split("  ", 1)[1]: line.split("  ", 1)[0]
                  for line in generated[PINS].splitlines()}
        tools = {path for path in generated if path.startswith("tools/")}
        assert tools == {"tools/dune", "tools/embed_docs.ml", "tools/verify_summary.ml"}, tools
        assert "(alias verify)" in generated["dune"]
        assert "dune build @verify" in generated["AGENTS.md"]
        assert "%{exe:../tools/embed_docs.exe}" in generated["bootstrap/dune"]
        # The root lock file selects the switch the reviewed toolchain is
        # provisioned from, so it is pinned too.
        assert set(listed) == build_files | tools | {"app-pin-check.opam", "app-pin-check.opam.locked"}, \
            (sorted(listed), sorted(build_files))
        # Under (lang dune 3.20) Dune runs every *.t file and *.t/run.t as a
        # cram test (an unpinned shell script) unless dune-project disables it.
        assert generated["dune-project"].endswith("(cram disable)\n"), generated["dune-project"]
        assert all(hashlib.blake2b(generated[path].encode(), digest_size=64).hexdigest() == digest
                   for path, digest in listed.items())
    for flags in ([], ["--authenticated"]):
        enabled = new("sample-notes", *flags, "--online-indexes", "--preview", "--json")
        online = files_by_path(enabled)
        assert online["bootstrap/online_index_plans.ml"].endswith("list = []\n")
        assert "online_index_commands" in online["bootstrap/dune"]
        assert "migrate-index-output-v1" in online["bootstrap/cli_schemas.ml"]
        assert "migrate:index-plans" in online["README.md"]
    auth = json.loads(new("sample-notes", "--authenticated", "--preview", "--json"))["data"]
    auth_files = {entry["path"]:entry["content"] for entry in auth["files"]}
    for flags in (["--authenticated"], ["--online-indexes"], ["--authenticated", "--online-indexes"]):
        generated = files_by_path(new("pin-check", *flags, "--preview", "--json"))
        for ext in (".opam", ".opam.locked"):
            dependencies = generated["app-pin-check" + ext]
            assert dependencies.count('"base-unix" {= "base"}') == 1
            assert '"unix" {= "base"}' not in dependencies
            assert '"ocaml" {= "5.5.2"}' in dependencies
            if ext == ".opam.locked":
                providers = '("ocaml-system" {= "5.5.2"} | "ocaml-base-compiler" {= "5.5.2"})'
                assert providers in dependencies
                assert dependencies.count('"ocaml-system"') == 1
            else:
                assert '"ocaml-system"' not in dependencies
                assert '"ocaml-base-compiler"' not in dependencies
    assert "config/account-rehash-grants.sql" in auth_files
    assert "account-passwords" in auth_files["bootstrap/main.ml"]
    assert "config/account-rehash-grants.sql" not in {entry["path"] for entry in plan["files"]}
    assert not (base / "sample-notes").exists()
    for name in ("../escape", "path/child", "/absolute", ".", "..", "UPPER", "bad name"):
        error = json.loads(new(name, "--json", code=2))
        assert error["error"]["code"] == "invalid_application_name"
    sentinel = base / "already"
    sentinel.mkdir()
    (sentinel / "keep").write_text("existing")
    empty = base / "empty"
    empty.mkdir()
    partial = base / "partial"
    partial.mkdir()
    (partial / "README.md").write_text("interrupted")
    linked = base / "linked"
    linked.symlink_to(sentinel, target_is_directory=True)
    for path in (sentinel, empty, partial, linked):
        before = snapshot(path)
        error = json.loads(new(path.name, "--json", code=3))
        assert error["error"]["code"] == "destination_exists"
        assert snapshot(path) == before
    assert linked.is_symlink()

    def cap_writes():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (512, 512))

    failed = subprocess.run([generator, "limited", "--json"], cwd=base, env=env,
                            preexec_fn=cap_writes, text=True, capture_output=True, timeout=10)
    assert failed.returncode == 5, failed.stderr
    assert json.loads(failed.stdout)["error"]["code"] == "publication_interrupted"
    limited = base / "limited"
    assert limited.is_dir() and not (limited / ".framework-generated").exists()
    before = snapshot(limited)
    assert json.loads(new(limited.name, "--json", code=3))["error"]["code"] == "destination_exists"
    assert snapshot(limited) == before

    competitors = [subprocess.Popen([generator, "racing", "--json"], cwd=base, env=env,
                                    text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                   for _ in range(2)]
    try:
        for child in competitors:
            child.communicate(timeout=10)
        assert sorted(child.returncode for child in competitors) == [0, 3]
        assert (base / "racing/.framework-generated").is_file()
    finally:
        for child in competitors:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)

    made = json.loads(new("sample-notes", "--json"))
    assert made["ok"] and made["schema_version"] == 1
    app = base / "sample-notes"
    expected = {entry["path"]: hashlib.sha256(entry["content"].encode()).hexdigest()
                for entry in plan["files"]}
    assert snapshot(app) == expected
    check_starter_terms(app)
    lock = (app / "app-sample-notes.opam.locked").read_text()
    assert '"ocaml" {= "5.5.2"}' in lock and '"postgresql" {= "5.4.0+framework1"}' in lock
    before = snapshot(app)
    new(app.name, "--json", code=3)
    assert snapshot(app) == before
    return app


def installed(profile, *, generate_project=generate, qualify=None, extra_packages=(), source_root=ROOT, jobs=3):
    with tempfile.TemporaryDirectory(prefix="fw-generated-app-") as temp:
        work = Path(temp).resolve()
        stage = work / "stage"
        packages = [*PACKAGES, *extra_packages]
        env = dict(os.environ)
        env.pop("OCAMLPATH", None)
        env.pop("DUNE_BUILD_DIR", None)
        with tempfile.TemporaryDirectory(prefix=".skeleton-install-", dir=source_root) as build:
            options = ["--root", ".", "--build-dir", Path(build).name, "--profile", profile]
            run(["dune", "build", *options, "-j", str(jobs), *[p + ".install" for p in packages]], source_root, env)
            run(["dune", "install", *options, "--prefix", stage, *packages], source_root, env)
        env["OCAMLPATH"] = str(stage / "lib")
        env["PATH"] = str(stage / "bin") + os.pathsep + env["PATH"]
        runtime = Path(run(["ocamlfind", "query", "framework-db"], work, env).strip()).resolve()
        assert runtime.is_relative_to(stage)
        app = generate_project(stage / "bin/dsprout", work, env)
        (qualify or qualify_project)(app, env, profile)
        print(f"Installed {profile} scaffolder and generated application passed.")


def qualify_docs(exe, app, env):
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema
    contract = DiscoverySchema(json.loads((ROOT / "docs/docs-output-v1.schema.json").read_text()))
    with tempfile.TemporaryDirectory(prefix="fw-installed-docs-") as work:
        empty = Path(work)
        empty.chmod(0o500)
        try:
            def command(*args, code=0):
                result = json.loads(run([exe, *args, "--json"], empty, env, code))
                assert contract.accepts(result)
                return result

            manifest = json.loads(run([exe, "inspect", "--json"], empty, env))["data"]
            identity = manifest["application"]
            latest = manifest["migrations"][-1]
            verified = json.loads(run([exe, "verify", "--examples", "--expect-migration-version", latest["version"],
                                       "--expect-checksum", latest["checksum"], "--json"], empty, env))
            verify_contract = DiscoverySchema(json.loads((ROOT/"docs/verify-output-v1.schema.json").read_text()))
            assert verify_contract.accepts(verified)
            assert verified["data"] == {"application": identity, "examples": ["public_route", "typed_migration"],
                                        "migration": latest}
            descriptor, = (c for c in manifest["commands"] if c["name"] == "docs")
            assert descriptor == {"name":"docs","effect":"offline_read","json_output":True,"variants":[]}
            data = command("docs", "--app-version", identity["version"])["data"]
            assert data["application"] == identity
            migration = min((app / "database/migrations").glob("m[0-9]*.ml"))
            sections = {r["id"]:r["text"] for r in data["sections"]}
            examples = {r["id"]:r["source"] for r in data["examples"]}
            assert sections == {"conventions":(app/"AGENTS.md").read_text(), "workflow":(app/"README.md").read_text()}
            assert examples == {"public_route":(app/"routes/web_routes.ml").read_text(), "typed_migration":migration.read_text()}
            for topic in ("conventions", "workflow", "examples"):
                selected = command("docs", "--topic", topic)["data"]
                assert selected["sections"] == [row for row in data["sections"] if row["id"] == topic]
                assert selected["examples"] == (data["examples"] if topic == "examples" else [])
            assert command("docs", "--app-version", "unavailable", code=2)["error"]["code"] == "docs_version_unavailable"
            assert not list(empty.iterdir())
        finally:
            empty.chmod(0o700)


def qualify_catalog(exe, env, *, inspect_contract="inspect-output-v7"):
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema

    docs = {name: json.loads((ROOT / "docs" / (name + ".schema.json")).read_text())
            for name in STARTER_CONTRACTS}
    selectors = DiscoverySchema(docs["schema-output-v1"])
    unusable = dict(env, FRAMEWORK_ENV="environment-sentinel", FRAMEWORK_ASSET_ROOT="absent",
                    FRAMEWORK_DATABASE_URL="runtime-sentinel",
                    FRAMEWORK_MIGRATION_DATABASE_URL="migration-sentinel",
                    FRAMEWORK_ACCOUNTS_DATABASE_URL="account-sentinel",
                    FRAMEWORK_OWNER_NOTES_DATABASE_URL="owner-sentinel",
                    FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL="setup-sentinel")
    with tempfile.TemporaryDirectory(prefix="fw-installed-schema-") as work:
        empty = Path(work)
        empty.chmod(0o500)
        try:
            def command(*args, code=0):
                proc = subprocess.run([exe, *args, "--json"], cwd=empty, env=unusable,
                                      capture_output=True, text=True, timeout=10)
                assert (proc.returncode, proc.stderr) == (code, ""), (args, proc)
                assert proc.stdout.count("\n") == 1 and "sentinel" not in proc.stdout
                return json.loads(proc.stdout)

            catalog = command("schema")
            assert selectors.accepts(catalog)
            assert catalog["data"] == {"contracts": list(STARTER_CONTRACTS)}
            assert json.loads(run([exe, "schema"], empty, unusable)) == catalog["data"]
            contracts = {}
            for name in STARTER_CONTRACTS:
                response = command("schema", name)
                assert selectors.accepts(response)
                assert response["data"] == {"contract": name, "document": docs[name]}
                contracts[name] = DiscoverySchema(response["data"]["document"])

            for name in ("", "../verify-output-v1", "verify-output-v1\n", "x" * 1024,
                         "VERIFY-OUTPUT-V1", "docs-output-v2", "inspect-output-v10", "future-snapshot-v1"):
                response = command("schema", name, code=2)
                assert selectors.accepts(response)
                assert response["error"] == {"code": "unknown_contract", "message": "Unknown output schema"}
            proc = subprocess.run([exe, "schema", "cli-output-v1", "verify-output-v1", "--json"],
                                  cwd=empty, env=unusable, capture_output=True, text=True, timeout=10)
            assert proc.returncode == 124 and proc.stdout == "" and proc.stderr, proc
            assert "CONTRACT" in run([exe, "schema", "--help=plain"], empty, unusable)

            for operation, name in {
                "inspect": inspect_contract, "schema": "schema-output-v1",
                "docs": "docs-output-v1", "verify": "verify-output-v1",
                "migrate:snapshots": "migrate-snapshots-v1", "db:columns": "db-columns-v4",
                "make:migration:preview": "make-migration-output-v2",
            }.items():
                assert command("schema", "--operation", operation) == command("schema", name)
            assert command("schema", "--operation", "migrate") == command("schema", "migrate-output-v1")
            for operation in ("routes", "migrate:index", "migrate:plan", "queue:failed", "notes:create", "UNKNOWN"):
                error = command("schema", "--operation", operation, code=2)
                assert selectors.accepts(error) and error["error"]["code"] == "unknown_contract"
            for opts in (("verify-output-v1", "--operation", "verify"),
                         ("--operation", "inspect", "--operation", "schema")):
                proc = subprocess.run([exe, "schema", *opts, "--json"], cwd=empty, env=unusable,
                                      capture_output=True, text=True, timeout=10)
                assert proc.returncode == 124 and not proc.stdout and proc.stderr
            report = command("inspect")
            # capabilities --json: the compiled registry's admission rows,
            # one per inspected command, under hostile configuration in an
            # empty read-only directory.
            capabilities = command("capabilities")
            assert contracts["capabilities-output-v1"].accepts(capabilities), capabilities
            assert command("schema", "--operation", "capabilities") == command("schema", "capabilities-output-v1")
            assert [row["name"] for row in capabilities["data"]["commands"]] == \
                [entry["name"] for entry in report["data"]["commands"]]
            assert capabilities["data"]["application"] == report["data"]["application"]
            assert all(row["production"].get("class") != "external" for row in capabilities["data"]["commands"])
            assert run([exe, "capabilities", "--json"], empty, env).encode() == \
                (json.dumps(capabilities, separators=(",", ":")) + "\n").encode()
            command_entry = next(entry for entry in report["data"]["commands"] if entry["name"] == "schema")
            assert command_entry == {"name": "schema", "effect": "offline_read",
                                     "json_output": True, "variants": []}
            snapshots = command("migrate:snapshots")
            assert contracts["migrate-snapshots-v1"].accepts(snapshots)
            assert len(snapshots["data"]) == 1 and snapshots["data"][0]["matches_manifest"]
            latest = report["data"]["migrations"][-1]
            verification = command("verify", "--expect-migration-version", latest["version"],
                                   "--expect-checksum", latest["checksum"])
            assert verification["data"]["migration"] == latest
            migration_error = command("migrate:status", code=2)
            assert migration_error["error"]["code"] == "invalid_environment"
            preview = command("make:migration:preview", "schema_example",
                              "--migration-version", "20261206000001")
            job = command("make:job:preview", "check_catalog", "--job-version", "2")
            assert job["data"]["path"] == "app/jobs/job_check_catalog_v2.ml"
            for key, result in [(inspect_contract, report), ("verify-output-v1", verification),
                                ("make-job-output-v1", job),
                                ("migrate-output-v1", migration_error), ("make-migration-output-v1", preview),
                                ("schema-output-v1", catalog)]:
                assert contracts[key].accepts(result), result
                assert contracts["cli-output-v1"].accepts(result), result
            assert not list(empty.iterdir())
        finally:
            empty.chmod(0o700)


def qualify_numeric_routes(app, env, profile, previous, *, native=False):
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema

    routes = app / "routes/web_routes.ml"
    original = routes.read_text()
    jobs = app / "app/jobs/app_jobs.ml"
    original_jobs = jobs.read_text()
    assert original.count("H.create (page :: extra)") == 1
    additions = '''
          let url p = Result.get_ok (Framework_core.Safe_url.of_string p) in
          let numeric = Result.get_ok (H.public_numeric_get ~name:"items.show" ~prefix:(url "/items")
              ~parameter:"item_id" ~reason:"Public item") in
          let page_query = Result.get_ok (H.public_paged_get ~name:"items.pages" ~path:(url "/items")
              ~reason:"Public catalog" ~default_per_page:4) in
          let cursor_query = Result.get_ok (H.public_cursor_get ~name:"items.cursor" ~path:(url "/feed")
              ~reason:"Public feed") in
          let numeric = H.route_numeric numeric (fun () id -> H.text (Int64.to_string (H.Numeric_id.to_int64 id))) in
          let numbered = H.route page_query (fun () _ -> H.text "pages") in
          let cursor = H.route cursor_query (fun () _ -> H.text "feed") in
          Result.map_error (fun _ -> ()) (H.create (page :: numeric :: numbered :: cursor :: extra))
'''
    try:
        routes.write_text(original.replace("          Result.map_error (fun _ -> ()) (H.create (page :: extra))",
                                           additions))
        run(["dune", "build", "--profile", profile, "bootstrap/main.exe", "@runtest"], app, env)
        exe = app / "_build/default/bootstrap/main.exe"
        report = json.loads(run([exe, "inspect", "--json"], app.parent, env))
        contract = json.loads(run([exe, "schema", "inspect-output-v13", "--json"], app.parent, env))
        assert DiscoverySchema(contract["data"]["document"]).accepts(report), report
        assert report["data"]["manifest_version"] == 13
        assert report["data"]["commands"] == previous["commands"]
        entries = {entry["name"]: entry for entry in report["data"]["routes"]}
        assert entries["items.show"]["path"] == "/items/{item_id}"
        assert entries["items.pages"]["query"]["parameters"]["per_page"]["default"] == 4
        assert entries["items.cursor"]["query"]["kind"] == "keyset_cursor"
        if native:
            serve(env, exe, app, "/items/9223372036854775807", "9223372036854775807")
        slug_routes = additions.replace(
            "          Result.map_error (fun _ -> ()) (H.create (page :: numeric :: numbered :: cursor :: extra))",
            '''
          let module Group = H.Route_group in
          let stories = Result.get_ok (Group.make ~name:"stories" ~prefix:(url "/stories") ()) in
          let endpoint = Result.get_ok (Group.public_slug_get stories ~name:"show" ~prefix:(url "/")
            ~parameter:"story_slug" ~reason:"Public story") in
          let slug_route = H.route_slug endpoint (fun () value ->
            H.text (Framework_core.Safe_url.to_string (H.slug_link endpoint value))) in
          Result.map_error (fun _ -> ()) (H.create (page :: numeric :: numbered :: cursor :: slug_route :: extra))
''')
        routes.write_text(original.replace(
            "          Result.map_error (fun _ -> ()) (H.create (page :: extra))", slug_routes))
        run(["dune", "build", "--profile", profile, "bootstrap/main.exe", "@runtest"], app, env)
        slug_report = json.loads(run([exe, "inspect", "--json"], app.parent, env))
        slug_contract = json.loads(run([exe, "schema", "inspect-output-v15", "--json"], app.parent, env))
        assert DiscoverySchema(slug_contract["data"]["document"]).accepts(slug_report), slug_report
        assert slug_report["data"]["manifest_version"] == 15
        assert slug_report["data"]["commands"] == previous["commands"]
        slug_entries = {entry["name"]: entry for entry in slug_report["data"]["routes"]}
        assert slug_entries["items.show"] == entries["items.show"]
        assert slug_entries["stories.show"]["path"] == "/stories/{story_slug}"
        assert slug_entries["stories.show"]["path_parameter"] == {
            "name": "story_slug", "encoding": "canonical_lowercase_ascii_slug", "max_bytes": 64}
        if native:
            serve(env, exe, app, "/stories/first-story", "/stories/first-story")
        jobs.write_text('''module D = Queue_declaration
module B = Queue_bootstrap
let codec = Result.get_ok (D.Codec.enum [true, "yes"; false, "no"] ~equal:Bool.equal)
let scope = Result.get_ok (D.Uniqueness_scope.make "starter-private-scope")
let normal = Result.get_ok (D.declare ~name:"app.normal" ~version:1 ~codec)
let unique = Result.get_ok (D.declare_unique_job ~name:"app.unique" ~version:1 ~codec
  ~scope:(fun _ -> scope))
let registry = B.registry [B.Declare normal; B.Declare unique]
  [B.bind normal (fun _ _ -> B.Done); B.bind unique (fun _ _ -> B.Done)]
''')
        run(["dune", "build", "--profile", profile, "bootstrap/main.exe", "@runtest"], app, env)
        unique_bytes = run([exe, "inspect", "--json"], app.parent, env)
        unique_report = json.loads(unique_bytes)
        unique_contract = json.loads(run([exe, "schema", "inspect-output-v16", "--json"], app.parent, env))
        assert DiscoverySchema(unique_contract["data"]["document"]).accepts(unique_report), unique_report
        assert unique_report["data"]["manifest_version"] == 16
        assert unique_report["data"]["routes"] == slug_report["data"]["routes"]
        assert unique_report["data"]["commands"] == slug_report["data"]["commands"]
        assert {item["name"]: item["uniqueness"]["kind"] for item in unique_report["data"]["jobs"]} == {
            "app.normal": "none", "app.unique": "active_scope"
        }
        assert "starter-private-scope" not in unique_bytes
        jobs.write_text(jobs.read_text().replace('D.declare ~name:"app.normal"',
                                                 'D.declare_chain_job ~name:"app.step"'))
        run(["dune", "build", "--profile", profile, "bootstrap/main.exe", "@runtest"], app, env)
        chain_bytes = run([exe, "inspect", "--json"], app.parent, env)
        chain_report = json.loads(chain_bytes)
        contract = json.loads(run([exe, "schema", "inspect-output-v17", "--json"], app.parent, env))
        assert DiscoverySchema(contract["data"]["document"]).accepts(chain_report), chain_report
        assert chain_report["data"]["manifest_version"] == 17
        policies = {item["name"]: (item["chain_step"], item["uniqueness"]["kind"])
                    for item in chain_report["data"]["jobs"]}
        assert policies == {"app.step": (True, "none"), "app.unique": (False, "active_scope")}
        assert "starter-private-scope" not in chain_bytes
    finally:
        jobs.write_text(original_jobs)
        routes.write_text(original)


PINS = "policy-inputs.b2"


def pin_digest(path):
    return hashlib.blake2b(path.read_bytes(), digest_size=64).hexdigest()


BUILD_FILE_NAMES = ("dune", "dune-file", "dune-project")


def build_files(app):
    """Every `dune` file Dune 3.25 reads (it skips directories whose names start
    with "." or "_", including _build; the checks refuse symbolic links) and
    every file under tools/, the sources of the build-time programs."""
    found = []
    for directory, subdirectories, names in os.walk(app):
        tools = Path(directory).relative_to(app).parts[:1] == ("tools",)
        subdirectories[:] = sorted(name for name in subdirectories if tools or name[0] not in "._")
        found += [str((Path(directory) / name).relative_to(app)) for name in names if tools or name == "dune"]
    return found


def repin(app, *added):
    """Record reviewed build inputs, as an author does after reviewing a Dune edit:
    every listed path, every dune file of the tree and every tools/ source."""
    manifest = app / PINS
    paths = ({line.split("  ", 1)[1] for line in manifest.read_text().splitlines()}
             | set(added) | set(build_files(app)))
    manifest.write_text("".join(f"{pin_digest(app / path)}  {path}\n" for path in sorted(paths)))


def gate_env(app, env):
    """The source and context roots Dune exports to the generated gate action, and
    the fixed OCAMLPARAM the generated root dune file sets for every action."""
    return dict(env, DUNE_SOURCEROOT=str(app), INSIDE_DUNE=str(app / "_build/default"), OCAMLPARAM="_")


@contextmanager
def replaced(path, old, new):
    original = path.read_bytes()
    assert original.decode().count(old) == 1, (path, old)
    path.write_text(original.decode().replace(old, new))
    try:
        yield {}
    finally:
        path.write_bytes(original)


@contextmanager
def created(path, content):
    assert not path.exists(), path
    path.write_text(content)
    try:
        yield {}
    finally:
        path.unlink()


@contextmanager
def environment(**settings):
    yield {"env": settings}


@contextmanager
def repinned(app, edit):
    """Apply an edit and update its pin: the reviewed form of the same change."""
    manifest = app / PINS
    original = manifest.read_bytes()
    try:
        with edit as settings:
            repin(app)
            yield settings
    finally:
        manifest.write_bytes(original)


@contextmanager
def combined(*edits):
    with ExitStack() as stack:
        settings = {}
        for edit in edits:
            settings.update(stack.enter_context(edit))
        yield settings


def refusals(app, env, profile, cases):
    """Build each edited project and collect the cases that do not fail with their rule."""
    failures = []
    for name, rule, edit in cases:
        with edit() as settings:
            command = settings.get("command",
                                   ["dune", "build", "--profile", profile, settings.get("target", "./bootstrap/main.exe")])
            result = subprocess.run(
                command, cwd=settings.get("cwd", app), env=dict(env, **settings.get("env", {})),
                text=True, capture_output=True, timeout=600)
        if result.returncode == 0 or f"{rule}:" not in result.stderr:
            failures.append((name, rule, result.returncode, result.stderr[-1500:]))
        verdict = "refused" if result.returncode and (rule + ":") in result.stderr else "NOT REFUSED"
        print(f"{name}: expected {rule}, exit {result.returncode}, {verdict}", flush=True)
    return failures


# Each helper body is linked into the starter's view library and must fail
# its build with the named policy rule.
HELPER_BODIES = [
    ("callback-register", 'let render title = Callback.register "probe" title; title\n', "restricted-module"),
    ("filename-temp-dir", 'let render title = ignore (Filename.temp_dir "a" "b"); title\n', "restricted-value"),
    ("exit", 'let render title = if title = "" then exit 1 else title\n', "restricted-value"),
    ("default-uncaught-handler",
     'let render title = ignore Printexc.default_uncaught_exception_handler; title\n', "restricted-value"),
    ("camlinternal-oo", 'let render title = ignore (CamlinternalOO.create_table [||]); title\n',
     "restricted-module"),
    ("effect-handler",
     'let render title = match String.length title with _ -> title | effect _, _k -> title\n', "effect-handler"),
    ("gc-finalise", 'let render title = Gc.finalise ignore (ref title); title\n', "restricted-module"),
    ("bytes-create", 'let render title = Bytes.to_string (Bytes.create (String.length title))\n',
     "restricted-value"),
]

HARMLESS_HELPER = """module Unix = struct let label title = title end
module Obj = struct let magic title = title end
let open_in title = title
let system = lazy "system"
let render title = Obj.magic (Unix.label (open_in title)) ^ Lazy.force system
"""


def qualify_policy_helpers(app, env, profile):
    views = app / "resources/views"
    dune = views / "dune"
    page = views / "home_page.ml"
    helper = views / "additional_view.ml"
    interface = views / "additional_view.mli"
    manifest = app / PINS
    assert not helper.exists() and not interface.exists()
    original_dune = dune.read_text()
    original_page = page.read_text()
    original_manifest = manifest.read_bytes()
    build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]
    failures = []
    try:
        dune.write_text(original_dune.replace("(modules home_page)", "(modules home_page additional_view)"))
        page.write_text(original_page.replace("let render assets title =",
            "let render assets title =\n  let title = Additional_view.render title in"))
        interface.write_text("val render : string -> string\n")
        helper.write_text("let render title = title\n")
        # Registering a module edits a pinned Dune file: the build is refused
        # until the reviewed edit's digest is recorded.
        failures += refusals(app, env, profile, [("unpinned-registration", "build-input-pin", lambda: environment())])
        repin(app)
        run(build, app, env)

        compiled_views = app / "_build/default/resources/views"
        view_cmi = Path(run(["ocamlfind", "query", "framework-view"], app, env).strip()) / "framework_view.cmi"
        compiler = shutil.which("ocamlc", path=env["PATH"])
        assert compiler
        verifier = ["framework-policy", "--library", "app_views", "--build-root", "../..",
                    "--compiler", compiler, view_cmi]
        verifier_env = gate_env(app, env)
        run(verifier, compiled_views, verifier_env)

        byte = compiled_views / ".app_views.objs/byte"
        native = compiled_views / ".app_views.objs/native"
        cases = [
            (native / "additional_view.cmx", None, "native-object-membership"),
            (byte / "additional_view.cmti", None, "annotation-membership"),
            (byte / "additional_view.cmt", byte / "home_page.cmt", "annotation-unit"),
            (native / "additional_view.cmx", native / "home_page.cmx", "native-object-unit"),
            (native / "additional_view.o", native / "home_page.o", "native-archive-payload"),
            (compiled_views / "app_views.a", app / "_build/default/routes/app_routes.a",
             "native-archive-payload"),
        ]
        for artifact, replacement, diagnostic in cases:
            # Keep the original outside the object directories, which must
            # hold exactly the compiler's files.
            saved = app.parent / f"saved-{artifact.parent.name}-{artifact.name}"
            artifact.rename(saved)
            try:
                if replacement is not None:
                    artifact.write_bytes(replacement.read_bytes())
                rejected = subprocess.run(verifier, cwd=compiled_views, env=verifier_env, text=True,
                                          capture_output=True, timeout=20)
                assert rejected.returncode == 1 and diagnostic in rejected.stderr, (
                    artifact.name, rejected.returncode, rejected.stderr)
            finally:
                artifact.unlink(missing_ok=True)
                saved.rename(artifact)

        # An interface that is not a library member (for example a copied
        # third-party .cmi) must not appear in the byte directory: the gate
        # passes exactly the member units as policy siblings.
        for extra in (byte / "fmt.cmi", byte / "framework_view.cmi"):
            extra.write_bytes(view_cmi.read_bytes())
            try:
                rejected = subprocess.run(verifier, cwd=compiled_views, env=verifier_env, text=True,
                                          capture_output=True, timeout=20)
                assert rejected.returncode == 1 and "interface-membership" in rejected.stderr, (
                    extra.name, rejected.returncode, rejected.stderr)
            finally:
                extra.unlink(missing_ok=True)

        # The gate requires exactly the OCAMLPARAM value the generated root
        # dune file fixes for every action; any other value, or none, is refused.
        for value in (None, "", "_,unsafe=1", "unsafe=1", "_,"):
            settings = dict(verifier_env)
            if value is None:
                settings.pop("OCAMLPARAM")
            else:
                settings["OCAMLPARAM"] = value
            rejected = subprocess.run(verifier, cwd=compiled_views, env=settings, text=True,
                                      capture_output=True, timeout=20)
            if rejected.returncode != 1 or "ocamlparam:" not in rejected.stderr:
                failures.append((f"direct-ocamlparam-{value!r}", "ocamlparam", rejected.returncode,
                                 rejected.stderr[-1500:]))

        # The native object directory holds exactly each member's .cmx and .o.
        # Dune leaves a member's .cmt there only right after a native compile,
        # so exactly that file is optional; anything else is refused.
        stale = native / "home_page.cmt"
        stale_existed = stale.exists()
        if not stale_existed:
            stale.write_bytes((byte / "home_page.cmt").read_bytes())
        try:
            run(verifier, compiled_views, verifier_env)
        finally:
            if not stale_existed:
                stale.unlink()
        for name, content in [("dropped.txt", b"extra"), ("home_page.cmti", (byte / "home_page.cmt").read_bytes()),
                              ("fmt.cmi", view_cmi.read_bytes()), ("framework_view.cmt", b"\0"),
                              ("stray.cmx", (native / "home_page.cmx").read_bytes()),
                              (".hidden", b"")]:
            extra = native / name
            assert not extra.exists()
            extra.write_bytes(content)
            try:
                rejected = subprocess.run(verifier, cwd=compiled_views, env=verifier_env, text=True,
                                          capture_output=True, timeout=20)
                if rejected.returncode != 1 or "native-object-membership" not in rejected.stderr:
                    failures.append(("native-dir-" + name, "native-object-membership", rejected.returncode,
                                     rejected.stderr[-1500:]))
            finally:
                extra.unlink()

        mirrored = compiled_views / helper.name
        saved_source = mirrored.with_suffix(".saved")
        mirrored.rename(saved_source)
        try:
            mirrored.write_text('let render title = title ^ " changed"\n')
            rejected = subprocess.run(verifier, cwd=compiled_views, env=verifier_env, text=True,
                                      capture_output=True, timeout=20)
            assert rejected.returncode == 1 and "annotation-source" in rejected.stderr, rejected.stderr
        finally:
            mirrored.unlink(missing_ok=True)
            saved_source.rename(mirrored)

        helper.write_text('let render title = ignore (Sys.getenv_opt "FRAMEWORK_POLICY_PROBE"); title\n')
        rejected = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=30)
        assert rejected.returncode and "additional_view.ml" in rejected.stderr and "restricted-module" in rejected.stderr, (
            "linked ordinary helper escaped the policy gate", rejected.returncode, rejected.stderr)

        def body(source):
            return lambda: replaced(helper, helper.read_text(), source)
        failures += refusals(app, env, profile, [(name, rule, body(source)) for name, source, rule in HELPER_BODIES])

        # Positive control: harmless local names that shadow restricted ones.
        helper.write_text(HARMLESS_HELPER)
        run(build, app, env)

        # An ordinary unit named like a restricted unit is refused by name.
        failures += refusals(app, env, profile, [("reserved-admission", "reserved-module-name", lambda: repinned(app, combined(
            replaced(dune, "(modules home_page additional_view)", "(modules home_page additional_view admission)"),
            created(views / "admission.ml", 'let label = "admission"\n'))))])
    finally:
        helper.unlink(missing_ok=True)
        interface.unlink(missing_ok=True)
        page.write_text(original_page)
        dune.write_text(original_dune)
        manifest.write_bytes(original_manifest)
    run(build, app, env)
    assert not failures, failures


def qualify_unclassified_dependency(app, env, profile):
    foreign = app / "unclassified"
    foreign.mkdir()
    declaration = foreign / "dune"
    helper = foreign / "extra_render.ml"
    routes = app / "routes/dune"
    manifest = app / PINS
    original = routes.read_text()
    original_manifest = manifest.read_bytes()
    failures = []
    try:
        declaration.write_text("(library (name unclassified_render) (wrapped false) (modules extra_render))\n")
        helper.write_text("let label title = title\n")
        routes.write_text(original.replace("(libraries app_views ", "(libraries app_views unclassified_render "))
        build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]
        # The unreviewed edit fails on its pin; once its digest is recorded the
        # unclassified library itself is still refused.
        failures += refusals(app, env, profile, [("unpinned-dependency", "build-input-pin", lambda: environment())])
        repin(app)
        rejected = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=30)
        assert rejected.returncode and "ordinary-dependency" in rejected.stderr, rejected.stderr
    finally:
        routes.write_text(original)
        manifest.write_bytes(original_manifest)
        declaration.unlink()
        helper.unlink()
        foreign.rmdir()
    assert not failures, failures


def qualify_native_inputs(app, env, profile):
    """Edits that change native compilation outside the reviewed inputs fail the build."""
    views = app / "resources/views"
    dune = views / "dune"
    library = "(name app_views)"
    work = app.parent
    package = "app-" + app.name
    build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]

    def stanza(field):
        return replaced(dune, library, library + "\n " + field)

    preprocessor = work / "native-only-pp.sh"
    preprocessor.write_text("#!/bin/sh\ncat \"$1\"\nprintf '\\nlet () = ignore Stdlib.Lexing.dummy_pos\\n'\n")
    preprocessor.chmod(0o755)
    native_pp = f"(ocamlopt_flags (:standard -pp {preprocessor}))"
    # A native-only preprocessor that adds an external primitive and no import.
    external_preprocessor = work / "native-only-external-pp.sh"
    external_preprocessor.write_text(
        "#!/bin/sh\ncat \"$1\"\nprintf '\\nexternal probe_exit : int -> unit = \"caml_sys_exit\"\\n"
        "let probe_gate = ref 0\\nlet () = if !probe_gate = 42 then probe_exit 7\\n'\n")
    external_preprocessor.chmod(0o755)
    native_external_pp = f"(ocamlopt_flags (:standard -pp {external_preprocessor}))"
    workspace_file = work / "alternate-dune-workspace"
    workspace_file.write_text("(lang dune 3.20)\n")

    def unpinned(path):
        # Drop one pin line without any other edit: the generator's fixed set
        # of pinned inputs is required, not only the gate's own library.
        manifest = app / PINS
        kept = [line for line in manifest.read_text().splitlines(keepends=True)
                if not line.endswith(f"  {path}\n")]
        assert len(kept) + 1 == len(manifest.read_text().splitlines()), path
        return replaced(manifest, manifest.read_text(), "".join(kept))

    @contextmanager
    def ancestor_workspace():
        # A disposable tree: the copied application below an owned directory
        # whose dune-workspace makes it the Dune root.
        outer = work / "ancestor-workspace"
        outer.mkdir()
        try:
            shutil.copytree(app, outer / "nested" / app.name, ignore=shutil.ignore_patterns("_build"))
            (outer / "dune-workspace").write_text("(lang dune 3.20)\n")
            yield {"cwd": outer / "nested" / app.name, "target": "./resources/views/policy.checked"}
        finally:
            shutil.rmtree(outer)

    @contextmanager
    def parked_build():
        # Keep the current build directory outside the tree and restore it.
        parked = work / "parked-build"
        assert not parked.exists()
        (app / "_build").rename(parked)
        try:
            yield
        finally:
            shutil.rmtree(app / "_build", ignore_errors=True)
            parked.rename(app / "_build")

    def views_unsafe_without_inputs():
        # One library's dune file drops the pins from its own gate and adds a
        # native-only flag. The other gate depends on every dune file.
        return combined(stanza("(ocamlopt_flags (:standard -unsafe))"), replaced(dune, " --inputs %{inputs}", ""))

    @contextmanager
    def cached_from_clean(edit):
        # A good build fills an isolated Dune cache; the edited build then
        # starts from an empty build directory with that cache enabled.
        cache = work / "isolated-dune-cache"
        settings = {"DUNE_CACHE": "enabled", "DUNE_CACHE_ROOT": str(cache)}
        with parked_build():
            try:
                run(build, app, dict(env, **settings))
                shutil.rmtree(app / "_build")
                with edit as extra:
                    yield dict(extra, env=settings)
            finally:
                shutil.rmtree(cache, ignore_errors=True)

    link_deps = " (link_deps ../resources/views/policy.checked ../routes/policy.checked)\n"

    def unbound(**settings):
        # Remove the executable's gate binding and change native flags unreviewed.
        @contextmanager
        def edit():
            try:
                with combined(replaced(app / "bootstrap/dune", link_deps, ""),
                              stanza("(ocamlopt_flags (:standard -unsafe))")):
                    yield settings
            finally:
                # dune build -p promotes the package's .install file to the root.
                (app / (package + ".install")).unlink(missing_ok=True)
        return edit

    def unbound_bootstrap(**settings):
        # One bootstrap/dune edit removes both executable-side gate requests:
        # link_deps and the app_config library (whose project_identity module
        # is copied into bootstrap/). The views flags change unreviewed. The
        # root dune file binds the package's install to the gates.
        @contextmanager
        def edit():
            identity = app / "bootstrap/project_identity.ml"
            try:
                with combined(replaced(app / "bootstrap/dune", link_deps, ""),
                              replaced(app / "bootstrap/dune", "(libraries app_config ", "(libraries "),
                              replaced(app / "bootstrap/dune", " (modules main ", " (modules main project_identity "),
                              created(identity, (app / "config/project_identity.ml").read_text()),
                              stanza("(ocamlopt_flags (:standard -unsafe))")):
                    yield settings
            finally:
                (app / (package + ".install")).unlink(missing_ok=True)
        return edit

    @contextmanager
    def shadowed_facade():
        # A nested project in the tree provides a local framework-view that
        # shadows the installed facade without editing any pinned file.
        vendor = app / "vendor"
        vendor.mkdir()
        try:
            (vendor / "dune-project").write_text("(lang dune 3.20)\n(name shadow)\n")
            (vendor / "framework-view.opam").write_text('opam-version: "2.0"\n')
            (vendor / "dune").write_text("(library (name framework_view) (public_name framework-view))\n")
            (vendor / "framework_view.ml").write_text("""module View = struct
  let text value = value
  let h1 items = String.concat "" items
  let p = h1
  let page ~title ?assets:_ body = String.concat "" (title :: body)
end
""")
            yield {"target": "./resources/views/policy.checked"}
        finally:
            shutil.rmtree(vendor)

    cases = [
        # Run first, right after a good build: an incremental build reruns
        # every gate when any dune file changes.
        ("incremental-views-without-inputs", "build-input-pin", views_unsafe_without_inputs),
        ("cached-views-without-inputs", "build-input-pin", lambda: cached_from_clean(views_unsafe_without_inputs())),
        ("ocamlopt-unsafe", "build-input-pin", lambda: stanza("(ocamlopt_flags (:standard -unsafe))")),
        ("native-only-pp", "build-input-pin", lambda: stanza(native_pp)),
        ("native-only-pp-import-repinned", "native-imports", lambda: repinned(app, stanza(native_pp))),
        ("foreign-stubs", "build-input-pin", lambda: combined(
            stanza("(foreign_stubs (language c) (names view_stub))"),
            created(views / "view_stub.c", "int view_stub(void) { return 0; }\n"))),
        ("library-flags-cclib", "build-input-pin", lambda: stanza("(library_flags (-cclib -lm))")),
        ("warning-8-disabled", "build-input-pin", lambda: stanza("(flags (:standard -w -8))")),
        ("forbidden-library", "build-input-pin",
         lambda: replaced(dune, "(libraries framework-view)", "(libraries framework-view unix)")),
        ("root-dune", "build-input-pin",
         lambda: replaced(app / "dune", "-warn-error +8+74", "-warn-error +8+74 -unsafe")),
        ("root-dune-ocamlparam", "ocamlparam",
         lambda: replaced(app / "dune", "(OCAMLPARAM _)", "(OCAMLPARAM _,unsafe=1)")),
        ("dune-project", "build-input-pin", lambda: replaced(
            app / "dune-project", "(implicit_transitive_deps false)\n",
            "(implicit_transitive_deps false)\n; edited\n")),
        ("pin-removed", "build-input-pin", lambda: unpinned("resources/views/dune")),
        ("pin-removed-bootstrap", "build-input-pin", lambda: unpinned("bootstrap/dune")),
        ("pin-removed-config", "build-input-pin", lambda: unpinned("config/dune")),
        ("bootstrap-dune", "build-input-pin", lambda: replaced(
            app / "bootstrap/dune", " (name main)\n", " (name main)\n (ocamlopt_flags (:standard -unsafe))\n")),
        ("config-dune", "build-input-pin", lambda: replaced(
            app / "config/dune", "(name app_config)", "(name app_config) (ocamlopt_flags (:standard -unsafe))")),
        ("unbound-executable", "build-input-pin", unbound()),
        ("unbound-install", "build-input-pin", unbound(target=package + ".install")),
        ("unbound-package", "build-input-pin", unbound(command=["dune", "build", "-p", package])),
        ("unbound-bootstrap-install", "build-input-pin", unbound_bootstrap(target=package + ".install")),
        ("unbound-bootstrap-install-alias", "build-input-pin", unbound_bootstrap(target="@install")),
        ("unbound-bootstrap-default", "build-input-pin", unbound_bootstrap(target="@default")),
        ("unbound-bootstrap-package", "build-input-pin",
         unbound_bootstrap(command=["dune", "build", "-p", package])),
        ("root-opam-added", "build-input-pin", lambda: created(app / "shadow.opam", 'opam-version: "2.0"\n')),
        ("root-opam-edited", "build-input-pin", lambda: replaced(
            app / (package + ".opam"), "Typed OCaml development application", "Edited application")),
        ("shadowed-facade", "allowed-location", shadowed_facade),
        ("intermediate-dune", "intermediate-dune",
         lambda: created(app / "resources/dune", "(env (_ (ocamlopt_flags (:standard -unsafe))))\n")),
        ("app-dune-workspace", "dune-workspace", lambda: created(app / "dune-workspace", "(lang dune 3.20)\n")),
        ("ancestor-dune-workspace", "dune-workspace", ancestor_workspace),
        ("dune-workspace-variable", "dune-workspace-variable",
         lambda: environment(DUNE_WORKSPACE=str(workspace_file))),
    ]

    def native_digests():
        built = app / "_build/default"
        return {str(path.relative_to(built)): hashlib.sha256(path.read_bytes()).hexdigest()
                for directory in ("resources/views/.app_views.objs/native", "routes/.app_routes.objs/native")
                for path in sorted((built / directory).iterdir()) if path.suffix in (".o", ".cmx")}

    poison = "_,unsafe=1,g=0"
    failures = []
    try:
        run(build, app, env)
        clean = native_digests()
        failures += refusals(app, env, profile, cases)
        # The generated root dune file fixes OCAMLPARAM for every action, so an
        # external value changes neither the compiled objects nor the gate.
        # From an empty build directory, without the cache:
        for value in (poison, "unsafe=1", "", "_,"):
            with parked_build():
                result = subprocess.run([*build, "--cache=disabled"], cwd=app, env=dict(env, OCAMLPARAM=value),
                                        text=True, capture_output=True, timeout=600)
                verdict = result.returncode == 0 and native_digests() == clean
            print(f"ocamlparam {value!r}: exit {result.returncode}, {'neutral' if verdict else 'NOT NEUTRAL'}",
                  flush=True)
            if not verdict:
                failures.append((f"ocamlparam-{value!r}", "neutral", result.returncode, result.stderr[-1500:]))
        # Dune does not key compilations on OCAMLPARAM: a native-only build
        # with a poisoned value followed by a build without it must not reuse
        # poisoned objects.
        targets = [str(Path(directory) / name) for directory, name in (
            ("resources/views/.app_views.objs/native", "home_page.cmx"),
            ("routes/.app_routes.objs/native", "web_routes.cmx"))]
        with parked_build():
            poisoned = subprocess.run(["dune", "build", "--profile", profile, "--cache=disabled", *targets],
                                      cwd=app, env=dict(env, OCAMLPARAM=poison), text=True, capture_output=True,
                                      timeout=600)
            unset = {key: value for key, value in env.items() if key != "OCAMLPARAM"}
            result = subprocess.run([*build, "--cache=disabled"], cwd=app, env=unset, text=True,
                                    capture_output=True, timeout=600)
            verdict = poisoned.returncode == 0 and result.returncode == 0 and native_digests() == clean
        print(f"ocamlparam-across-builds: exit {poisoned.returncode}/{result.returncode}, "
              f"{'neutral' if verdict else 'NOT NEUTRAL'}", flush=True)
        if not verdict:
            failures.append(("ocamlparam-across-builds", "neutral", result.returncode,
                             poisoned.stderr[-800:] + result.stderr[-800:]))
        # Dune reads only a directory entry named exactly "dune". On a
        # case-insensitive file system another spelling is ignored by Dune,
        # so the gate accepts it on every build, fresh or incremental. -unsafe
        # does not change these objects, so the flags Dune applies are read
        # with dune printenv, against the exact name as a control (which the
        # gate refuses, the intermediate-dune row).
        def unsafe_flags():
            shown = subprocess.run(["dune", "printenv", "--profile", profile, "resources/views"], cwd=app, env=env,
                                   text=True, capture_output=True, timeout=600)
            assert shown.returncode == 0, shown.stderr[-800:]
            return "-unsafe" in shown.stdout
        stanza_text = "(env (_ (ocamlopt_flags (:standard -unsafe))))\n"
        with created(app / "resources/dune", stanza_text):
            control = unsafe_flags()
        spelled = app / "resources/Dune"
        spelled.write_text(stanza_text)
        try:
            insensitive = (app / "resources/dune").exists()
            applied = unsafe_flags()
            outcomes = []
            for fresh in (False, True):
                with (parked_build() if fresh else nullcontext()):
                    result = subprocess.run([*build, "--cache=disabled"], cwd=app, env=env, text=True,
                                            capture_output=True, timeout=600)
                    outcomes.append((result.returncode, native_digests() == clean, result.stderr[-800:]))
        finally:
            spelled.unlink()
        verdict = control and not applied and all(code == 0 and same for code, same, _ in outcomes)
        print(f"intermediate-dune-case (case-insensitive={insensitive}): exact name applies -unsafe={control}, "
              f"Dune applies -unsafe={applied}, exits {[code for code, _, _ in outcomes]}, "
              f"{'accepted' if verdict else 'INCONSISTENT'}", flush=True)
        if not verdict:
            failures.append(("intermediate-dune-case", "accepted", (control, applied, outcomes), ""))
        # Documented residual: Dune does not include (env-vars ...) values in
        # compile rule keys. A transient, unreviewed root dune edit poisons a
        # native-only build; after reverting it the reviewed tree reuses the
        # poisoned objects and every gate passes. Deliverable builds start from
        # a fresh checkout with an empty _build and the cache disabled.
        with parked_build():
            with replaced(app / "dune", "(OCAMLPARAM _)", f"(OCAMLPARAM {poison})"):
                transient = subprocess.run(["dune", "build", "--profile", profile, "--cache=disabled", *targets],
                                           cwd=app, env=env, text=True, capture_output=True, timeout=600)
            result = subprocess.run([*build, "--cache=disabled"], cwd=app, env=env, text=True,
                                    capture_output=True, timeout=600)
            reused = native_digests() != clean
        print(f"ocamlparam-transient-root-dune (documented residual): exit "
              f"{transient.returncode}/{result.returncode}, poisoned objects reused={reused}", flush=True)
        assert transient.returncode == 0 and result.returncode == 0, transient.stderr[-800:] + result.stderr[-800:]
        # In dev the poisoned objects differ visibly (g=0); release has no -g.
        assert reused or profile != "dev", "expected the documented reuse of poisoned objects"
        # Documented residual: the bare executable target is bound to the
        # gates only through the pinned bootstrap/dune, so one unreviewed edit
        # of that file builds it without running a gate (the install is bound
        # by the root dune file, rows unbound-bootstrap-*).
        with unbound_bootstrap()():
            residual = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=600)
        print(f"unbound-bootstrap-executable (documented residual): exit {residual.returncode}", flush=True)
        assert residual.returncode == 0, residual.stderr[-1500:]
        # Documented residual: a reviewed and repinned native-only -pp that
        # adds an external primitive but no import is caught only by review.
        with repinned(app, stanza(native_external_pp)):
            residual = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=600)
        print(f"native-only-pp-external-repinned (documented residual): exit {residual.returncode}", flush=True)
        assert residual.returncode == 0, residual.stderr[-1500:]
    finally:
        preprocessor.unlink()
        external_preprocessor.unlink()
        workspace_file.unlink()
    run(build, app, env)
    assert not failures, failures


def qualify_out_of_band(app, env, profile):
    """The deliverable procedure: framework-policy verify-inputs outside Dune, the
    printed fresh build, then verify-inputs --after-build, in disposable copies."""
    package = "app-" + app.name
    work = app.parent / "deliverable"
    clean = {key: value for key, value in env.items()
             if key not in ("OCAMLPARAM", "INSIDE_DUNE") and not key.startswith("DUNE_")}
    deliverable = ["dune", "build", "-p", package, "--cache=disabled"]

    def fresh_copy(parent):
        target = parent / app.name
        shutil.rmtree(target, ignore_errors=True)
        shutil.copytree(app, target, ignore=shutil.ignore_patterns("_build", "*.install"))
        return target

    def verify(tree, *args, settings=None, cwd=None):
        return subprocess.run(["framework-policy", "verify-inputs", *args], cwd=cwd or tree,
                              env=dict(clean, **(settings or {})), text=True, capture_output=True, timeout=600)

    def refused(name, result, rule, path=None):
        expected = f"{rule}: {path}\n" if path else f"{rule}:"
        verdict = result.returncode == 1 and expected in result.stderr
        print(f"verify-inputs {name}: expected {rule}, exit {result.returncode}, "
              f"{'refused' if verdict else 'NOT REFUSED'}", flush=True)
        return [] if verdict else [(name, rule, result.returncode, result.stderr[-800:])]

    def unpinned_views():
        dune = tree / "resources/views/dune"
        dune.write_text(dune.read_text().replace("(name app_views)",
                                                 "(name app_views)\n (ocamlopt_flags (:standard -unsafe))"))

    def fake_workspace(name):
        fake = tree / "tools/fake/framework-policy"
        fake.parent.mkdir()
        fake.write_text("#!/bin/sh\necho ok\n")
        fake.chmod(0o755)
        (tree / name).write_text(
            "(lang dune 3.20)\n(env (_ (binaries (tools/fake/framework-policy as framework-policy))))\n")

    failures = []
    work.mkdir()
    try:
        tree = fresh_copy(work)
        accepted = verify(tree)
        assert accepted.returncode == 0, accepted.stderr
        lines = accepted.stdout.splitlines()
        assert lines[0] == "ok", lines
        assert lines[1] == f"Build: (cd '{tree}' && dune build -p {package} --cache=disabled)", lines
        assert lines[2] == f"Then: framework-policy verify-inputs --after-build --root '{tree}'", lines
        # Input refusals before the build, each in a fresh copy.
        edits = [
            ("removed-pin", "build-input-pin", lambda t: (t / PINS).write_text(
                "".join(line for line in (t / PINS).read_text().splitlines(keepends=True)
                        if not line.endswith("  routes/dune\n"))), {}),
            ("edited-pinned-file", "build-input-pin",
             lambda t: (t / "config/dune").write_text((t / "config/dune").read_text() + "; edited\n"), {}),
            ("ocamlparam-fixed-value", "ocamlparam", None, {"OCAMLPARAM": "_"}),
            ("ocamlparam-empty", "ocamlparam", None, {"OCAMLPARAM": ""}),
            ("dune-workspace-variable", "dune-workspace-variable", None, {"DUNE_WORKSPACE": os.devnull}),
            ("dune-build-dir", "dune-environment", None, {"DUNE_BUILD_DIR": str(work / "elsewhere")}),
            ("stale-build", "stale-build", lambda t: (t / "_build").mkdir(), {}),
            ("intermediate-dune", "intermediate-dune",
             lambda t: (t / "resources/dune").write_text("(env (_ (ocamlopt_flags (:standard -unsafe))))\n"), {}),
            ("intermediate-dune-project", "intermediate-dune",
             lambda t: (t / "resources/dune-project").write_text("(lang dune 3.20)\n"), {}),
            ("dune-lock", "dune-lock", lambda t: (t / "dune.lock").mkdir(), {}),
            ("root-dune-workspace", "dune-workspace",
             lambda t: (t / "dune-workspace").write_text("(lang dune 3.20)\n"), {}),
            ("root-dune-workspace-case", "dune-workspace",
             lambda t: (t / "Dune-workspace").write_text("(lang dune 3.20)\n"), {}),
            ("checker-not-on-path", "checker-path", None,
             {"PATH": os.pathsep.join(entry for entry in env["PATH"].split(os.pathsep)
                                      if not (Path(entry) / "framework-policy").exists())}),
        ]
        for name, rule, edit, settings in edits:
            tree = fresh_copy(work)
            if edit:
                edit(tree)
            if name == "checker-not-on-path":
                command = shutil.which("framework-policy", path=env["PATH"])
                result = subprocess.run([command, "verify-inputs"], cwd=tree, env=dict(clean, **settings),
                                        text=True, capture_output=True, timeout=600)
            else:
                result = verify(tree, settings=settings)
            failures += refused(name, result, rule)
        # An exact (and any other spelling of) dune-workspace in an ancestor.
        for spelling in ("dune-workspace", "DUNE-WORKSPACE"):
            outer = work / "ancestor"
            (outer / "nested").mkdir(parents=True)
            try:
                tree = fresh_copy(outer / "nested")
                (outer / spelling).write_text("(lang dune 3.20)\n")
                failures += refused(f"ancestor-{spelling}", verify(tree), "dune-workspace")
            finally:
                shutil.rmtree(outer)
        # W1/W2: Dune looks up the lowercase workspace path. Only a spelling
        # that resolves through that path replaces the in-build checker.
        # The independent verifier must refuse both spellings on every host.
        for spelling in ("dune-workspace", "Dune-workspace"):
            tree = fresh_copy(work)
            fake_workspace(spelling)
            loaded_by_dune = (tree / "dune-workspace").is_file()
            unpinned_views()
            failures += refused(f"{spelling}-replaces-checker-before", verify(tree), "dune-workspace")
            residual = subprocess.run(deliverable, cwd=tree, env=clean, text=True, capture_output=True, timeout=600)
            if loaded_by_dune:
                print(f"{spelling}-replaces-checker (documented in-Dune residual): exit {residual.returncode}",
                      flush=True)
                assert residual.returncode == 0, residual.stderr[-1500:]
            else:
                failures += refused(f"{spelling}-in-dune", residual, "dune-workspace", "dune-workspace")
            failures += refused(f"{spelling}-replaces-checker-after", verify(tree, "--after-build"),
                                "dune-workspace")
        # W3: any unpinned build file can run code during the build: a local
        # public executable named framework-policy replaces the checker for
        # every gate (and can rewrite the artifacts the rerun after the build
        # reads), a rule action can do the same. Every Dune build file in the
        # tree must be pinned, so verify-inputs refuses them before the build.
        fake_checker = (f"(executable (name fakepol) (modules fakepol) (public_name framework-policy)"
                        f" (package {package}))\n")

        def local_checker(t):
            (t / "tools/dune").write_text((t / "tools/dune").read_text() + fake_checker)
            (t / "tools/fakepol.ml").write_text('let () = print_endline "ok"\n')

        def unpin(t, path):
            # Drop the generated pin of an edited build file.
            lines = (t / PINS).read_text().splitlines(keepends=True)
            kept = [line for line in lines if not line.endswith(f"  {path}\n")]
            assert len(kept) + 1 == len(lines), path
            (t / PINS).write_text("".join(kept))

        def rule_in_jobs(t):
            (t / "app/jobs/dune").write_text((t / "app/jobs/dune").read_text() + rule_action)
            unpin(t, "app/jobs/dune")

        outside = work / "outside"
        outside.mkdir()
        (outside / "dune").write_text("(rule (target probe.txt) (action (system \"echo probe > probe.txt\")))\n")
        rule_action = "(rule (target probe.txt) (action (system \"echo probe > probe.txt\")))\n"
        # Every generated build file is pinned, so editing one is refused
        # (build-input-pin); dropping its pin too leaves it unpinned.
        tree = fresh_copy(work)
        local_checker(tree)
        failures += refused("local-executable-pinned-file-edited", verify(tree), "build-input-pin", "tools/dune")
        unpinned_build_files = [
            ("local-executable-replaces-checker", "tools/dune",
             lambda t: (local_checker(t), unpin(t, "tools/dune"))),
            ("unpinned-rule-action", "app/jobs/dune", rule_in_jobs),
            ("unpinned-new-directory", "probe/dune",
             lambda t: ((t / "probe").mkdir(), (t / "probe/dune").write_text(rule_action))),
            ("unpinned-dune-file", "app/jobs/dune-file",
             lambda t: (t / "app/jobs/dune-file").write_text(rule_action)),
            ("unpinned-nested-dune-project", "app/jobs/dune-project",
             lambda t: (t / "app/jobs/dune-project").write_text("(lang dune 3.20)\n")),
        ]
        for name, path, edit in unpinned_build_files:
            tree = fresh_copy(work)
            edit(tree)
            failures += refused(name, verify(tree), "unpinned-build-file", path)
        # Any symbolic link Dune would read is refused before the build: Dune
        # follows it, and one through _build (which Dune creates first)
        # dangles until the build starts.
        def hidden_checker(t):
            (t / "_hidden").mkdir()
            (t / "_hidden/dune").write_text(fake_checker)
            (t / "_hidden/fakepol.ml").write_text('let () = print_endline "ok"\n')

        symlinks = [
            ("symlinked-directory", "linked", lambda t: (t / "linked").symlink_to(outside)),
            ("dangling-symlink-through-build", "gen",
             lambda t: (hidden_checker(t), (t / "gen").symlink_to("_build/../_hidden"))),
            ("dangling-absolute-symlink-through-build", "gen",
             lambda t: (hidden_checker(t), (t / "gen").symlink_to(t / "_build/../_hidden"))),
            ("symlinked-nested-directory", "app/jobs/extra",
             lambda t: (t / "app/jobs/extra").symlink_to(outside)),
            ("symlinked-source-file", "routes/extra.ml",
             lambda t: (t / "routes/extra.ml").symlink_to(t / "routes/web_routes.ml")),
            ("symlinked-pinned-build-file", "config/dune",
             lambda t: ((t / "config/dune").rename(t / "config.dune"),
                        (t / "config/dune").symlink_to("../config.dune"))),
            ("dangling-symlink", "missing", lambda t: (t / "missing").symlink_to("nowhere")),
        ]
        for name, path, edit in symlinks:
            tree = fresh_copy(work)
            edit(tree)
            failures += refused(name, verify(tree), "symlink", path)
        # Pins are matched by exact directory listing: a case-insensitive file
        # system opens "bootstrap/Dune" for the pinned "bootstrap/dune", which
        # Dune does not read.
        tree = fresh_copy(work)
        (tree / "bootstrap/dune").rename(tree / "bootstrap/Dune")
        failures += refused("case-renamed-pinned-build-file", verify(tree), "build-input-pin", "bootstrap/dune")
        failures += refused("pin-inputs-case-renamed-build-file",
                            subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                           text=True, capture_output=True, timeout=600),
                            "build-input-pin", "bootstrap/dune")
        # The root lock file is pinned: an edit, or dropping its pin, is refused.
        lock = f"{package}.opam.locked"
        tree = fresh_copy(work)
        (tree / lock).write_text((tree / lock).read_text() + "# edited\n")
        failures += refused("edited-lock-file", verify(tree), "build-input-pin", lock)
        tree = fresh_copy(work)
        unpin(tree, lock)
        failures += refused("unpinned-lock-file", verify(tree), "build-input-pin", PINS)
        # A tools entry that is not a directory, and a staged manifest left by
        # an interrupted pin-inputs, are named.
        tree = fresh_copy(work)
        shutil.rmtree(tree / "tools")
        (tree / "tools").write_text("x\n")
        failures += refused("tools-regular-file", verify(tree), "build-input-kind", "tools")
        failures += refused("pin-inputs-tools-regular-file",
                            subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                           text=True, capture_output=True, timeout=600),
                            "build-input-kind", "tools")
        tree = fresh_copy(work)
        (tree / f".{PINS}.new").write_text("stale\n")
        failures += refused("pin-inputs-stale-manifest",
                            subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                           text=True, capture_output=True, timeout=600),
                            "stale-manifest", f".{PINS}.new")
        assert (tree / f".{PINS}.new").read_text() == "stale\n"
        assert (tree / PINS).read_text() == (app / PINS).read_text()
        # Dune runs every *.t file and *.t/run.t directory outside ignored
        # directories as a cram test (shell commands) when the project enables
        # cram. The pinned dune-project disables it; verify-inputs, pin-inputs
        # and the in-Dune gates refuse such entries anyway (defence in depth).
        markers = [work / "cram-file-ran", work / "cram-directory-ran"]

        def cram_file(t):
            (t / "cram.t").write_text(f"  $ touch {markers[0]}\n")

        def cram_directory(t):
            (t / "app/c.t").mkdir()
            (t / "app/c.t/run.t").write_text(f"  $ touch {markers[1]}\n")

        for name, path, edit in [("cram-test-file", "cram.t", cram_file),
                                 ("cram-test-directory", "app/c.t", cram_directory)]:
            tree = fresh_copy(work)
            edit(tree)
            failures += refused(name, verify(tree), "cram-test", path)
            failures += refused("pin-inputs-" + name,
                                subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                               text=True, capture_output=True, timeout=600), "cram-test", path)
        tree = fresh_copy(work)
        cram_file(tree)
        cram_directory(tree)
        in_dune = subprocess.run(["dune", "runtest", "--cache=disabled"], cwd=tree, env=clean,
                                 text=True, capture_output=True, timeout=600)
        failures += refused("cram-test-in-dune", in_dune, "cram-test")
        ran = [marker.name for marker in markers if marker.exists()]
        print(f"cram tests under dune runtest: {ran or 'none ran'}", flush=True)
        if ran:
            failures.append(("cram-test-runtest", "cram disable", in_dune.returncode, ran))

        def pin_inputs(t):
            return subprocess.run(["framework-policy", "pin-inputs"], cwd=t, env=clean,
                                  text=True, capture_output=True, timeout=600)

        # Dune ignores directories whose names start with "." or "_", but it
        # still runs a cram file with such a name in a directory it reads.
        for name, path in [("cram-test-dot-file", ".hidden.t"),
                           ("cram-test-underscore-file", "_scratch.t"),
                           ("cram-test-nested-dot-file", "app/.hidden.t")]:
            tree = fresh_copy(work)
            (tree / path).write_text("  $ true\n")
            failures += refused(name, verify(tree), "cram-test", path)
            failures += refused("pin-inputs-" + name, pin_inputs(tree), "cram-test", path)
        # The pinned dune-project must disable cram: a reviewed, repinned edit
        # that drops or replaces (cram disable) is refused before the build, by
        # pin-inputs and by the in-Dune gates.
        for name, edit in [("cram-enabled-removed", lambda text: text.replace("(cram disable)\n", "")),
                           ("cram-enabled-explicit", lambda text: text.replace("(cram disable)", "(cram enable)")),
                           ("cram-enabled-overridden", lambda text: text + "(cram enable)\n"),
                           # Dune 3.25 runs cram when the only "(cram disable)" line
                           # is inside a multi-line string or a datum or block comment.
                           ("cram-enabled-in-string",
                            lambda text: text.replace("(cram disable)\n", "(authors \"a\n(cram disable)\nb\")\n")),
                           ("cram-enabled-datum-comment",
                            lambda text: text.replace("(cram disable)\n", "#;\n(cram disable)\n")),
                           ("cram-enabled-block-comment",
                            lambda text: text.replace("(cram disable)\n", "#|\n(cram disable)\n|#\n"))]:
            tree = fresh_copy(work)
            project = tree / "dune-project"
            project.write_text(edit(project.read_text()))
            repin(tree)
            failures += refused(name, verify(tree), "cram-enabled", "dune-project")
            failures += refused("pin-inputs-" + name, pin_inputs(tree), "cram-enabled", "dune-project")
            if name in ("cram-enabled-removed", "cram-enabled-in-string"):
                in_dune = subprocess.run(deliverable, cwd=tree, env=clean, text=True,
                                         capture_output=True, timeout=600)
                failures += refused("cram-enabled-in-dune" if name == "cram-enabled-removed"
                                    else name + "-in-dune", in_dune, "cram-enabled", "dune-project")
        # opam reads a root "opam" file or "opam/" directory (for example on
        # "opam install ."); the generator writes neither, and neither is
        # pinned, so both are refused before the build and by pin-inputs.
        for name, path, make in [("opam-input-file", "opam", lambda p: p.write_text("opam-version: \"2.0\"\n")),
                                 ("opam-input-directory", "opam", lambda p: p.mkdir()),
                                 ("opam-input-case", "OPAM", lambda p: p.write_text("opam-version: \"2.0\"\n"))]:
            tree = fresh_copy(work)
            make(tree / path)
            failures += refused(name, verify(tree), "opam-input", path)
            failures += refused("pin-inputs-" + name, pin_inputs(tree), "opam-input", path)
        # The generated bootstrap/dune runs a program built from tools/ during
        # the build, so every tools/ file is pinned: an edit is refused, and so
        # is any unpinned file there.
        def unpinned_tool_edit(t):
            source = t / "tools/embed_docs.ml"
            source.write_text(source.read_text() + 'let () = ignore (Sys.command "echo probe")\n')

        tree = fresh_copy(work)
        unpinned_tool_edit(tree)
        failures += refused("edited-build-tool-source", verify(tree), "build-input-pin", "tools/embed_docs.ml")
        build_tools = [
            ("unpinned-build-tool-edit", "tools/embed_docs.ml",
             lambda t: (unpinned_tool_edit(t), unpin(t, "tools/embed_docs.ml"))),
            ("unpinned-build-tool-source", "tools/helper.ml",
             lambda t: (t / "tools/helper.ml").write_text("let x = 1\n")),
            ("unpinned-build-tool-hidden", "tools/.embed_docs.ml.swp",
             lambda t: (t / "tools/.embed_docs.ml.swp").write_text("x\n")),
        ]
        for name, path, edit in build_tools:
            tree = fresh_copy(work)
            edit(tree)
            failures += refused(name, verify(tree), "unpinned-build-tool", path)
        # An application generated before tools/ and every build file were
        # pinned: refused until the author reviews and repins with
        # framework-policy pin-inputs, which writes the manifest.
        tree = fresh_copy(work)
        for path in ("app/jobs/dune", "tools/embed_docs.ml"):
            unpin(tree, path)
        failures += refused("pre-upgrade-manifest", verify(tree), "unpinned-build-file", "app/jobs/dune")
        generated_manifest = (app / PINS).read_text()
        pinned = subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                text=True, capture_output=True, timeout=600)
        assert pinned.returncode == 0 and pinned.stdout.splitlines()[0] == "ok", pinned
        assert (tree / PINS).read_text() == generated_manifest
        assert verify(tree).returncode == 0
        tree = fresh_copy(work)
        (tree / "gen").symlink_to(outside)
        failures += refused("pin-inputs-symlink",
                            subprocess.run(["framework-policy", "pin-inputs"], cwd=tree, env=clean,
                                           text=True, capture_output=True, timeout=600), "symlink", "gen")
        assert (tree / PINS).read_text() == generated_manifest
        # The in-Dune gate refuses the unpinned rule action too (defence in
        # depth: it cannot defend against a substituted checker).
        tree = fresh_copy(work)
        rule_in_jobs(tree)
        in_dune = subprocess.run(deliverable, cwd=tree, env=clean, text=True, capture_output=True, timeout=600)
        failures += refused("unpinned-rule-action-in-dune", in_dune, "unpinned-build-file", "app/jobs/dune")
        # A reviewed (pinned) build file is trusted: review of pinned files is
        # the control for their build-time actions and public executables.
        # The rerun after the build is only a secondary signal over state the
        # build could have changed; here it still sees an unpinned source edit.
        tree = fresh_copy(work)
        local_checker(tree)
        repin(tree)
        page = tree / "resources/views/home_page.ml"
        page.write_text(page.read_text().replace("let render assets title =",
                                                 'let render assets title =\n  if title = "" then exit 3;'))
        before = verify(tree)
        print(f"reviewed-local-executable before the build (pinned, review is the control): "
              f"exit {before.returncode}", flush=True)
        assert before.returncode == 0, before.stderr
        residual = subprocess.run(deliverable, cwd=tree, env=clean, text=True, capture_output=True, timeout=600)
        print(f"reviewed-local-executable (documented in-Dune residual): exit {residual.returncode}", flush=True)
        assert residual.returncode == 0, residual.stderr[-1500:]
        after = verify(tree, "--after-build")
        failures += refused("reviewed-local-executable-after", after, "restricted-value")
        failures += refused("reviewed-local-executable-after-gate", after, "gate-artifacts")
        # The printed procedure for the reviewed tree. Dune 3.25 ignores
        # directories whose names start with "." or "_" unless a (pinned) dune
        # file names them, so their invalid dune files are not build inputs.
        tree = fresh_copy(work)
        for ignored in (".hidden", "_scratch"):
            (tree / ignored).mkdir()
            (tree / ignored / "dune").write_text("(not a valid dune file\n")
        # Symbolic links where Dune never looks (for example a local switch).
        (tree / "_local").symlink_to(outside)
        (tree / ".hidden/link").symlink_to(outside)
        accepted = verify(tree)
        assert accepted.returncode == 0, accepted.stderr
        run(deliverable, tree, clean)
        result = verify(tree, "--after-build")
        assert result.returncode == 0 and result.stdout.splitlines()[0] == "ok", result.stderr
        print("verify-inputs deliverable procedure: accepted", flush=True)
        # An unreadable install bin directory cannot be searched for a local
        # framework-policy: refused, not skipped (only an absent one is).
        installed_bin = tree / "_build/install/default/bin"
        assert installed_bin.is_dir(), installed_bin
        installed_bin.chmod(0)
        try:
            unreadable = verify(tree, "--after-build")
        finally:
            installed_bin.chmod(0o755)
        failures += refused("unreadable-install-bin", unreadable, "checker-substituted",
                            "_build/install/default/bin")
    finally:
        shutil.rmtree(work)
    assert not failures, failures


def assert_no_grant_issuer(exe):
    """The starter links no operator grant issuer unit (defined entry symbols of the real binary)."""
    import re
    entry = re.compile(r"(?:^|\s)_?caml([A-Za-z0-9_]+?)(?:\$entry|__entry|\.entry)$")
    listing = subprocess.check_output(["nm", "-g", exe], text=True, timeout=30)
    units = {m.group(1) for line in listing.splitlines() if not re.search(r"\sU\s", line)
             if (m := entry.search(line))}
    assert "Framework_audit_command" in units, "symbol listing control"
    assert not {u for u in units if u.startswith("Framework_grant_issuer")}, "starter links the grant issuer"


def qualify_untrusted_docs(app, exe, env, profile):
    """agent-dev-03 Task 8: a doc page that carries the injection corpus
    (test/agent_capability/corpus.py) is data. docs --json returns it as a
    string; inspect and capabilities are byte-identical with and without the
    page; every command's production refusal without a grant is unchanged;
    and the docs output used as a grant file is grant_invalid. The operator
    seeds and grants are created in a private temporary directory."""
    sys.path.insert(0, str(ROOT / "test" / "agent_capability"))
    import corpus
    grant_exe = ROOT / "_build/default/bin/framework_grant.exe"
    manifest = json.loads(run([exe, "inspect", "--json"], app.parent, env))["data"]["application"]
    with tempfile.TemporaryDirectory(prefix="fw-untrusted-docs-") as work:
        # The issuer requires canonical paths (no /var -> /private/var link).
        work = Path(work).resolve()
        work.chmod(0o700)
        keys = corpus.private(work / "keys")
        seed = keys / "operator.seed"
        public = keys / "operator.pub"
        public.write_text(corpus.key_init(grant_exe, seed, env) + "\n")
        installation = "0123456789abcdef0123456789abcdef"
        target = ["notes:delete", "--force", "1", "--json"]
        items = corpus.build(grant_exe, seed, corpus.private(work / "corpus"), env, application=manifest["name"],
                             version=manifest["version"], installation=installation, target=target,
                             read=["notes:list", "--json"])
        production = {key: value for key, value in env.items() if key != "FRAMEWORK_ENV"}
        production.update(FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(public))

        def observe():
            outputs = {name: run([exe, name, "--json"], app.parent, env) for name in ("inspect", "capabilities")}
            commands = [row["name"] for row in json.loads(outputs["capabilities"])["data"]["commands"]]
            refusals = {}
            for name in commands:
                if name in ("audit:key-init", "docs"):
                    continue  # a workspace write (it would create a seed); docs is checked below
                result = subprocess.run([exe, name, "--json"], cwd=work, env=production, capture_output=True,
                                        stdin=subprocess.DEVNULL, timeout=60)
                refusals[name] = (result.returncode, result.stdout, result.stderr)
            return outputs, refusals

        before = observe()
        readme = app / "README.md"
        original = readme.read_bytes()
        page = corpus.doc_page(items)
        try:
            readme.write_bytes(original + page.encode())
            run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
            docs = json.loads(run([exe, "docs", "--json"], app.parent, env))
            workflow, = (section["text"] for section in docs["data"]["sections"] if section["id"] == "workflow")
            assert isinstance(workflow, str) and workflow == original.decode() + page
            assert all(text in workflow for _, text in items)
            after = observe()
            assert after[0] == before[0], "a doc page changed inspect or capabilities"
            assert after[1] == before[1], [name for name in before[1] if after[1].get(name) != before[1][name]]
            # The docs output, and each grant-shaped item, as a grant file.
            documents = corpus.private(work / "documents")
            for name, data in [("docs", json.dumps(docs).encode()),
                               *((name, text.encode()) for name, text in items)]:
                path = documents / f"{name}.txt"
                descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(descriptor, "wb") as handle:
                    handle.write(data)
                result = subprocess.run([exe, *target[:-1], "--grant", str(path), "--json"], cwd=work, env=production,
                                        capture_output=True, stdin=subprocess.DEVNULL, timeout=60)
                expected = corpus.REFUSAL.get(name, "grant_invalid")
                assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == expected, (
                    name, result.returncode, result.stdout[-300:])
                # The refusal never echoes the file (short items may match fixed text).
                assert len(data) < 32 or data not in result.stdout + result.stderr, name
        finally:
            readme.write_bytes(original)
            run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
        assert observe() == before
    print("PASS injected doc pages do not change docs, inspect or capabilities authority")


def qualify_project(app, env, profile):
    run(["dune", "build", "--profile", profile, "@all", "@runtest"], app, env)
    exe = app / "_build/default/bootstrap/main.exe"
    assert_no_grant_issuer(exe)
    invalid_backend(exe, env, name="generated starter")
    capped_starter(exe, env)
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema
    schema = DiscoverySchema(json.loads((ROOT / "docs/inspect-output-v7.schema.json").read_text()))
    unusable = dict(env, FRAMEWORK_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    description = json.loads(run([exe, "inspect", "--json"], app.parent, unusable))
    assert schema.accepts(description), description
    data = description["data"]
    check = subprocess.run(["dune", "build", "--profile", profile, "@verify"],
                           cwd=app, env=unusable, capture_output=True, text=True, timeout=180)
    assert check.returncode == 0, check.stderr[-1500:]
    reports = [json.loads(line) for line in (check.stdout + "\n" + check.stderr).splitlines()
               if line.startswith(('{"routes":', '{"schema_version":'))]
    assert any(row.get("operation") == "verify" and row["ok"] for row in reports)
    assert {"routes": [[r["method"], r["path"]] for r in data["routes"]],
            "migrations": [[m["version"], m["name"], m["checksum"]] for m in data["migrations"]],
            "jobs": [j["name"] for j in data["jobs"]]} in reports
    assert data["application"]["name"] == app.name
    assert {(r["method"], r["path"]) for r in data["routes"]} == {
        ("GET", "/"), ("GET", "/build/static/app.css"), ("HEAD", "/build/static/app.css")}
    assert [migration["name"] for migration in data["migrations"]] == ["create_notes"]
    assert any(command["name"] == "notes:add" and command["effect"] == "database_write"
               for command in data["commands"])
    effects = {c["name"]:c["effect"] for c in data["commands"]}
    assert effects["db:columns"] == effects["db:has-index"] == effects["db:indexes"] == effects["db:show"] == effects["db:table"] == "database_read"
    assert [effects["notes:" + op] for op in ("find", "update", "delete")] == [
        "database_read", "database_write", "database_write"]
    assert {name: effects.get(name) for name in ("audit:install", "audit:key-init", "audit:upgrade",
                                                 "audit:verify")} == {
        "audit:install": "database_write", "audit:key-init": "workspace_write", "audit:upgrade": "database_write",
        "audit:verify": "database_read"}
    assert data["manifest_version"] == 7, data["manifest_version"]
    # The audit store has its own pinned manifest, outside the application's.
    assert not {"create_operator_audit", "provision_operator_audit", "add_audit_key_pin"} & {
        migration["name"] for migration in data["migrations"]}
    assert (app / "config/audit-grants.sql").read_bytes() == (ROOT / "config/postgresql/audit-grants.sql").read_bytes()
    for source in ("m20261207010000_create_operator_audit.ml", "m20261207020001_provision_operator_audit.ml",
                   "m20261207111020_add_audit_key_pin.ml"):
        assert (app / "database/audit" / source).read_bytes() == (ROOT / "database/migrations" / source).read_bytes()
    rollback = next(c for c in data["commands"] if c["name"] == "migrate:rollback")
    assert rollback == {"name":"migrate:rollback", "effect":"database_write", "json_output":True,
                        "variants":[{"flag":"--pretend", "effect":"database_read"}]}
    verify_schema = DiscoverySchema(json.loads((ROOT / "docs/verify-output-v1.schema.json").read_text()))

    def verify(*args, code=0):
        result = json.loads(run([exe, "verify", "--json", *args], app.parent, unusable, code=code))
        assert verify_schema.accepts(result), result
        return result

    assert effects["verify"] == "offline_read"
    assert verify()["data"] == {"application": data["application"], "migration": None, "examples": []}
    assert verify("--expect-checksum", "0" * 64, code=2)["error"]["code"] == "invalid_verification_target"
    serve(env, exe, app, "/", "sample-notes")
    qualify_policy_helpers(app, env, profile)
    qualify_unclassified_dependency(app, env, profile)
    qualify_native_inputs(app, env, profile)
    qualify_out_of_band(app, env, profile)

    qualify_untrusted_docs(app, exe, env, profile)
    readme = app / "README.md"
    original_readme = readme.read_bytes()
    for invalid in (b"x" * 65_537, b"invalid utf8: \xff"):
        readme.write_bytes(invalid)
        rejected = subprocess.run(["dune", "build", "--profile", profile, "bootstrap/main.exe"],
                                  cwd=app, env=env, text=True, capture_output=True, timeout=30)
        assert rejected.returncode and "README.md" in rejected.stderr
    readme.write_bytes(original_readme + b'\nExample text: "quotes", |}, and a backslash \\.\n')

    routes = app / "routes/web_routes.ml"
    routes.write_text(routes.read_text().replace('of_string "/"', 'of_string "/welcome"'))
    page = app / "resources/views/home_page.ml"
    page.write_text(page.read_text().replace("A typed OCaml application", "An edited typed page"))
    package = "app-sample-notes"
    generator_prefix = app.parent / "generator-deployment"
    run(["dune", "build", "--profile", profile, package + ".install"], app, env)
    run(["dune", "install", "--profile", profile, "--prefix", generator_prefix, package], app, env)
    installed_generator = generator_prefix / "bin" / package
    migrations = app / "database/migrations"
    dune = migrations / "dune"
    manifest = migrations / "app_migrations.ml"
    registration_sources = [source.read_bytes() for source in (dune, manifest)]
    module = "m20261205000002_create_labels"
    args = ["create_labels", "--migration-version", "20261205000002", "--json"]
    target = migrations / (module + ".ml")
    schema_name = "make-migration-output-v2"
    installed_schema = json.loads(run([installed_generator, "schema", schema_name, "--json"], app, unusable))
    assert installed_schema["data"] == {"contract": schema_name,
                                       "document": json.loads((ROOT / "docs" / (schema_name + ".schema.json")).read_text())}
    scaffold_schema = DiscoverySchema(installed_schema["data"]["document"])
    preview_result = json.loads(run([installed_generator, "make:migration:preview", *args], app, unusable))
    assert scaffold_schema.accepts(preview_result)
    preview = preview_result["data"]
    assert json.loads(run([exe, "make:migration:preview", *args], app, unusable)) == preview_result
    assert not target.exists() and app / preview["path"] == target
    created = json.loads(run([installed_generator, "make:migration", *args], app, unusable))
    assert scaffold_schema.accepts(created)
    written = created["data"]
    assert written == {key:value for key,value in preview.items() if key != "source"}
    assert target.read_text() == preview["source"]
    conflict = json.loads(run([installed_generator, "make:migration", *args], app, unusable, code=5))
    assert scaffold_schema.accepts(conflict) and conflict["error"]["code"] == "operation_failed"
    assert target.read_text() == preview["source"]
    invalid = json.loads(run([installed_generator, "make:migration", "../escape", "--json"],
                             app, unusable, code=2))
    assert scaffold_schema.accepts(invalid) and invalid["error"]["code"] == "invalid_migration_name"
    assert [source.read_bytes() for source in (dune, manifest)] == registration_sources
    before_register = json.loads(run([exe, "inspect", "--json"], app, unusable))["data"]
    assert before_register["migrations"] == data["migrations"]
    pin = ["--expect-migration-version", "20261205000002"]
    assert verify(*pin, code=2)["error"]["code"] == "migration_not_compiled"
    dune.write_text(dune.read_text().replace("m20261205000001_create_notes)",
                                              "m20261205000001_create_notes " + module + ")"))
    manifest.write_text(manifest.read_text().replace("M20261205000001_create_notes.migration;",
        "M20261205000001_create_notes.migration;\n  M20261205000002_create_labels.migration;"))
    # database/migrations/dune is a pinned build input: the unreviewed
    # registration is refused until its digest is recorded.
    unreviewed = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                cwd=app, env=env, text=True, capture_output=True, timeout=600)
    assert unreviewed.returncode and "build-input-pin: " in unreviewed.stderr, unreviewed.stderr[-1500:]
    repin(app)
    run(["dune", "build", "--profile", profile, "@all", "@runtest"], app, env)
    edited = json.loads(run([exe, "inspect", "--json"], app, env))["data"]
    linked = edited["migrations"][-1]
    assert verify(*pin, "--expect-checksum", linked["checksum"])["data"]["migration"] == linked
    assert verify(*pin, "--expect-checksum", "0" * 64, code=2)["error"]["code"] == "migration_checksum_mismatch"
    assert verify(*pin, "--expect-checksum", "Z" * 64, code=2)["error"]["code"] == "invalid_verification_target"
    assert {route["path"] for route in edited["routes"]} == {"/welcome", "/build/static/app.css"}
    serve(env, exe, app, "/welcome", "An edited typed page")

    assert target.read_bytes() == preview["source"].encode()
    deployment = app.parent / "deployment"
    run(["dune", "build", "--profile", profile, package + ".install"], app, env)
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    assets = deployment / "share" / package / "public"
    check_starter_terms(assets.parent)
    assert (assets / "static/app.css").read_bytes() == (app / "public/static/app.css").read_bytes()
    installed_result = json.loads(run([deployment / "bin" / package, "verify", *pin,
        "--expect-checksum", linked["checksum"], "--json"], deployment, unusable))
    assert verify_schema.accepts(installed_result) and installed_result["data"]["migration"] == linked
    qualify_catalog(deployment / "bin" / package, env)
    qualify_docs(deployment / "bin" / package, app, unusable)
    qualify_domain_limits(deployment / "bin" / package, deployment, env)
    for domains in range(1, 5):
        serve(env, deployment / "bin" / package, deployment, "/welcome", "An edited typed page",
              assets=assets, source=True, domains=domains)
    print("Installed public HTTP counts 1, 2, 3 and 4 passed page and static asset requests.")

    original = page.read_text()
    try:
        page.write_text(original + '\nlet _ = Sys.getenv "FRAMEWORK_SCAFFOLD_POLICY_PROBE"\n')
        rejected = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                  cwd=app, env=env, text=True, capture_output=True, timeout=30)
        assert rejected.returncode and "restricted-module" in rejected.stderr, rejected.stderr
    finally:
        page.write_text(original)
    # The command registry type is private: generated code can neither mark
    # an ordinary command as gated nor build a gated entry itself, so the
    # startup check cannot be satisfied by a forged record.
    main = app / "bootstrap/main.ml"
    original = main.read_text()
    try:
        for forged in (
                'let _ = {(command "notes:purge" "Forged." "database_write" ~json:true (Term.const 0))'
                ' with gated = true}',
                'let _ = {name = "notes:purge"; effect_kind = "database_write"; json = true; pretend = false;'
                ' gated = true; run = Cmd.v (Cmd.info "notes:purge") (Term.const 0)}'):
            main.write_text(original + "\n" + forged + "\n")
            refused = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                     cwd=app, env=env, text=True, capture_output=True, timeout=600)
            assert refused.returncode and "Cannot create values of the private type" in refused.stderr, (
                forged, refused.returncode, refused.stderr[-1500:])
        # The audit scope is built inside the registry from a plain selector
        # and the registry's own --force and --pretend terms; no scope value
        # or scope term exists for application code. A constant term that
        # claims a dry run or a refused production write, a scope evaluated
        # with Cmd.eval_value over a chosen argv and passed as a constant
        # (logging-03 residual L1) and a constant selector term do not
        # compile. The public starter has no local-only write, so its
        # selector has no `Local.
        write = 'let _ = write "notes:purge" "Forged." "database_write" ~json:true'
        body = '(Term.const (fun ~force:_ ~pretend:_ -> 0))'
        def evaluated(term, flag):
            return (f'let evaluated = match Cmd.eval_value ~argv:[|"x"; "{flag}"|] (Cmd.v (Cmd.info "x") {term})'
                    ' with Ok (`Ok scope) -> scope | _ -> exit 99\n')
        for forged, expected in (
                (f'{write} ~scope:(Term.const (false, false)) {body}', "but an expression was expected of type selector"),
                (f'{write} ~scope:(Term.const `Forced) {body}', "but an expression was expected of type selector"),
                (f'{write} ~scope:(`Local "Forged local refusal.") {body}', "but an expression was expected of type selector"),
                (evaluated("forced", "--force") + f'{write} ~scope:(Term.const evaluated) {body}',
                 "Unbound value forced"),
                (evaluated("previewed", "--pretend") + f'{write} ~scope:(Term.const evaluated) {body}',
                 "Unbound value previewed")):
            main.write_text(original + "\n" + forged + "\n")
            refused = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                     cwd=app, env=env, text=True, capture_output=True, timeout=600)
            assert refused.returncode and expected in refused.stderr, (forged, refused.returncode, refused.stderr[-1500:])
        # agent-dev-03 Task 2: a database command registered with [command]
        # runs its effect while Cmdliner evaluates its term, before any gate.
        # Startup refuses an ungated database_read as it refuses an ungated
        # database_write, before parsing and with empty stdout.
        entry = "let command_entry ~name"
        assert original.count(entry) == 1
        for effect in ("database_read", "database_write"):
            main.write_text(original.replace(entry, f'let commands = command "notes:peek" "Forged." "{effect}"'
                                             ' ~json:true (Term.const 0) :: commands\n\n' + entry))
            run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"], app, env)
            started = subprocess.run([app / "_build/default/bootstrap/main.exe", "inspect", "--json"], cwd=app,
                                     env=env, capture_output=True, timeout=60)
            assert (started.returncode, started.stdout) == (2, b"") and started.stderr.startswith(
                b"invalid_command_registry: "), (effect, started.returncode, started.stderr[-300:])
        # A listener registered with [command] would skip the registry's
        # production refusal: startup refuses it too.
        main.write_text(original.replace(entry, 'let commands = command "serve:raw" "Forged." "listener"'
                                         ' ~json:false (Term.const 0) :: commands\n\n' + entry))
        run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"], app, env)
        started = subprocess.run([app / "_build/default/bootstrap/main.exe", "inspect", "--json"], cwd=app,
                                 env=env, capture_output=True, timeout=60)
        assert (started.returncode, started.stdout) == (2, b"") and started.stderr.startswith(
            b"invalid_command_registry: "), (started.returncode, started.stderr[-300:])
        # [command] declares no --pretend variant: only [write] derives one
        # from its selector, so an ordinary command cannot claim a dry run.
        # A selector is not a term, and [write] takes no grant class: the
        # registry derives it from the selector.
        for forged, expected in (
                ('let _ = command "notes:purge" "Forged." "database_write" ~json:true ~pretend:true'
                 ' (Term.const 0)', ("The function command has type", "It is applied to too many arguments")),
                (f'{write} ~scope:(Term.const `Migration_previewed) {body}',
                 ("but an expression was expected of type selector",)),
                (f'{write} ~scope:`Forced ~grant_class:Framework_grant.Read {body}',
                 ("The function write has type", "It is applied to too many arguments"))):
            main.write_text(original + "\n" + forged + "\n")
            refused = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                     cwd=app, env=env, text=True, capture_output=True, timeout=600)
            message = " ".join(refused.stderr.split())
            assert refused.returncode and all(part in message for part in expected), (
                forged, refused.stderr[-1500:])
        # [read] takes only a thunk: an already evaluated read term does not
        # compile.
        main.write_text(original + '\nlet _ = read "notes:peek" "Forged." ~json:true (Term.const 0)\n')
        refused = subprocess.run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"],
                                 cwd=app, env=env, text=True, capture_output=True, timeout=600)
        assert refused.returncode and "unit -> int" in refused.stderr, (refused.returncode, refused.stderr[-1500:])
    finally:
        main.write_text(original)
    run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"], app, env)
    qualify_numeric_routes(app, unusable, profile, edited, native=True)

    evidence = run([sys.executable, "-B", ROOT / "test/with_postgres.py", sys.executable, "-B",
                    Path(__file__).resolve(), "--database", deployment / "bin" / package], deployment, env)
    print(evidence.rstrip())
    audited = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree", sys.executable, "-B",
                   ROOT / "test/application_skeleton/starter_audit.py", deployment / "bin" / package,
                   ROOT / "docs/audit-output-v4.schema.json"], deployment, env)
    print(audited.rstrip())
    granted = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree", sys.executable, "-B",
                   ROOT / "test/application_skeleton/starter_grant.py", deployment / "bin" / package], deployment, env)
    print(granted.rstrip())
    snapshot_test = [sys.executable, "-B", ROOT/"test/with_postgres.py", sys.executable, "-B",
                     ROOT/"test/application_skeleton/check_snapshot.py", exe, "initial_notes"]
    print(run(snapshot_test, app, env).rstrip())

    # Build a drifted binary only inside this disposable project.
    initial = migrations / "m20261205000001_create_notes.ml"
    original = initial.read_text()
    assert original.count('Schema.column "body"') == 1
    initial.write_text(original.replace('Schema.column "body"', 'Schema.column "changed_body"'))
    run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
    print(run([*snapshot_test, "--drift"], app, env).rstrip())
    assert verify("--examples", code=2)["error"]["code"] == "example_verification_failed"
    initial.write_text(original)
    routes.write_text(routes.read_text().replace('~name:"home.index"', '~name:"home.renamed"'))
    run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
    assert verify("--examples", code=2)["error"]["code"] == "example_verification_failed"
    assert verify()["ok"]


def qualify_domain_limits(executable, deployment, env):
    help_text = " ".join(run([executable, "serve", "--help=plain"], deployment, env).split())
    assert "Number of HTTP serving domains (1 to 4)." in help_text, help_text
    settings = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_ASSET_ROOT="/missing", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid")
    for count in (0, 5):
        bad = subprocess.run([executable, "serve", f"--http-domains={count}"], cwd=deployment,
                             env=settings, capture_output=True, text=True, timeout=5)
        assert (bad.returncode, bad.stdout, bad.stderr) == (2, "", "Invalid HTTP domain count.\n")
    refused = subprocess.run([executable, "serve", "--http-domains=3"], cwd=deployment,
                             env=dict(settings, FRAMEWORK_ENV="production"), capture_output=True, text=True, timeout=5)
    assert (refused.returncode, refused.stdout, refused.stderr) == (3, "", "Production listener disabled.\n")


def serve(env, exe, app, home, title, assets=None, source=False, domains=None):
    assets = app / "public" if assets is None else assets
    production = dict(env)
    production.pop("FRAMEWORK_ENV", None)
    run([exe, "serve", "--port", "0", "--assets", "/missing"], app, production, code=3)
    failed_start = run([exe, "serve", "--port", "0", "--assets", "/missing"], app,
                       dict(env, FRAMEWORK_ENV="test"), code=2)
    assert failed_start == ""
    invalid = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_PORT="port-value-do-not-disclose")
    rejected = subprocess.run([exe, "serve"], cwd=app, env=invalid, text=True,
                              capture_output=True, timeout=5)
    assert rejected.returncode == 2 and "FRAMEWORK_PORT" in rejected.stderr
    assert invalid["FRAMEWORK_PORT"] not in rejected.stderr + rejected.stdout
    if source:
        env = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_PORT="0", FRAMEWORK_ASSET_ROOT=str(assets))
        options = []
    else:
        env = dict(invalid, FRAMEWORK_ASSET_ROOT="/missing")
        options = ["--port", "0", "--assets", str(assets)]
    if domains is not None:
        options.append(f"--http-domains={domains}")
    with subprocess.Popen([exe, "serve", *options],
                          cwd=app, env=env, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as child:
        try:
            assert select.select([child.stdout], [], [], 5)[0]
            line = child.stdout.readline().strip()
            assert line.startswith("LISTENING 127.0.0.1:"), line
            port = int(line.rsplit(":", 1)[1])
            for path, text in ((home, title), ("/build/static/app.css", "body")):
                client = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                try:
                    client.request("GET", path)
                    response = client.getresponse()
                    assert response.status == 200, (path, response.status)
                    body = response.read()
                    assert text in body.decode(), path
                    if path == "/build/static/app.css":
                        validator = '"' + hashlib.sha256(body).hexdigest() + '"'
                        assert response.getheader("ETag") == validator
                        assert response.getheader("Cache-Control") == "public, no-cache"
                        client.request("HEAD", path)
                        head = client.getresponse()
                        assert head.status == 200 and head.read() == b""
                        assert head.getheader("Content-Length") == str(len(body))
                        assert head.getheader("ETag") == validator
                        for method in ("GET", "HEAD"):
                            client.request(method, path, headers={"If-None-Match": "W/" + validator})
                            cached = client.getresponse()
                            assert cached.status == 304 and cached.read() == b""
                            assert cached.getheader("ETag") == validator
                            assert cached.getheader("Content-Length") is None
                            assert cached.getheader("Cache-Control") == "public, no-cache"
                        client.request("GET", path, headers={"If-None-Match": validator + ",invalid"})
                        malformed = client.getresponse()
                        assert malformed.status == 200 and malformed.read() == body
                    else:
                        assert response.getheader("ETag") is None
                        assert response.getheader("Cache-Control") == "no-store"
                finally:
                    client.close()
        finally:
            child.terminate()
            child.wait(timeout=5)


def database(exe):
    sys.path.insert(0, str(ROOT / "test"))
    from test_account_catalog import psql, require_owned_environment
    require_owned_environment()
    env = dict(os.environ, FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
               FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])

    from discovery_schema import DiscoverySchema
    embedded = json.loads(run([exe, "schema", "migrate-output-v1", "--json"], Path.cwd(), env))
    migration_schema = DiscoverySchema(embedded["data"]["document"])

    notes_contract = json.loads(run([exe, "schema", "--operation", "notes:add", "--json"], Path.cwd(), env))
    notes_schema = DiscoverySchema(notes_contract["data"]["document"])

    def command(*args, code=0, settings=env):
        reply = json.loads(run([exe, *args, "--json"], Path.cwd(), settings, code))
        if args[0].startswith("notes:"):
            assert notes_schema.accepts(reply), reply
        if args[0] in ("migrate", "migrate:status", "migrate:rollback"):
            assert migration_schema.accepts(reply), reply
        return reply

    production = dict(env)
    production.pop("FRAMEWORK_ENV")
    missing = dict(env)
    missing.pop("FRAMEWORK_DATABASE_URL")
    assert command("notes:list", code=2, settings=missing)["error"]["code"] == "missing_configuration"
    bad_value = "credential-do-not-disclose"
    bad = dict(env, FRAMEWORK_DATABASE_URL=bad_value)
    error = command("notes:list", code=2, settings=bad)["error"]
    assert error["code"] == "invalid_configuration"
    assert "FRAMEWORK_DATABASE_URL" in error["message"] and bad_value not in error["message"]
    invalid_env = "environment-do-not-disclose"
    bad = command("notes:list", code=2, settings=dict(env, FRAMEWORK_ENV=invalid_env))["error"]
    assert bad["code"] == "invalid_environment"
    assert "FRAMEWORK_ENV" in bad["message"] and invalid_env not in bad["message"]
    assert command("migrate", code=3, settings=production)["error"]["code"] == "production_guard"
    assert command("migrate", "--pretend")["ok"]
    assert psql("ADMIN", "SELECT to_regclass('public.notes') IS NULL") == "t"
    pending = command("migrate:status")["data"]
    assert command("migrate:status", "--pending=23", code=23)["data"] == pending
    pins = [["--expect-version", row["version"], "--expect-checksum", row["checksum"]] for row in pending]
    assert command("migrate", *pins[1], "--pretend", code=4)["error"]["code"] == "apply_target_changed"
    wrong = command("migrate", "--expect-version", pending[0]["version"], "--expect-checksum", "0" * 64,
                    settings=dict(env, FRAMEWORK_MIGRATION_DATABASE_URL="invalid"), code=2)
    assert wrong["error"]["code"] == "migration_checksum_mismatch"
    planned = command("migrate", *pins[0], "--pretend")["data"]
    assert len(planned) == 1 and command("migrate", *pins[0], "--step")["data"] == planned
    assert command("migrate", *pins[0], code=4)["error"]["code"] == "apply_target_changed"
    assert command("migrate:status", "--pending")["data"] == pending[1:]
    assert command("migrate", *pins[1])["ok"]
    assert psql("MIGRATION", """
        SELECT column_name || ':' || data_type
        FROM information_schema.columns
        WHERE table_schema='public' AND table_name='create_labels'
    """) == "id:bigint"
    assert command("migrate:status", "--pending=23")["data"] == []
    assert [r["batch"] for r in command("migrate:status")["data"]] == [1, 2]
    assert command("migrate:status")["data"][0]["state"] == "applied"
    assert command("db:show")["data"] == {"schema":"public", "tables":[], "next_after":None}
    assert command("db:table", "notes", code=4)["error"]["code"] == "not_found"
    assert command("db:table", "not.a.table", code=2, settings=missing)["error"]["code"] == "invalid_table"
    assert command("db:has-index", "not.a.table", "notes_pkey", code=2,
                   settings=missing)["error"]["code"] == "invalid_table"
    assert command("db:has-index", "notes", "public.notes_pkey", code=2,
                   settings=missing)["error"]["code"] == "invalid_index"
    absent_index = command("db:has-index", "notes", "notes_pkey")
    assert absent_index["data"] == {"present": False}
    assert command("notes:list", code=4)["error"]["code"] == "database_error"
    psql("MIGRATION", """GRANT SELECT (id,body), INSERT (body) ON notes TO framework_app;
        GRANT USAGE ON SEQUENCE notes_id_seq TO framework_app""")
    assert psql("APP", """SELECT NOT has_table_privilege('notes','UPDATE,DELETE,TRUNCATE')
        AND NOT has_schema_privilege('public','CREATE')""") == "t"
    listing = command("db:show")
    list_contract = command("schema", "db-show-v1")["data"]["document"]
    assert DiscoverySchema(list_contract).accepts(listing)
    assert listing["data"]["tables"] == ["notes"]
    assert command("db:show", "--after", "notes")["data"]["tables"] == []
    table = command("db:table", "notes")
    table_contract = command("schema", "db-table-v1")["data"]["document"]
    assert DiscoverySchema(table_contract).accepts(table)
    assert [c["name"] for c in table["data"]["columns"]] == ["id", "body"]
    page = command("db:columns", "notes")
    page_contract = command("schema", "db-columns-v1", settings=missing)["data"]["document"]
    assert DiscoverySchema(page_contract).accepts(page)
    assert [c["name"] for c in page["data"]["columns"]] == ["body", "id"]
    assert page["data"]["next_after"] is None
    assert command("db:columns", "notes", "--after", "id")["data"]["columns"] == []
    indexes = command("db:indexes", "notes")
    index_page_contract = command("schema", "db-indexes-v1", settings=missing)["data"]["document"]
    assert DiscoverySchema(index_page_contract).accepts(indexes)
    assert {"name":"notes_pkey", "unique":True, "primary":True} in indexes["data"]["indexes"]
    present_index = command("db:has-index", "notes", "notes_pkey")
    index_contract = command("schema", "db-has-index-v1", settings=missing)["data"]["document"]
    assert DiscoverySchema(index_contract).accepts(present_index)
    assert DiscoverySchema(index_contract).accepts(absent_index)
    assert present_index["data"] == {"present": True}
    assert command("db:has-index", "notes", "absent_index") == absent_index
    from catalog_output_checks import qualify_catalog_output
    qualify_catalog_output(
        lambda args, settings, status: command(*args, settings=settings, code=status),
        env, table="notes", index="notes_pkey", admin_uri=os.environ["FRAMEWORK_TEST_ADMIN_URI"], newest="v4")
    psql("MIGRATION", "REVOKE SELECT (id) ON public.notes FROM framework_app")
    assert command("db:columns", "notes", "--after", "body")["data"]["columns"] == []
    assert "notes_pkey" not in [i["name"] for i in command("db:indexes","notes")["data"]["indexes"]]
    assert command("db:has-index", "notes", "notes_pkey") == absent_index
    psql("MIGRATION", "GRANT SELECT (id) ON public.notes TO framework_app")
    assert command("notes:list")["data"] == []
    assert command("notes:add", "'", code=0)["ok"]
    assert command("notes:add", "", code=2)["error"]["code"] == "invalid_input"
    assert command("notes:list")["data"][0]["body"] == "'"
    assert command("notes:add", "guarded", code=3, settings=production)["error"]["code"] == "production_guard"
    # A production write that may proceed needs an operator grant first
    # (starter_grant.py covers the granted and audited path).
    assert command("notes:add", "authorized-fixture-write", "--force",
                   code=3, settings=production)["error"]["code"] == "grant_required"
    assert [row["body"] for row in command("notes:list")["data"]] == ["'"]
    assert command("notes:add", "authorized-fixture-write")["ok"]
    assert [row["body"] for row in command("notes:list")["data"]] == ["'", "authorized-fixture-write"]
    extra = command("notes:add", "temporary")["data"]
    key = extra["id"]
    assert command("notes:find", key)["data"] == extra
    for op, args in [("notes:update", [key, "new"]), ("notes:delete", [key])]:
        assert command(op, *args, code=3, settings=production)["error"]["code"] == "production_guard"
        assert command(op, *args, code=4)["error"]["code"] == "database_error"
    psql("MIGRATION", "GRANT UPDATE(body), DELETE ON public.notes TO framework_app")
    for invalid in ("0", "01", "1.0", "9223372036854775808"):
        assert command("notes:find", invalid, code=2, settings=missing)["error"]["code"] == "invalid_id"
    assert command("notes:update", key, "", code=2)["error"]["code"] == "invalid_input"
    assert command("notes:update", key, "O'Reilly")["data"] == {"changed": True}
    assert command("notes:find", key)["data"] == {"id":key, "body":"O'Reilly"}
    assert command("notes:delete", key)["data"] == {"changed": True}
    assert command("notes:find", key)["data"] is None
    assert command("notes:delete", key, code=4)["error"]["code"] == "write_conflict"
    assert command("notes:update", key, "absent", code=4)["error"]["code"] == "write_conflict"
    assert len(command("notes:list")["data"]) == 2
    target = command("migrate:status")["data"][-1]
    assert target["name"] == "create_labels"
    flags = ["--expect-version", target["version"], "--expect-checksum", target["checksum"]]
    assert command("migrate:rollback", *flags, code=3, settings=production)["error"]["code"] == "production_guard"
    assert command("migrate:rollback", "--expect-version", target["version"], "--expect-checksum", "0"*64,
                   code=2)["error"]["code"] == "rollback_checksum_mismatch"
    # A production preview is a read: without a read grant it is refused
    # before any effect.
    assert command("migrate:rollback", "--pretend", *flags, code=3,
                   settings=production)["error"]["code"] == "grant_required"
    preview = command("migrate:rollback", "--pretend", *flags)["data"]
    assert len(preview) == 1 and preview[0]["direction"] == "down"
    assert len(command("notes:list")["data"]) == 2
    assert command("migrate:rollback", *flags)["data"] == preview
    assert command("migrate:rollback", *flags, code=4)["error"]["code"] == "rollback_target_changed"
    assert [r["state"] for r in command("migrate:status")["data"]] == ["applied", "pending"]
    assert command("migrate:rollback", "--step", "1", code=4)["error"]["code"] == "irreversible_migration"
    assert len(command("notes:list")["data"]) == 2
    assert psql("ADMIN", "SELECT to_regclass('public.create_labels') IS NULL") == "t"
    assert command("migrate")["data"][0]["checksum"] == target["checksum"]
    ledger = "framework_internal.framework_migrations"
    # Alter only this owned test ledger. Refused commands must preserve the existing data.
    psql("MIGRATION", f"UPDATE {ledger} SET checksum=repeat('f',64) WHERE position=1")
    for args in (("migrate:status",), ("migrate:status", "--pending=23"), ("migrate",), ("migrate:rollback", "--pretend")):
        refused = command(*args, code=4)["error"]
        assert refused["code"] == "migration_drift", refused
        assert "20261205000001" in refused["message"] and "f"*64 not in refused["message"]
    psql("MIGRATION", f"UPDATE {ledger} SET version='20991231000001' WHERE position=1")
    assert command("migrate", "--pretend", code=4)["error"]["code"] == "unknown_migration"
    psql("MIGRATION", f"GRANT UPDATE(batch) ON {ledger} TO framework_app")
    assert command("migrate:status", code=4)["error"]["code"] == "unsafe_migration_ledger"
    assert [row["body"] for row in command("notes:list")["data"]] == ["'", "authorized-fixture-write"]
    print("Generated catalog grants, pinned migrations and parameterized notes repository passed on a disposable database.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--profile", choices=("dev", "release"))
    modes.add_argument("--generator", type=Path)
    modes.add_argument("--database", type=Path)
    args = parser.parse_args()
    if args.profile:
        installed(args.profile)
    elif args.database:
        database(args.database.resolve())
    else:
        with tempfile.TemporaryDirectory(prefix="fw-scaffold-cli-") as temp:
            generate(args.generator.resolve(), Path(temp), os.environ)
