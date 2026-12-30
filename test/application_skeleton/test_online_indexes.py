"""Qualify explicitly registered online plans in an independently installed starter."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode
from test_generator import ROOT, installed, run

PLAN = 'sample_notes_online'


def generate(generator, base, env):
    assert "--online-indexes" in run([generator, "--help=plain"], base, env)
    for name, flags in (
        ("sample-ordinary", []),
        ("sample-auth", ["--authenticated"]),
        ("sample-auth-online", ["--authenticated", "--online-indexes"]),
    ):
        run([generator, name, *flags, "--json"], base, env)
    args = [generator, "sample-online", "--online-indexes"]
    plan = json.loads(run([*args, "--preview", "--json"], base, env))["data"]
    assert not (base / "sample-online").exists()
    run([*args, "--json"], base, env)
    app = base / "sample-online"
    for file in plan["files"]:
        assert (app / file["path"]).read_text() == file["content"]
    return app


def qualify_cli(app, env, profile, *, enabled):
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema

    run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
    exe = app / "_build/default/bootstrap/main.exe"
    unusable = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    help_text = run([exe, "--help=plain"], app, unusable)

    def cmd(*args, code=0):
        return json.loads(run([exe, *args, "--json"], app, unusable, code))

    advertised = cmd("schema")["data"]["contracts"]
    description = cmd("inspect")
    version = description["data"]["manifest_version"]
    manifest = cmd("schema", f"inspect-output-v{version}")["data"]["document"]
    assert DiscoverySchema(manifest).accepts(description)
    actual = {entry["name"]: entry for entry in description["data"]["commands"]}
    expected_commands = {
        "migrate:index-plans": ("offline_read", []),
        "migrate:index-status": ("database_read", []),
        "migrate:index": ("database_write", [{"flag": "--pretend", "effect": "database_read"}]),
        "migrate:index-recover": ("database_write", []),
    }
    assert ("migrate-index-output-v1" in advertised) == enabled
    if enabled:
        contract = cmd("schema", "migrate-index-output-v1")["data"]["document"]
        schema = DiscoverySchema(contract)
        for name, (effect, variants) in expected_commands.items():
            assert name in help_text
            assert actual[name] == {"name": name, "effect": effect, "json_output": True, "variants": variants}
        help_apply = run([exe, "migrate:index", "--help=plain"], app, unusable)
        assert all(flag in help_apply for flag in ("--expect-checksum", "--pretend", "--force", "--json"))
        help_recovery = run([exe, "migrate:index-recover", "--help=plain"], app, unusable)
        assert all(flag in help_recovery for flag in ("--expect-attempt", "--expect-checksum",
                                                    "--confirm-oid", "--confirm-absent", "--force", "--json"))
        listing = cmd("migrate:index-plans")
        assert schema.accepts(listing) and listing["data"] == []
    else:
        assert not (set(expected_commands) & set(actual))
        assert all(name not in help_text for name in expected_commands)
        assert run([exe, "migrate:index-plans", "--json"], app, unusable, code=124) == ""
        assert cmd("schema", "migrate-index-output-v1", code=2)["error"]["code"] == "unknown_contract"


def qualify(app, env, profile):
    def build():
        run(["dune", "build", "--profile", profile, "@all", "@runtest"], app, env)

    qualify_cli(app, env, profile, enabled=True)
    qualify_cli(app.parent / "sample-auth-online", env, profile, enabled=True)
    qualify_cli(app.parent / "sample-ordinary", env, profile, enabled=False)
    qualify_cli(app.parent / "sample-auth", env, profile, enabled=False)
    print("Both installed starter profiles advertise the guarded commands and schemas only when opted in.")
    build()
    exe = app / "_build/default/bootstrap/main.exe"
    unavailable = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    empty = json.loads(run([exe, "migrate:index-plans", "--json"], app, unavailable))
    assert empty["data"] == []
    # The registry refuses an invalid FRAMEWORK_ENV for every read before
    # its body; with a valid one an unknown plan is refused offline.
    assert json.loads(run([exe, "migrate:index-status", PLAN, "--json"], app, unavailable, code=2))[
        "error"]["code"] == "invalid_environment"
    assert json.loads(run([exe, "migrate:index-status", PLAN, "--json"], app, dict(unavailable, FRAMEWORK_ENV="test"),
                          code=2))["error"]["code"] == "unknown_index_plan"
    registry = app / "bootstrap/online_index_plans.ml"
    registry.write_text(f'''module Q = Framework_db.Query
module S = Framework_db.Schema
module O = Framework_migrate.Migrator.Online
let notes = Q.table "notes"
let id = Q.column notes "id" Framework_db.Sql_type.int64
let selected = O.plan (S.Index.make ~name:"{PLAN}" (Q.desc id) [])
let plans = [selected; selected]
''')
    build()
    duplicate = json.loads(run([exe, "migrate:index-plans", "--json"], app, unavailable, code=2))
    assert duplicate["error"]["code"] == "invalid_index_registry"
    registry.write_text(registry.read_text().replace("[selected; selected]", "[selected]"))
    build()
    listing = json.loads(run([exe, "migrate:index-plans", "--json"], app, unavailable))
    plan, = listing["data"]
    assert plan["name"] == PLAN and "CREATE INDEX CONCURRENTLY" in plan["sql"]
    manifest = json.loads(run([exe, "inspect", "--json"], app, unavailable))["data"]
    commands = {command["name"]: command for command in manifest["commands"]}
    assert manifest["manifest_version"] == 7
    assert commands["migrate:index"]["variants"] == [{"flag": "--pretend", "effect": "database_read"}]
    assert commands["migrate:index"]["effect"] == commands["migrate:index-recover"]["effect"] == "database_write"
    assert commands["migrate:index-plans"]["effect"] == "offline_read"
    assert commands["migrate:index-status"]["effect"] == "database_read"
    print(run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--fsync",
               sys.executable, "-B", Path(__file__).resolve(), "--database", exe], app, env).strip())
    print(run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
               sys.executable, "-B", ROOT / "test/application_skeleton/starter_audit.py", exe,
               ROOT / "docs/audit-output-v4.schema.json", "--variant", "online"], app, env).strip())
    print(run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
               sys.executable, "-B", ROOT / "test/application_skeleton/starter_grant.py", exe,
               "--variant", "online"], app, env).strip())


def database(exe):
    sys.path.insert(0, str(ROOT / "test"))
    from account_commit_gate import owned_gate
    from discovery_schema import DiscoverySchema
    from test_account_catalog import psql, require_owned_environment

    require_owned_environment()
    env = dict(os.environ, FRAMEWORK_ENV="test",
               FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
               FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])

    def command(name, *args, code=0, settings=env):
        return json.loads(run([exe, name, *args, "--json"], Path.cwd(), settings, code))

    schema = DiscoverySchema(command("schema", "migrate-index-output-v1")["data"]["document"])

    def index(name, *args, **kwargs):
        output = command("migrate:index" + name, *args, **kwargs)
        assert schema.accepts(output), output
        return output["data"] if output["ok"] else output["error"]["code"]

    plan, = index("-plans")
    pin = ("--expect-checksum", plan["checksum"])
    command("migrate")
    psql("MIGRATION", "GRANT SELECT, INSERT ON notes TO framework_app; "
         "GRANT USAGE ON SEQUENCE notes_id_seq TO framework_app")
    command("notes:add", "before")
    ready = index("", PLAN, "--pretend", *pin)
    assert ready["state"] == "ready"
    assert psql("MIGRATION", "SELECT to_regclass('framework_internal.framework_online_indexes') IS NULL") == "t"
    assert index("", PLAN, code=2) == "index_checksum_required"
    assert index("", PLAN, "--expect-checksum", "0" * 64, code=2) == "index_checksum_mismatch"
    assert index("", PLAN, *pin, code=3,
                 settings=dict(env, FRAMEWORK_ENV="production")) == "production_guard"
    assert index("", PLAN, *pin, code=4,
                 settings=dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=env["FRAMEWORK_DATABASE_URL"])) == "index_target_unavailable"

    assert psql("MIGRATION", "SELECT to_regclass('framework_internal.framework_online_indexes') IS NULL") == "t"

    # Lose the confirmed intent acknowledgement before the nontransactional DDL.
    proxy = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
    uri = "postgresql:///?" + urlencode(dict(host=str(proxy), user="framework_migrator", dbname="framework_test"))
    with owned_gate(connections=1) as gate:
        gate.armed.set()
        with subprocess.Popen([exe, "migrate:index", PLAN, *pin, "--json"], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True,
                              env=dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=uri)) as child:
            try:
                assert gate.confirmed.wait(8)
                assert psql("MIGRATION", f"SELECT to_regclass('public.{PLAN}') IS NULL") == "t"
                gate.release.set()
                output, stderr = child.communicate(timeout=10)
                refused = json.loads(output)
                assert child.returncode == 4 and not stderr and schema.accepts(refused)
                assert refused["error"]["code"] == "commit_unknown"
            finally:
                gate.release.set()
                if child.poll() is None:
                    child.kill()
        assert gate.selected == 1 and not gate.errors
    unresolved = index("-status", PLAN)
    assert unresolved["state"] == "unresolved" and unresolved["oid"] is None
    recovery = (PLAN, *pin, "--expect-attempt", unresolved["attempt"], "--confirm-absent")
    assert index("-recover", *recovery, code=3,
                 settings=dict(env, FRAMEWORK_ENV="production")) == "production_guard"
    assert index("-recover", PLAN, *pin, "--expect-attempt", "00000000-0000-0000-0000-000000000000",
                 "--confirm-absent", code=4) == "index_attempt_changed"
    assert index("-status", PLAN) == unresolved
    recovered = index("-recover", *recovery)
    assert recovered["state"] == "ready"
    applied = index("", PLAN, *pin)
    assert applied["state"] == "applied" and applied["oid"]
    assert index("-status", PLAN) == applied
    command("notes:add", "after")
    assert [row["body"] for row in command("notes:list")["data"]] == ["before", "after"]
    assert len(command("migrate:status")["data"]) == 1
    print("Installed starter verified registration, discovery, guarded apply and unknown intent reconciliation.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--profile", choices=("dev", "release"))
    modes.add_argument("--database", type=Path)
    args = parser.parse_args()
    if args.profile:
        installed(args.profile, generate_project=generate, qualify=qualify,
                  extra_packages=("framework-auth", "framework-crypto"))
    else:
        database(args.database.resolve())
