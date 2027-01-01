"""Qualify the installed authenticated generator and its deployed application."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

from test_generator import (ROOT, check_starter_terms, installed, qualify_catalog, qualify_docs,
                            qualify_domain_limits, run, snapshot)


def generate_auth(generator, work, env, *, frontend=False):
    args = [generator, "private-notes", "--authenticated", "--json"]
    if frontend:
        args.append("--frontend")
    preview = run([*args, "--preview"], work, env)
    assert preview == run([*args, "--preview"], work, env)
    project = work / "private-notes"
    assert not project.exists()
    plan = json.loads(preview)["data"]
    assert json.loads(run(args, work, env))["ok"]
    check_starter_terms(project)
    assert snapshot(project) == {
        entry["path"]: hashlib.sha256(entry["content"].encode()).hexdigest() for entry in plan["files"]}
    assert {"app/repositories/owner_notes.ml", "config/account-grants.sql", "config/owner-notes-grants.sql"} <= set(snapshot(project))
    assert (project / "config/native-job-grants.sql").read_bytes() == (
        ROOT / "config/postgresql/native-job-grants.sql").read_bytes()
    assert "Queue_native.dispatch" in (project / "app/jobs/app_jobs.ml").read_text()
    assert (project / "config/account-rehash-grants.sql").read_bytes() == (
        ROOT / "config/postgresql/account-rehash-grants.sql").read_bytes()
    assert json.loads(run(args, work, env, code=3))["error"]["code"] == "destination_exists"
    return project


def qualify_worker_inputs(app, env, profile):
    """Observe the generated serve path before it enters Eio on fixture-only budgets."""
    main = app / "bootstrap/main.ml"
    original = main.read_text()
    read_notes = "    let* notes = read_setting environment notes_binding in"
    enter = "  | Ok (port,root,domains,account_listener,notes,workers) ->"
    assert original.count(read_notes) == original.count(enter) == 1
    configure = """
    let _ = accounts, notes in
    let sized setting slots waiting user =
      let uri = Sys.getenv setting in
      let* primary = P.Config.runtime ~max_connections:(int_of_string (Sys.getenv slots))
        ~max_waiting:waiting ~uri () in
      P.Config.local_runtime_like ~primary ~user ~uri () in
    let accounts = Result.get_ok (sized "FRAMEWORK_ACCOUNTS_DATABASE_URL" "TEST_ACCOUNT_CAP" 2 "framework_account") in
    let notes = Result.get_ok (sized "FRAMEWORK_OWNER_NOTES_DATABASE_URL" "TEST_NOTES_CAP" 7 "framework_owner_notes") in"""
    probe = """
      match workers with
      | Some slices when Sys.getenv_opt "TEST_OBSERVE_STARTUP" = Some "1" ->
          List.iter (fun (account, notes) ->
            let config = match account with Current c | Mixed c -> c | Promotion _ -> assert false in
            assert (P.Config.uses_login ~user:"framework_account" config);
            assert (P.Config.uses_login ~user:"framework_owner_notes" notes);
            Printf.printf "%d/%d %d/%d\\n" (P.Config.max_connections config) (P.Config.max_waiting config)
              (P.Config.max_connections notes) (P.Config.max_waiting notes)) slices; 0
      | _ ->"""
    build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]
    socket = app.parent / "fixture-socket"
    socket.mkdir(mode=0o700)
    def uri(role):
        return "postgresql:///?" + urlencode(dict(host=str(socket), dbname="fixture", user=role))
    settings = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account"),
                    FRAMEWORK_OWNER_NOTES_DATABASE_URL=uri("framework_owner_notes"),
                    TEST_ACCOUNT_CAP="7", TEST_NOTES_CAP="5", TEST_OBSERVE_STARTUP="1")
    try:
        # Preserve the real binding resolution before substituting the two test budgets.
        main.write_text(original.replace(read_notes, read_notes + configure).replace(enter, enter + probe))
        run(build, app, env)
        serve = [app / "_build/default/bootstrap/main.exe", "serve", "--port=0", "--assets=/missing", "--http-domains=3"]
        for mode in ("v1", "mixed"):
            assert run([*serve, "--account-passwords", mode], app, settings) == "3/1 2/3\n2/1 2/2\n2/0 1/2\n"
        for field in ("TEST_ACCOUNT_CAP", "TEST_NOTES_CAP"):
            rejected = subprocess.run(serve, cwd=app, env=dict(settings, **{field: "2"}),
                                      text=True, capture_output=True, timeout=5)
            assert (rejected.returncode, rejected.stdout, rejected.stderr) == (
                2, "", "Insufficient worker database capacity.\n")
    finally:
        main.write_text(original)
    run(build, app, env)
    print("Generated startup split account 7/2 into 3/1, 2/1, 2/0 and notes 5/7 into 2/3, 2/2, 1/2. "
          "Either binding below three connections refused before Eio startup.")


def qualify_worker_policy(app, env, profile):
    page = app / "resources/views/home_page.ml"
    original = page.read_text()
    build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]
    try:
        for owner, probe in (("Account_bootstrap", "let _ = Account_bootstrap.Budgets.create"),
                             ("Framework_crypto_bootstrap", "let _ = Framework_crypto_bootstrap.Admission.create"),
                             ("Framework_crypto_internal", "type context = Framework_crypto_internal.Native.context"),
                             ("Framework_http_bootstrap", "let _ = Framework_http_bootstrap.Worker.index"),
                             ("Framework_http_internal", "let _ = Framework_http_internal.Ingress.matching_origin")):
            page.write_text(original + "\n" + probe + "\n")
            denied = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=30)
            assert denied.returncode and f"Unbound module {owner}" in denied.stderr, (owner, denied.stderr)
    finally:
        page.write_text(original)
    run(build, app, env)
    print("Installed ordinary view refused account budget, native context, worker and private HTTP owners.")


def qualify_scope_forgery(app, env, profile):
    """The registry builds the audit scope from a plain selector, and a local selector refuses production itself."""
    main = app / "bootstrap/main.ml"
    original = main.read_text()
    build = ["dune", "build", "--profile", profile, "./bootstrap/main.exe"]
    anchor = 'write "migrate" "Apply registered migrations." "database_write" ~json:true ~scope:`Migration_previewed'
    assert original.count(anchor) == 1
    try:
        # A constant term that claims a dry run, a constant selector term and
        # a scope evaluated with Cmd.eval_value over a chosen argv and passed
        # as a constant (logging-03 residual L1) do not compile.
        write = 'let _ = write "notes:purge" "Forged." "database_write" ~json:true'
        body = '(Term.const (fun ~force:_ ~pretend:_ -> 0))'
        evaluated = ('let evaluated = match Cmd.eval_value ~argv:[|"x"; "--pretend"|] (Cmd.v (Cmd.info "x") previewed)'
                     ' with Ok (`Ok scope) -> scope | _ -> exit 99\n')
        for forged, expected in (
                (f'{write} ~scope:(Term.const (false, false)) {body}', "but an expression was expected of type selector"),
                (f'{write} ~scope:(Term.const `Migration_previewed) {body}', "but an expression was expected of type selector"),
                (evaluated + f'{write} ~scope:(Term.const evaluated) {body}', "Unbound value previewed")):
            main.write_text(original + "\n" + forged + "\n")
            refused = subprocess.run(build, cwd=app, env=env, text=True, capture_output=True, timeout=600)
            assert refused.returncode and expected in refused.stderr, (forged, refused.returncode, refused.stderr[-1500:])
        # Copied onto a production-capable write, a local selector refuses
        # production before the body runs, unaudited, with its own line. It
        # adds no flag, so the registry's --force does not exist for that
        # write: --force is a usage error that reaches no body either.
        main.write_text(original.replace(anchor, anchor.replace(
            "~scope:`Migration_previewed", '~scope:(`Local "Forged local refusal.")')))
        run(build, app, env)
        production = {key: value for key, value in env.items()
                      if key != "FRAMEWORK_ENV" and not key.startswith("FRAMEWORK_AUDIT_")}
        production["FRAMEWORK_MIGRATION_DATABASE_URL"] = "invalid"
        for setting in (production, dict(production, FRAMEWORK_ENV="production")):
            forged = subprocess.run([app / "_build/default/bootstrap/main.exe", "migrate", "--json"],
                                    cwd=app, env=setting, text=True, capture_output=True, timeout=60)
            assert (forged.returncode, forged.stdout, forged.stderr) == (2, "", "Forged local refusal.\n"), forged
            forced = subprocess.run([app / "_build/default/bootstrap/main.exe", "migrate", "--force", "--json"],
                                    cwd=app, env=setting, text=True, capture_output=True, timeout=60)
            assert (forced.returncode, forced.stdout) == (124, "") and "unknown option '--force'" in forced.stderr, forced
    finally:
        main.write_text(original)
    run(build, app, env)
    print("A constant or pre-evaluated audit scope did not compile; a copied local selector refused production"
          " before the body.")


def qualify_auth(app, env, profile, *, frontend):
    package = "app-" + app.name
    if profile != "dev":
        # Development builds turn warnings into errors: an unused generated
        # binding must fail here even when the release profile is qualified.
        run(["dune", "build", "--profile", "dev", "@all"], app, env)
    run(["dune", "build", "--profile", profile, "@all", "@runtest", package + ".install"], app, env)
    deployment = app.parent / "auth-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    exe = deployment / "bin" / package
    assets = deployment / "share" / package / "public"
    check_starter_terms(assets.parent)
    qualify_domain_limits(exe, deployment, env)
    qualify_catalog(exe, env)
    sys.path.insert(0, str(ROOT / "test"))
    from discovery_schema import DiscoverySchema
    schema = DiscoverySchema(json.loads((ROOT / "docs/inspect-output-v7.schema.json").read_text()))
    settings = dict(env, FRAMEWORK_ENV="production", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid",
                    FRAMEWORK_OWNER_NOTES_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    qualify_docs(exe, app, settings)
    discovery = json.loads(run([exe, "inspect", "--json"], deployment, settings))
    assert schema.accepts(discovery)
    verify_schema = DiscoverySchema(json.loads((ROOT / "docs/verify-output-v1.schema.json").read_text()))
    latest = discovery["data"]["migrations"][-1]
    result = json.loads(run([exe, "verify", "--expect-migration-version", latest["version"],
                             "--expect-checksum", latest["checksum"], "--json"], deployment, settings))
    assert verify_schema.accepts(result)
    assert result["data"] == {"application": discovery["data"]["application"], "migration": latest, "examples": []}
    for name in ("notes.js", "notes.css"):
        assert (assets / "static" / name).is_file() == frontend, f"installed frontend asset mismatch: {name}"
    extra = {"/notes-app", "/account/notes/data", "/build/static/notes.css", "/build/static/notes.js"} if frontend else set()
    assert {route["path"] for route in discovery["data"]["routes"]} == extra | {
        "/", "/build/static/app.css", "/login", "/logout", "/account", "/account/notes", "/account/notes/create",
        "/account/notes/update", "/account/notes/delete"}
    asset_names = ("app.css", "notes.css", "notes.js") if frontend else ("app.css",)
    for asset_name in asset_names:
        path = f"/build/static/{asset_name}"
        assert {r["method"] for r in discovery["data"]["routes"] if r["path"] == path} == {"GET", "HEAD"}
    production = subprocess.run([exe,"serve","--port","0"], cwd=deployment, env=settings,
                                text=True, capture_output=True, timeout=10)
    assert (production.returncode, production.stdout, production.stderr) == (3, "", "Production listener disabled.\n")
    # The audit cases need no browser: run them before the native browser stage.
    audited = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
                   sys.executable, "-B", ROOT / "test/application_skeleton/starter_audit.py", exe,
                   ROOT / "docs/audit-output-v4.schema.json", "--variant", "authenticated",
                   "--grants", app / "config/account-grants.sql"], deployment, env)
    print(audited.strip())
    granted = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
                   sys.executable, "-B", ROOT / "test/application_skeleton/starter_grant.py", exe,
                   "--variant", "authenticated", "--grants", app / "config/account-grants.sql"], deployment, env)
    print(granted.strip())
    qualify_scope_forgery(app, env, profile)
    observer = []
    if not frontend:
        from worker_crossover import build_observer
        observer = [build_observer(app, env, profile)]
        qualify_worker_inputs(app, env, profile)
        qualify_worker_policy(app, env, profile)
    result = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
                  sys.executable, "-B", ROOT / "test/owner_notes/test_browser.py", "--generated", exe,
                  app / "config/account-grants.sql", app / "config/owner-notes-grants.sql",
                  assets, os.environ.get("FRAMEWORK_TEST_CHROME", ""), "frontend" if frontend else "ordinary", *observer], deployment, env)
    print(result.strip())
    recovery = run([sys.executable, "-B", ROOT / "test/with_postgres.py",
                    sys.executable, "-B", ROOT / "test/test_account_setup_recovery.py",
                    "generated", exe, app / "config/account-grants.sql"], deployment, env)
    print(recovery.strip())
    if not frontend:
        print(run([sys.executable, "-B", ROOT / "test/job_scaffold/test_native.py"],
                  deployment, dict(env, NATIVE_JOB_TEST_PROFILE=profile)).strip())


def check_installed(profile, variants):
    # Install the generator once. Each independent app owns its deployment,
    # PostgreSQL clusters, browser profiles and generated source tree.
    def generate(generator, work, env):
        apps = []
        for frontend in variants:
            root = work / ("frontend" if frontend else "server")
            root.mkdir()
            apps.append((frontend, generate_auth(generator, root, env, frontend=frontend)))
        return apps

    def check(apps, env, profile):
        for frontend, app in apps:
            qualify_auth(app, env, profile, frontend=frontend)

    installed(profile, generate_project=generate, qualify=check,
              extra_packages=("framework-auth", "framework-crypto"), jobs=1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True, choices=("dev", "release"))
    variant = parser.add_mutually_exclusive_group()
    variant.add_argument("--frontend", action="store_true")
    variant.add_argument("--both", action="store_true")
    args = parser.parse_args()
    check_installed(args.profile, (True, False) if args.both else (args.frontend,))
