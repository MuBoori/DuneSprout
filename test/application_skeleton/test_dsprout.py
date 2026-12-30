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
    for cmd in ("serve", "migrate", "make:job", "inspect", "list"):
        refusal = json.loads(run(root, cmd, "--json", code=2))
        assert refusal["error"]["code"] == "application_required"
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
    print("dsprout generation, policy, discovery, HTTP, PostgreSQL and job commands passed")


if __name__ == "__main__":
    if len(sys.argv) == 2:
        database(Path(sys.argv[1]))
    else:
        with tempfile.TemporaryDirectory(prefix="dsprout-") as temp:
            check(Path(temp).resolve())
