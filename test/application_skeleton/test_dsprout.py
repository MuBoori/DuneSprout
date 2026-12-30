"""Installed dsprout entry point, including the generated app's own gates."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from test_generator import ROOT, serve


def run(root, *args, code=0, env=None, cli="dsprout"):
    result = subprocess.run([cli, *args], cwd=root, env=env, capture_output=True,
                            text=True, timeout=120)
    assert result.returncode == code, (args[0], result.returncode, result.stderr[-900:])
    return result.stdout


def database(app):
    sys.path.insert(0, str(ROOT / "test"))
    from test_account_catalog import require_owned_environment, psql
    require_owned_environment()
    env = dict(os.environ, FRAMEWORK_ENV="test",
               FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
               FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])

    def command(*args, code=0):
        return json.loads(run(app, *args, "--json", code=code, env=env))["data"]

    pending = command("migrate:status", "--pending=23", code=23)
    assert pending
    assert command("migrate", "--pretend")
    assert psql("ADMIN", "SELECT to_regclass('public.notes') IS NULL") == "t"
    assert command("migrate")
    assert psql("ADMIN", "SELECT to_regclass('public.notes') IS NOT NULL") == "t"
    assert command("migrate") == []


def check(root):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_")}
    for cmd in ("serve", "migrate", "make:job", "inspect", "list", "context", "verify"):
        refusal = json.loads(run(root, cmd, "--json", code=2))
        assert refusal["error"]["code"] == "application_required"
    assert "dsprout context" in run(root, "context", "--help=plain")
    run(root, "context", code=2)
    run(root, "context", "web", "--root", "..", code=2)
    run(root, "context", "nonsense", code=2)
    run(root, "--json", "migrate", code=2)
    assert not list(root.iterdir())
    assert "dsprout new" in run(root, "--help=plain")
    assert "--authenticated" in run(root, "new", "--help=plain")
    args = ["book", "--preview", "--json"]
    preview = run(root, "new", *args)
    assert preview == run(root, *args) == run(root, *args, cli="framework-new")
    assert not list(root.iterdir())
    run(root, "new", "book", "--json")
    app = root / "book"
    assert not (root / "new").exists()
    marker = app / ".framework-generated"
    marker.unlink()
    run(app, "serve", code=2)
    marker.symlink_to("dune")
    run(app, "inspect", code=2)
    marker.unlink()
    marker.touch()
    run(app / "bootstrap", "migrate", code=2)
    assert not (app / "_build").exists()

    # Refuse edited build inputs before Dune can evaluate any rules.
    build = app / "dune"
    original = build.read_bytes()
    build.write_bytes(original + b"\n; unreviewed change\n")
    for cmd in ("context", "verify"):
        assert json.loads(run(app, cmd, "--json", code=2))["error"]["code"] == "unsafe_application"
    run(app, "inspect", code=2)
    assert not (app / "_build").exists()
    build.write_bytes(original)
    run(app, "inspect", code=2, env=dict(env, DUNE_BUILD_DIR="other"))
    assert not (app / "other").exists()
    (app / "_build").symlink_to(root)
    run(app, "inspect", code=2)
    (app / "_build").unlink()
    assert not (app / "_build").exists()

    run(app, "test", "--root", "..", code=2, env=env)
    run(app, "build", env=env)
    run(app, "test", env=env)
    assert "make:job" in run(app, "list", env=env)
    exe = app / "_build/default/bootstrap/main.exe"
    for cmd in ("inspect", "capabilities", "schema"):
        expected = run(app, cmd, "--json", cli=exe, env=env)
        assert run(app, cmd, "--json", env=env) == expected
    assert run(app, "list", "--json", env=env) == run(app, "inspect", "--json", env=env)
    manifest = json.loads(run(app, "inspect", "--json", env=env))["data"]
    output = run(app, "context", "--json", env=dict(env, FRAMEWORK_DATABASE_URL="private-sentinel"))
    assert "private-sentinel" not in output and len(output.encode()) < 8000
    ctx = json.loads(output)
    assert ctx["schema_version"] == 1 and ctx["operation"] == "context" and ctx["ok"]
    data = ctx["data"]
    assert data["topic"] == "web" and data["application"] == manifest["application"]
    for key, columns in (("routes", ["method", "path"]),
                         ("migrations", ["version", "name", "checksum"]), ("jobs", ["name"])):
        assert data[key] == [[entry[k] for k in columns] for entry in manifest[key]]
    for topic in ("data", "account", "web", "queue"):
        ref = json.loads(run(app, "context", topic, "--json", env=env))["data"]
        assert ref["topic"] == topic and ref["reference"]
    run(root, "new", "private-book", "--authenticated")
    private = root / "private-book"
    ref = run(private, "context", env=env)
    assert "Account_page.routes" in ref and "/account/notes" in ref and "dsprout verify" in ref
    assert len(ref.encode()) < 8000
    # A release-only failing test must not be hidden by a successful dev run.
    with (private / "dune").open("a") as rules:
        rules.write("\n(rule (alias runtest) (enabled_if (= %{profile} release))"
                    " (action (diff README.md AGENTS.md)))\n")
    run(private, "pin-inputs", cli="framework-policy", env=env)
    failure = json.loads(run(private, "verify", "--json", code=2, env=env))["error"]
    assert failure["code"] == "verification_failed" and "release" in failure["message"]
    # Only the installed reference is included. Reject malformed and excessive
    # output from a project, even when the child exits successfully.
    (private / "ACCOUNT.md").write_text("local-sentinel")
    assert "local-sentinel" not in run(private, "context", env=env)
    for expr in ('"{}"', "String.make 1100000 'x'"):
        (private / "bootstrap/main.ml").write_text(f"let () = print_endline ({expr})\n")
        failure = json.loads(run(private, "context", "--json", code=2, env=env))["error"]
        assert failure["code"] == "inspection_failed"
    # Force both profiles and keep the compiled verify protocol for scripts.
    assert "dev" in (summary := run(app, "verify", env=env)) and "release" in summary
    assert len(summary) < 240
    assert run(app, "verify", "--json", env=env) == run(app, "verify", "--examples", "--json", cli=exe, env=env)
    version, _, checksum = data["migrations"][0]
    pin = ["verify", "--expect-migration-version", version, "--expect-checksum", checksum, "--json"]
    assert run(app, *pin, env=env) == run(app, *pin, cli=exe, env=env)
    pin[-2] = "0" * 64
    assert not json.loads(run(app, *pin, env=env, code=2))["ok"]
    help_text = run(app, "migrate", "--help=plain", env=env)
    assert "--pretend" in help_text and "dsprout migrate" in help_text
    run(app, "migr", code=124, env=dict(env, CMDLINER_LEGACY_PREFIXES="1"))
    assert not (app / "migr").exists()
    assert json.loads(run(app, "migrate", "--json", env=env, code=3))["error"]["code"] == "production_guard"
    serve(env, "dsprout", app, "/", "book")
    args = ["send_receipt", "--job-version", "1", "--json"]
    plan = json.loads(run(app, "make:job:preview", *args))["data"]
    target = app / plan["path"]
    assert not target.exists()
    run(app, "make:job", "invalid;touch injected", "--job-version", "1", "--json", code=2)
    assert not (app / "injected").exists()
    run(app, "make:job", *args)
    assert target.read_text() == plan["source"]
    run(app, "make:job", *args, code=5)
    assert target.read_text() == plan["source"]
    target.unlink()
    subprocess.run([sys.executable, "-B", ROOT / "test/with_postgres.py",
                    sys.executable, "-B", Path(__file__).resolve(), app],
                   env=env, check=True, timeout=180)
    # Never launch a stale binary after a failed rebuild.
    (app / "bootstrap/main.ml").write_text("let =")
    assert json.loads(run(app, "inspect", "--json", code=2))["error"]["code"] == "build_failed"
    assert json.loads(run(app, "context", "--json", code=2))["error"]["code"] == "build_failed"
    failure = json.loads(run(app, "verify", "--json", code=2))["error"]
    assert failure["code"] == "verification_failed" and "dev" in failure["message"]
    print("dsprout generation, policy, discovery, HTTP, PostgreSQL and job commands passed")


if __name__ == "__main__":
    if len(sys.argv) == 2:
        database(Path(sys.argv[1]))
    else:
        with tempfile.TemporaryDirectory(prefix="dsprout-") as temp:
            check(Path(temp).resolve())
