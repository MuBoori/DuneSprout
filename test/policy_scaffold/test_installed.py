"""Stage separate packages and qualify the exact policy in the normal installed listener."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import ROOT, installed, qualify_catalog, run


def generate(new, work, env):
    run([new, "policy-accounts", "--authenticated", "--json"], work, env)
    run([new, "policy-default", "--json"], work, env)
    return work / "policy-accounts"


def qualify(app, env, profile):
    work = app.parent
    default = work / "policy-default"
    stage_demo = Path(env["PATH"].split(os.pathsep)[0]) / "framework-demo"

    def build(project, *targets):
        return run(["dune", "build", "--profile", profile, *targets], project, env)

    for project in (default, app):
        build(project, "bootstrap/main.exe")
    exe = app / "_build/default/bootstrap/main.exe"
    default_exe = default / "_build/default/bootstrap/main.exe"
    invalid = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid",
                   FRAMEWORK_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    args = ["make:policy:preview", "owned_note", "--json"]
    preview = run([stage_demo, *args], work, invalid)
    for candidate in (default_exe, exe):
        assert run([candidate, *args], work, invalid) == preview
        metadata = json.loads(run([candidate, "inspect", "--json"], work, invalid))["data"]
        commands = {row["name"]: row["effect"] for row in metadata["commands"]}
        assert commands["make:policy:preview"] == "offline_read"
        assert commands["make:policy"] == "workspace_write"
    qualify_catalog(default_exe, env)
    qualify_catalog(exe, env)

    plan = json.loads(preview)["data"]
    for project, launcher in ((default, default_exe), (app, exe)):
        before = run([launcher, "inspect", "--json"], work, invalid)
        target = project / plan["path"]
        original = (project / "bootstrap/dune").read_bytes()
        outcome = json.loads(run([launcher, "make:policy", "owned_note", "--json"], project, invalid))["data"]
        assert outcome == {key: value for key, value in plan.items() if key != "source"}
        assert target.read_bytes() == plan["source"].encode()
        assert (project / "bootstrap/dune").read_bytes() == original
        build(project, "bootstrap/main.exe")
        assert run([launcher, "inspect", "--json"], work, invalid) == before
    target = app / plan["path"]
    (target.parent / "dune").write_text("""(library
 (name app_policies)
 (wrapped false)
 (modules owned_note_policy)
 (libraries framework-auth.service framework-db))
""")
    bootstrap = app / "bootstrap"
    shutil.copyfile(HERE / "policy_probe.ml", bootstrap / "policy_probe.ml")
    dune = bootstrap / "dune"
    dune.write_text(dune.read_text().replace(" owner_notes_browser ", " owner_notes_browser policy_probe ")
                    .replace("(libraries app_config", "(libraries app_policies app_config"))
    main = bootstrap / "main.ml"
    original = main.read_text()
    existing = "let owned_notes = Owner_notes_browser.routes"
    assert original.count(existing) == 1
    main.write_text(original.replace(existing, """let owned_notes ~pool ~select ~with_frame ~current =
  let* notes = Owner_notes_browser.routes ~pool ~select ~with_frame ~current in
  let* policies = Policy_probe.routes ~pool ~select ~with_frame ~current in
  Ok (notes @ policies)"""))

    # Even reviewed composition cannot turn a read grant into a change grant.
    probe = bootstrap / "policy_probe.ml"
    contents = probe.read_text()
    try:
        probe.write_text(contents + """
let denied (grant : Account_service.Recipient.read Account_service.Recipient.grant) ~pool =
  Owned_note_policy.change ~pool grant
""")
        denied = subprocess.run(["dune", "build", "--profile", profile, "bootstrap/main.exe"],
                                cwd=app, env=env, capture_output=True, text=True, timeout=50)
        diagnostic = denied.stderr
        assert (denied.returncode
                and any(name in diagnostic for name in ("Recipient.read", "G.read"))
                and any(name in diagnostic for name in ("Recipient.change", "G.change"))), diagnostic
    finally:
        probe.write_text(contents)

    view = app / "resources/views/home_page.ml"
    contents = view.read_text()
    try:
        view.write_text(contents + "\nlet _ = Owned_note_policy.view\n")
        denied = subprocess.run(["dune", "build", "--profile", profile, "bootstrap/main.exe"],
                                cwd=app, env=env, capture_output=True, text=True, timeout=50)
        assert denied.returncode and "Unbound module Owned_note_policy" in denied.stderr, denied.stderr
    finally:
        view.write_text(contents)

    ordinary_probe = default / "scaffold_boundary"
    ordinary_probe.mkdir()
    (ordinary_probe / "dune").write_text("(library (name probe) (libraries framework-policy.scaffold))\n")
    (ordinary_probe / "probe.ml").write_text("let emitter = Policy_scaffold.plan\n")
    artifact = "scaffold_boundary/.probe.objs/byte/probe.cmt"
    build(default, artifact)
    rejected = subprocess.run(["framework-policy", default / "_build/default" / artifact],
                              cwd=default, env=env, capture_output=True, text=True, timeout=20)
    assert rejected.returncode and "restricted-module" in rejected.stderr, rejected.stderr

    package = "app-" + app.name
    build(app, package + ".install")
    deployment = work / "policy-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    launcher = deployment / "bin" / package
    prove = json.loads(run([launcher, "inspect", "--json"], deployment, invalid))["data"]["routes"]
    declared = {(route["path"], route["method"], route["access"]["policy"])
                for route in prove if route["name"].startswith("fixture.policy.")}
    assert declared == {
        ("/account/policy-note", "GET", "fixture.policy.owned_note"),
        ("/account/policy-note/change", "POST", "fixture.policy.owned_note"),
        ("/account/policy-mismatch", "GET", "fixture.policy.owned_note"),
    }
    assets = deployment / "share" / package / "public"
    result = run([sys.executable, "-B", ROOT / "test/with_postgres.py", sys.executable, "-B",
                  Path(__file__).resolve(), "--owned", launcher, assets], deployment, env)
    print(result.rstrip())


def owned(exe, assets):
    sys.path.insert(0, str(ROOT / "test"))
    import test_account_catalog as catalog
    import test_account_wire as wire

    catalog.require_owned_environment()
    env = wire.environment("test", FRAMEWORK_ASSET_ROOT=str(assets),
                           FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
    migrate = dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])
    assert json.loads(run([exe, "migrate", "--json"], exe.parent, migrate))["ok"]
    catalog.psql("MIGRATION", (ROOT / "config/postgresql/account-grants.sql").read_text())
    catalog.psql("ADMIN", """CREATE ROLE framework_owner_notes LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_owner_notes""")
    catalog.psql("MIGRATION", (ROOT / "config/postgresql/owner-notes-grants.sql").read_text())
    env["FRAMEWORK_OWNER_NOTES_DATABASE_URL"] = "postgresql:///?" + urlencode(
        dict(host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_owner_notes"))
    accounts = [(address, secrets.token_urlsafe(32)) for address in ("first@example.test", "second@example.test")]
    setup = dict(env, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    for address, password in accounts:
        provisioned = subprocess.run([exe, "account:setup", address], env=setup,
                                     input=password.encode(), capture_output=True, timeout=15)
        assert provisioned.returncode == 0
    with wire.server("--port", "0", env=env, exe=exe) as port:
        def login(account):
            pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
            return wire.pair_redirect(wire.request(port, "POST", "/login", pair=pair, form=dict(
                _token=pair["csrf"], email=account[0], password=account[1])), "/account")

        def post(path, pair, body, token=None):
            return wire.request(port, "POST", path, pair=pair,
                                form={"_token": token or pair["csrf"], "body": body})

        def read(path, pair):
            return wire.request(port, "GET", path, pair=pair)

        def projection(path, pair):
            status, headers, payload = read(path, pair)
            assert status == 200 and not headers.get_all("Set-Cookie") and not headers.get_all("Location")
            assert headers.get_all("Referrer-Policy") == ["no-referrer"]
            assert headers.get_all("Cache-Control") == ["no-store"]
            return payload

        first, second = [login(account) for account in accounts]
        for pair, text in ((first, "owned policy fixture"), (second, "other private row")):
            wire.clean(post("/account/notes/create", pair, text), 303, "/account/notes")
        path = "/account/policy-note"
        assert b"owned policy fixture" in projection(path, first)
        wire.clean(read(path, None), 403)
        wire.clean(read(path, second), 403)
        wire.clean(read("/account/policy-mismatch", first), 403)
        wire.clean(post(path + "/change", second, "forged change"), 403)
        wire.clean(post(path + "/change", first, "forged csrf", second["csrf"]), 403)
        wire.clean(post(path + "/change", first, "authorized change"), 303, path)
        assert b"authorized change" in projection(path, first)
        wire.pair_redirect(wire.request(port, "POST", "/logout", pair=first,
            form={"_token": first["csrf"]}), "/login", clear=True)
        wire.clean(post(path + "/change", first, "revoked change"), 403)
        assert catalog.psql("MIGRATION", "SELECT revision || ':' || body FROM fw_owner_notes ORDER BY id") == (
            "2:authorized change\n1:other private row")
    print("Installed typed policy used owner-scoped lookup and mutation on real authenticated routes.")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--owned"]:
        owned(*(Path(value) for value in sys.argv[2:]))
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--profile", choices=["dev", "release"], required=True)
        config = parser.parse_args()
        installed(config.profile, generate_project=generate, qualify=qualify,
                  extra_packages=["framework-auth", "framework-crypto"])
