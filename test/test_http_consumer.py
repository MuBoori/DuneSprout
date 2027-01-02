"""Exercise the actual installed HTTP package from a separate Dune project."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from discovery_schema import DiscoverySchema

ROOT = Path(__file__).resolve().parents[1]
PACKAGES = ["framework-core", "framework-view", "framework-http"]
KIT_DEPENDENCIES = [
    *PACKAGES, "framework-policy", "framework-db", "framework-migrate", "framework-crypto",
    "framework-auth", "framework-queue", "framework-events", "framework-notifications",
    "framework-audit", "framework-console-eio", "framework-outbound", "framework-process",
]
KIT_MIGRATIONS = [
    "create_notes", "create_account_login", "create_queue_storage", "create_work_items",
    "create_event_delivery", "add_recipient_session_lock", "create_notification_inbox",
    "create_tenant_storage", "create_work_retries",
]
OWNERS = {"Eio": "Eio.Net", "Eio__Net": "Eio__Net"}

# Exercise actual declarations through ordinary, wrapped, and applicative paths.
# The boolean identifies deferred module aliases that stock Dune can resolve.
BROWSER_ALIAS = "module R = Framework_http_internal__Reply\nlet _read = R.Browser_output.private_read"
DESTINATION_ALIAS = ("module Owner = Framework_http_internal\n"
                     "let _target ~role ~name ~path = Owner.Declaration.browser_destination ~role ~name ~path")
DECLARATION_ALIAS = "module Owner = Framework_http_internal\nlet _entry = Owner.Declaration.entry"
OWNER_CASES = [
    ("let _protected = Framework_http_internal.Declaration.protected_numeric_get", False),
    ("let _bind = Framework_http_internal.Contract.bind_protected_numeric_browser", False),
    ("let _post = Framework_http_internal.Declaration.protected_post", False),
    ("let _read = Framework_http_internal.Ingress.urlencoded", False),
    ("let _install = Framework_http_internal.Reply.with_listener_request", False),
    ("let _origin = Framework_http_internal.Browser_origin.loopback", False),
    ("let _bind = Framework_http_internal.Contract.bind_linked_browser", False),
    ("let _retry = Framework_http_internal.Reply.retry_after", False),
    ("let _check = Framework_http_internal.Reply.check_browser_reservation", False),
    (BROWSER_ALIAS, True),
    (DESTINATION_ALIAS, True),
    ("let _read = Framework_http_internal.Reply.Browser_output.private_read", False),
    ("let _target ~role ~name ~path = "
     "Framework_http_internal.Declaration.browser_destination ~role ~name ~path", False),
    (DECLARATION_ALIAS, True),
    ("module R = Framework_http_internal__Reply\nlet _wire = R.wire", True),
    ("let _identity (r : Framework_http_internal.Ingress.t) = r", False),
    ("let _entry = Framework_http_internal.Declaration.entry", False),
    ("module F(X:sig type t end) = struct type t = X.t end\n"
     "let _use (v : F(Framework_http_internal.Ingress).t) = v", False),
]


FIXTURE_ACCESS = {
    "Account_service_fixture": "plan",
    "Browser_writer_fixture": "issue",
    "Browser_fixture_contract": "issue",
    "Browser_fixture_bridge": "issue_plan",
    "Browser_fixture_adapter": "issue",
    "Browser_fixture_root": "delivery",
}
PRIVATE_ACCESS = {
    **FIXTURE_ACCESS,
    "Framework_crypto_bootstrap": "Provisioning.token_to_wire",
    "Framework_crypto_persistence": "Password.record_to_string",
    "Framework_http_bootstrap": "run",
    "Account_bootstrap": "with_live",
    "Account_browser": "routes",
    "Account_browser__Account_bridge": "issue_plan",
    "Account_model": "Email.of_string",
    "Account_credentials": "Provisioning.insert",
    "Admission": "reserve_login",
    "Account_service": "login",
    "Framework_db": "Postgres.Adapter.exec",
    "Portable_keyset": "public",
    "Framework_migrate": "Migrator.up",
}
PUBLIC_PRELUDE = "module Public = Framework_http.Http\nlet report = Public.text \"ok\"\n"
ISSUE_ALIAS = "module R = Framework_http_internal__Reply\nlet issue = R.after_confirmed_issue"


def check_fixture_absence(paths):
    for path in paths:
        lower = str(path).lower()
        if any(name in lower for name in ("browser_fixture_", "browser_writer_fixture", "test_auth_transport", "account_login_setup", "test_account_schema",
                                          "fixture_coordinator", "storage_quota_", "test_storage_admission",
                                          "test_account_admission", "account_service_fixture", "test_account_sessions", "test_account_processes",
                                          "test_account_transactions", "account_commit_gate", "account_observed",
                                          "startup_observed", "observed_main", "test_account_wire", "test_listener_limits", "test_account_startup",
                                          "test_account_browser", "installed_auth_consumer", "auth_consumer",
                                          "account_unknown_count", "account_expiry_control", "account_commit_observation")):
            raise AssertionError("private fixture in installation")


def qualify_delivery_sources(project, targets, env):
    controllers = project / "examples/demo/controllers"
    helper = controllers / "qualification.ml"
    original = helper.read_bytes() if helper.exists() else None
    # Compile the exact ordinary selector and its authored interface as an
    # ordinary member of the supported package. No initializer is evaluated.
    selector = controllers / "browser_selection.ml"
    for suffix in [".ml", ".mli"]:
        shutil.copyfile(ROOT / ("test/browser_fixture_controller" + suffix), selector.with_suffix(suffix))
    helper.write_text(PUBLIC_PRELUDE + "let route ep = Public.route ep Browser_selection.select\n")
    for target in targets:
        run(target, project, env)
    try:
        cases = [(ISSUE_ALIAS, "ordinary-typecheck examples/demo/controllers/qualification.ml"),
                 ("module R = Framework_http_internal__Reply\nlet wire = R.wire",
                  "ordinary-typecheck examples/demo/controllers/qualification.ml"),
                 ("let fake : Public.response = ()", "Public.response"),
                 ("let export (x:Public.response) = Marshal.to_string x []",
                  "restricted-module examples/demo/controllers/qualification.ml")]
        for module, value in PRIVATE_ACCESS.items():
            cases.append((f"let denied = {module}.{value}", "Unbound module " + module))
            cases.append((f"module Private = {module}\nlet denied = Private.{value}",
                          module + ", which is missing"))
        for source, reason in cases:
            helper.write_text(PUBLIC_PRELUDE + source + "\n")
            for target in targets:
                try:
                    run(target, project, env, rejection=reason)
                except AssertionError as error:
                    raise AssertionError(f"{target[-1]} failed to reject {source!r} as expected") from error
            print(f"{targets[-1][-1]}: {source.splitlines()[-1]} rejected ({reason})", flush=True)
    finally:
        if original is None:
            helper.unlink()
        else:
            helper.write_bytes(original)
        selector.unlink()
        selector.with_suffix(".mli").unlink()
    for target in targets:
        run(target, project, env)


def run(command, cwd, env, *, rejection=None, exact_line=False):
    result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, timeout=180)
    output = result.stdout + result.stderr
    if rejection:
        matched = rejection in (output.splitlines() if exact_line else output)
        if result.returncode == 0 or not matched:
            raise AssertionError(f"Expected compiler diagnostic {rejection!r} (exit {result.returncode})\n{output}")
    elif result.returncode:
        raise AssertionError(f"{command[0]} exited {result.returncode}\n{output}")
    return result.stdout


def qualify_interface_link(project, targets, env, *, raw_build=None):
    helper = project / "examples/demo/controllers/qualification.ml"
    interface = helper.with_suffix(".mli")
    impl = ('module Public = Framework_http.Http\n'
            'module M = struct let count = function true -> 1 | false -> 0 end\n'
            'let report = Public.text "ok"\n')
    intf = ('module Selected := Stdlib.String\n'
            'module Public = Framework_http.Http\n'
            'module M : module type of struct let count = function true -> 1 | false -> 0 end\n'
            'val report : Public.response\n')
    helper.write_text(impl)
    interface.write_text(intf)
    for target in targets:
        run(target, project, env)
    obj = "examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__Qualification"
    interface.write_text(intf.replace("Stdlib.String", "Stdlib.Scanf"))
    if raw_build:
        run([*raw_build, obj + ".cmti", obj + ".cmt"], project, env)
    diagnostic = "restricted-module " + interface.relative_to(project).as_posix()
    for target in targets:
        run(target, project, env, rejection=diagnostic, exact_line=True)
        print(f"module substitution: {target[-1]} rejected {diagnostic}", flush=True)
    interface.write_text(intf)
    for target in targets:
        run(target, project, env)
    for path, clean in [(helper, impl), (interface, intf)]:
        source_path = path.relative_to(project).as_posix()
        partial = clean.replace(" | false -> 0", "")
        if raw_build:
            path.write_text(partial)
            run([*raw_build, obj + ".cmti", obj + ".cmt"], project, env,
                rejection="Error (warning 8 [partial-match])")
        for label, source in [
            ("enabling", clean.replace("let count", 'let[@warning "+8"] count')),
            ("suppression", partial.replace("let count", 'let[@warning "-8"] count')),
        ]:
            path.write_text(source)
            if raw_build:
                run([*raw_build, obj + ".cmti", obj + ".cmt"], project, env)
                print(f"{label}: raw CMTI and CMT built for {source_path}", flush=True)
            rejection = "warning-override " + source_path
            for target in targets:
                run(target, project, env, rejection=rejection, exact_line=True)
                print(f"{label}: {target[-1]} rejected {rejection}", flush=True)
            path.write_text(clean)
            for target in targets:
                run(target, project, env)
    assert (project / "_build/default/config/http-boundary/demo-boundary.checked").read_text().strip() == "ok"


def qualify_demo_archive_gate(project, profile, env):
    # Exercise the usual executable target. Verify the dependency proof on its
    # existing HTTP gate, alongside the policy and strict visibility fixtures.
    run(["dune", "build", "--root", ".", "--profile", profile, "examples/demo/main.exe"], project, env)
    target = "_build/default/config/http-boundary/demo-boundary.checked"
    rules = json.loads(run(["dune", "describe", "rules", "--root", ".", "--profile", profile,
                            "--format=json", target], project, env))
    gate, = [rule for rule in rules if target in rule["targets"]["files"]]
    deps = {entry["File"][1] for entry in gate["deps"] if "File" in entry}
    controller = "_build/default/examples/demo/controllers"
    expected = {f"{controller}/demo_controllers{suffix}" for suffix in (".cma", ".cmxa", ".a")}
    assert expected <= deps, ("linked ordinary archives omitted from the HTTP gate", sorted(expected - deps))
    selectors = {(entry["glob"]["dir"][1], entry["glob"]["predicate"])
                 for entry in gate["deps"] if "glob" in entry}
    objects = f"{controller}/.demo_controllers.objs"
    assert {(f"{objects}/byte", "*.cmo"), (f"{objects}/native", "*.cmx"),
            (f"{objects}/native", "*.o")} <= selectors, "linked object selectors missing from the HTTP gate"

    # Replay the exact Dune checker command against a replaced, otherwise
    # well-formed archive while preserving the original typed artifacts.
    run(["dune", "build", "--root", ".", "--profile", profile,
         "examples/assets_starter/routes/starter_routes.a"], project, env)
    action, directory, execution = gate["action"]
    redirect, stamp, command = execution
    assert action == "chdir" and redirect == "with-stdout-to" and stamp == "demo-boundary.checked"
    assert command[0] == "run" and "--verify-link" in command
    archive = project / controller / "demo_controllers.a"
    alternate = project / "_build/default/examples/assets_starter/routes/starter_routes.a"
    saved = archive.with_suffix(".saved")
    archive.rename(saved)
    try:
        shutil.copyfile(alternate, archive)
        run(command[1:], project / directory, env, rejection="native-archive-payload")
    finally:
        archive.unlink(missing_ok=True)
        saved.rename(archive)

    sources = project / "examples/demo/controllers"
    app = sources / "app.ml"
    helper = sources / "provenance_view.ml"
    interface = sources / "provenance_view.mli"
    original = app.read_text()
    assert not helper.exists() and not interface.exists()
    try:
        app.write_text(original.replace("let home_page ~title ~description =",
            "let home_page ~title ~description =\n  let description = Provenance_view.decorate description in"))
        helper.write_text("let decorate title = title\n")
        interface.write_text("val decorate : string -> string\n")
        build = ["dune", "build", "--root", ".", "--profile", profile, "examples/demo/main.exe"]
        run(build, project, env)
        info = run(["ocamlobjinfo", str(archive.with_suffix(".cmxa"))], project, env)
        assert "Name: Demo_controllers__Provenance_view" in info
        helper.write_text('let decorate title = ignore (Sys.getenv_opt "POLICY_PROVENANCE_PROBE"); title\n')
        run(build, project, env, rejection="restricted-module examples/demo/controllers/provenance_view.ml",
            exact_line=True)
    finally:
        helper.unlink(missing_ok=True)
        interface.unlink(missing_ok=True)
        app.write_text(original)


def qualify_workspace(producer, profile, env):
    qualify_demo_archive_gate(producer, profile, env)
    build = ["dune", "build", "--profile", profile]
    gate = "config/http-boundary/demo-boundary.checked"
    controllers = producer / "examples/demo/controllers"
    helper = controllers / "qualification.ml"
    stanza = controllers / "dune"
    strict = stanza.read_text()
    sentinel = 'module Public = Framework_http.Http\nmodule Text = String\nlet report = Public.text (Text.trim " ok ")\n'
    app = controllers / "app.ml"
    original_app = app.read_bytes()
    helper.write_text(sentinel)
    with app.open("ab") as source:
        source.write(b"\nlet qualification_report = Qualification.report\n")
    run([*build, gate], producer, env)
    built = producer / "_build/default"
    run([sys.executable, "test/test_demo_boundary.py", built / "bin/demo_boundary_check.exe", built],
        producer, env)
    app.write_bytes(original_app)
    helper.write_text(sentinel + "let forwarded () = Sys.word_size\n")
    run([*build, gate], producer, env, rejection="restricted-module examples/demo/controllers/qualification.ml")
    for name, owner in OWNERS.items():
        helper.write_text(sentinel + f"let loopback = {owner}.Ipaddr.V4.loopback\n")
        artifact = "examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__Qualification.cmt"
        run([*build, artifact], producer, env, rejection=f"Unbound module {name}")
        stanza.write_text(strict.replace("framework_http", "framework_http eio"))
        run([*build, artifact], producer, env)
        run([*build, gate], producer, env, rejection="configuration-digest examples/demo/controllers/dune")
        stanza.write_text(strict)
    for expression, deferred in OWNER_CASES:
        helper.write_text(sentinel + expression + "\n")
        if deferred:
            run([*build, artifact], producer, env)
            run([*build, gate], producer, env, rejection="ordinary-typecheck examples/demo/controllers/qualification.ml")
            run([*build, "examples/demo/main.exe"], producer, env, rejection="ordinary-typecheck")
        else:
            run([*build, artifact], producer, env, rejection="Unbound module Framework_http_internal")
            run([*build, "examples/demo/main.exe"], producer, env,
                rejection="Unbound module Framework_http_internal")
        # Every fixture must be well-typed when the owner is an explicit dependency.
        stanza.write_text(strict.replace("framework_http", "framework_http framework_http_internal"))
        run([*build, artifact], producer, env)
        stanza.write_text(strict)
    helper.write_text(sentinel)
    qualify_delivery_sources(producer, [[*build, gate], [*build, "examples/demo/main.exe"]], env)
    qualify_interface_link(producer, [[*build, gate], [*build, "examples/demo/main.exe"]], env,
                           raw_build=build)
    helper.with_suffix(".mli").unlink()
    helper.unlink()
    nested = controllers / "nested"
    nested.mkdir()
    for basename, contents in [("dune", "; extra stanza file\n"), ("dune-project", "(lang dune 3.20)\n")]:
        config = nested / basename
        config.write_text(contents)
        run([*build, gate], producer, env, rejection="unclassified-source examples/demo/controllers/nested/" + basename)
        config.unlink()
    nested.rmdir()
    # Standard module discovery picks up this Dune target just like a handwritten helper.
    body = producer / "controller-fixture.txt"
    body.write_text("let value = 1\n")
    stanza.write_text(strict + "\n(rule (target generated.ml) "
                      "(action (copy %{dep:../../../controller-fixture.txt} %{target})))\n")
    layout = producer / "config/demo-boundary.json"
    original = layout.read_text()
    inventory = json.loads(original)
    inventory["configuration"]["examples/demo/controllers/dune"] = hashlib.sha256(stanza.read_bytes()).hexdigest()
    layout.write_text(json.dumps(inventory))
    run([*build, gate], producer, env, rejection="generated-membership examples/demo/controllers/generated.ml")
    inventory["generated_ordinary"].append({"output": "examples/demo/controllers/generated.ml",
                                           "stanza": "examples/demo/controllers/dune"})
    layout.write_text(json.dumps(inventory))
    run([*build, gate], producer, env)
    body.write_text("let forwarded () = Sys.word_size\n")
    run([*build, gate], producer, env, rejection="restricted-module examples/demo/controllers/generated.ml")
    body.write_text("let value = 1\n")
    interface_body = producer / "interface-fixture.txt"
    interface_body.write_text('val value : int [@@warning "+8"]\n')
    stanza.write_text(stanza.read_text() + "\n(rule (target generated.mli) "
                      "(action (copy %{dep:../../../interface-fixture.txt} %{target})))\n")
    inventory["configuration"]["examples/demo/controllers/dune"] = hashlib.sha256(stanza.read_bytes()).hexdigest()
    inventory["generated_ordinary"].append({"output": "examples/demo/controllers/generated.mli",
                                           "stanza": "examples/demo/controllers/dune"})
    layout.write_text(json.dumps(inventory))
    run([*build, gate], producer, env, rejection="warning-override examples/demo/controllers/generated.mli",
        exact_line=True)
    interface_body.write_text("val value : int\n")
    run([*build, gate, "examples/demo/main.exe"], producer, env)
    interface_body.unlink()
    stanza.write_text(strict)
    layout.write_text(original)
    body.unlink()
    run([*build, gate], producer, env)
    print(f"{profile}: workspace App used its new helper and isolated compiler tests passed; strict transport references rejected; "
          "direct transport controls compiled and the modified stanza failed the gate; generated source approval and scanning passed")


def qualify_registration(producer, profile, env):
    build = ["dune", "build", "--profile", profile]
    gate = "config/http-boundary/demo-boundary.checked"
    main = "examples/demo/main.exe"
    app = producer / "_build/default" / main
    version, name = "20261203123456", "create_widgets"
    module = f"m{version}_{name}"
    src = f"database/migrations/{module}.ml"
    run([*build, main], producer, env)
    run([app, "make:migration", name, "--migration-version", version, "--json"], producer, env)
    # Generation alone leaves the manifest and root build membership alone.
    run([*build, gate], producer, env)
    if (producer / "_build/default/examples/demo" / (module + ".ml")).exists():
        raise AssertionError("unregistered migration appeared in the trusted build directory")
    migration = producer / src
    migration.write_text(migration.read_text().replace('Query.table "create_widgets"', 'Query.table "widgets"'))
    stanza = producer / "examples/demo/dune"
    auth_module = "m20261204010000_create_account_login"
    stanza_text = stanza.read_text()
    assert stanza_text.count(f" {auth_module} ") == 1
    stanza.write_text(stanza_text.replace(f" {auth_module} ", f" {module} {auth_module} ")
                      + f"\n(copy_files ../../{src})\n")
    manifest = producer / "examples/demo/app_migrations.ml"
    auth_entry = f"  {auth_module.capitalize()}.migration;"
    manifest_text = manifest.read_text()
    assert manifest_text.count(auth_entry) == 1
    manifest.write_text(manifest_text.replace(auth_entry, f"  {module.capitalize()}.migration;\n{auth_entry}"))
    layout = producer / "config/demo-boundary.json"
    inventory = json.loads(layout.read_text())
    inventory["configuration"]["examples/demo/dune"] = hashlib.sha256(stanza.read_bytes()).hexdigest()
    layout.write_text(json.dumps(inventory))
    run([*build, gate], producer, env, rejection="root-membership examples/demo/" + module + ".ml")
    inventory["external_migrations"].append({"source": src, "destination": module + ".ml"})
    layout.write_text(json.dumps(inventory))
    trust = producer / "config/trusted-modules.md"
    anchor = "`examples/demo/app_migrations.ml` |"
    trust_text = trust.read_text()
    assert trust_text.count(anchor) == 1
    trust.write_text(trust_text.replace(anchor, f"`examples/demo/app_migrations.ml`, `{src}` |"))
    repo = "test/test_repository.exe"
    run([*build, main, repo, gate], producer, env)
    [snapshot] = json.loads(run([app, "migrate:snapshots", "--json"], producer, env))["data"]
    assert snapshot["name"] == "demo_initial_six" and snapshot["matches_manifest"] is False
    cluster = [sys.executable, "test/with_postgres.py"]
    run([*cluster, producer / "_build/default" / repo], producer, env)
    preview = run([*cluster, app, "migrate", "--pretend", "--json"], producer, env)
    envelope = json.loads(preview.splitlines()[-1])
    steps = envelope["data"]
    expected_names = [KIT_MIGRATIONS[0], name, *KIT_MIGRATIONS[1:]]
    if (not envelope["ok"] or [step["name"] for step in steps] != expected_names
            or not any('CREATE TABLE "public"."widgets"' in statement for statement in steps[1]["sql"])):
        raise AssertionError("registered sample missing from the disposable cluster migration preview")
    print(f"{profile}: generated source had no role; unregistered copy rejected; registered "
          "migration, gate, repository checks and disposable cluster preview passed")


def postgres_environment(env, checkout):
    local = checkout / ".postgres/install/bin"
    if (local / "initdb").is_file():
        env.setdefault("PG_BINDIR", str(local))


def copy_project(project):
    project.mkdir()
    # Installed packages include the audit guide and nested queue schemas.
    for path in ["bin", "config", "lib", "examples", "test", "database", "docs"]:
        shutil.copytree(ROOT / path, project / path)
    for path in [ROOT / "dune", ROOT / "dune-project", ROOT / "LICENSE", *ROOT.glob("*.opam")]:
        shutil.copyfile(path, project / path.name)


def qualify_kit_package(base, stage, profile, env):
    kit = base / "kit"
    copy_project(kit)
    command = ["dune", "build", "-p", "framework-kit", "framework-kit.install"]
    run(command, kit, env)
    built = kit / "_build/default"
    info = run(["ocamlobjinfo", built / "examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__App.cmt"],
               kit, env)
    def paths(info, field):
        return set(next(line for line in info.splitlines() if line.startswith("  " + field + ":")).split()[1:])
    assert {str(stage / "lib" / pkg) for pkg in PACKAGES} <= paths(info, "Visible")
    assert str(stage / "lib/framework-http/internal") in paths(info, "Hidden")
    assert (built / "config/http-boundary/demo-boundary.checked").read_text().strip() == "ok"
    routes = json.loads(run([built / "examples/demo/main.exe", "routes", "--json"], kit, env))
    assert routes["ok"] and routes["data"]["manifest_version"] == 11
    manifest_data = json.loads(run([built / "examples/demo/main.exe", "inspect", "--json"], kit, env))["data"]
    assert manifest_data["manifest_version"] == 30
    assert manifest_data["routes"] == routes["data"]["routes"]
    localized = next(route for route in manifest_data["routes"] if route["name"] == "localized.title")
    assert localized["path"] == "/localized"
    assert localized["language_preferences"] == {
        "header": "accept-language", "max_bytes": 256, "max_ranges": 16,
        "field_occurrences": "combine_in_order", "invalid_ranges": "ignore",
        "duplicate_ranges": "highest_quality_zero_excludes", "over_limit": "ignore_header",
    }
    assert [job["name"] for job in manifest_data["jobs"]] == ["demo.audit_report", "demo.deliver_inbox_notice", "demo.index_report", "demo.process_work_item"]
    [notice, event] = manifest_data["events"]
    assert notice["name"] == "demo.account_notice_requested"
    assert [item["job"]["name"] for item in notice["listeners"]] == ["demo.deliver_inbox_notice"]
    assert event["name"] == "demo.report_requested"
    assert [(listener["job"]["name"], listener["slot"], listener["order"]) for listener in event["listeners"]] == [
        ("demo.index_report", 0, 0), ("demo.audit_report", 1, 1)]
    assert {"event:publish", "event:status", "queue:submit", "queue:status", "queue:prune", "queue:work"} <= {cmd["name"] for cmd in manifest_data["commands"]}
    helper = kit / "examples/demo/controllers/qualification.ml"
    qualify_delivery_sources(kit, [command], env)
    check_fixture_absence((built / "framework-kit.install").read_text().splitlines())
    for expression in (BROWSER_ALIAS, DESTINATION_ALIAS, DECLARATION_ALIAS):
        helper.write_text(PUBLIC_PRELUDE + expression + "\n")
        run(command, kit, env, rejection="ordinary-typecheck examples/demo/controllers/qualification.ml")
    qualify_interface_link(kit, [command], env)
    info = run(["ocamlobjinfo", built / "examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__Qualification.cmti"],
               kit, env)
    assert {str(stage / "lib" / pkg) for pkg in PACKAGES} <= paths(info, "Visible")
    assert str(stage / "lib/framework-http/internal") in paths(info, "Hidden")
    print(f"{profile} dependencies, release Kit package: qualified complete interface and implementation; "
          "both warning attributes rejected at the actual package link")
    print(f"{profile}: actual Kit package target linked with installed facades and hidden owner; "
          "the same package target rejected the ordinary owner alias")

    helper.unlink()
    helper.with_suffix(".mli").unlink()
    run(command, kit, env)
    # The publication build above deliberately uses Dune's -p mode.
    # Exercise the live installed Kit in the same profile as its staged dependencies.
    run(["dune", "build", "--profile", profile, "--only-packages", "framework-kit",
         "framework-kit.install"], kit, env)
    info = run(["ocamlobjinfo", built / "examples/demo/controllers/.demo_controllers.objs/byte/demo_controllers__App.cmt"],
               kit, env)
    staged_paths = {path for path in paths(info, "Visible") if Path(path).is_relative_to(stage / "lib")}
    assert staged_paths == {str(stage / "lib" / package) for package in PACKAGES}
    assert str(stage / "lib/framework-http/internal") in paths(info, "Hidden")
    manifest = (built / "framework-kit.install").read_bytes()
    check_fixture_absence(manifest.decode().splitlines())
    run(["dune", "install", "--profile", profile, "--prefix", stage, "framework-kit"], kit, env)
    qualify_portable_cursor(base, stage, profile, env)
    staged = [path.relative_to(stage) for path in stage.rglob("*") if path.is_file()]
    check_fixture_absence(staged)
    print(f"{profile}: Kit manifest sha256={hashlib.sha256(manifest).hexdigest()}, "
          f"installed stack files={len(staged)}, fixture paths excluded, "
          "exactly three staged ordinary facade directories", flush=True)
    installed = stage / "bin/framework-demo"
    inspected = json.loads(run([installed, "inspect", "--json"], kit, env))
    routed = json.loads(run([installed, "routes", "--json"], kit, env))
    for contract, response in (("inspect-output-v30", inspected), ("routes-output-v11", routed)):
        document = json.loads(run([installed, "schema", contract, "--json"], kit, env))["data"]["document"]
        assert DiscoverySchema(document).accepts(response)
    data = inspected["data"]
    assert data == manifest_data and routed == routes and len(data["routes"]) == 15
    [snapshot] = json.loads(run([installed, "migrate:snapshots", "--json"], kit, env))["data"]
    assert snapshot["name"] == "demo_initial_six" and snapshot["matches_manifest"] is True
    assert [m["name"] for m in data["migrations"]] == KIT_MIGRATIONS
    run([sys.executable, "-B", "test/with_postgres.py", sys.executable, "-B", "test/queue/test_commands.py",
         installed, "config/postgresql/queue-grants.sql", "config/postgresql/event-grants.sql"], kit, env)
    # Setup sources and their separate executable are fixture resources only.
    producer = base / "producer"
    fixture_env = dict(env)
    fixture_env.pop("OCAMLPATH", None)
    run(["dune", "build", "--profile", profile, "test/account_login_setup.exe"], producer, fixture_env)
    result = run([sys.executable, "-B", "test/with_postgres.py", sys.executable, "-B",
                  "test/test_account_wire.py", installed, producer / "_build/default/test/account_login_setup.exe",
                  "installed", installed], kit, env)
    # Exercise the opt-in composition against the same staged framework dependencies.
    run(["dune", "build", "--profile", profile, "--only-packages", "framework-kit",
         "test/notifications/paged_demo_main.exe"], kit, env)
    notices = run([sys.executable, "-B", "test/with_postgres.py", "--owned-tree", sys.executable, "-B",
                   "test/notifications/test_browser.py", installed, producer / "_build/default/test/account_login_setup.exe",
                   "config/postgresql/queue-grants.sql", "config/postgresql/event-grants.sql",
                   "config/postgresql/notification-grants.sql", env.get("FRAMEWORK_TEST_CHROME", ""), "--if-installed",
                   "--paged-cli", built / "test/notifications/paged_demo_main.exe"],
                  kit, env)
    print(f"{profile}: installed notification workflow\n{notices}", end="", flush=True)
    print(f"{profile}: installed Kit executable and ordinary ticket selector\n{result}", end="", flush=True)


def qualify_portable_cursor(base, stage, profile, env):
    env = dict(env)
    stubs = [str(stage / "lib/stublibs")]
    if switch := env.get("OPAM_SWITCH_PREFIX"):
        stubs.append(str(Path(switch) / "lib/stublibs"))
    if inherited := env.get("CAML_LD_LIBRARY_PATH"):
        stubs.append(inherited)
    env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
    consumer = base / "portable-cursor"
    consumer.mkdir()
    shutil.copyfile(ROOT / "test/http_consumer/dune-project", consumer / "dune-project")
    shutil.copyfile(ROOT / "test/portable_keyset/server.ml", consumer / "server.ml")
    stanza = (ROOT / "test/portable_keyset/dune").read_text().split("\n\n", 1)[0]
    (consumer / "dune").write_text(stanza.replace("(modules server)", "(modules server) (modes byte exe)") + "\n")
    for binary in ("server.exe", "server.bc"):
        run(["dune", "build", "--profile", profile, binary], consumer, env)
        result = run([sys.executable, "-B", ROOT / "test/with_postgres.py", sys.executable, "-B",
                      ROOT / "test/portable_keyset/test_wire.py", consumer / "_build/default" / binary],
                     consumer, env)
        print(f"{profile}: installed {binary}: {result.strip()}", flush=True)

    (consumer / "server.ml").write_text(
        "let reject reader = Portable_keyset.shared_page reader ~grant:1L ~tenant:1L () ()\n")
    run(["dune", "build", "--profile", profile, "server.exe"], consumer, env,
        rejection="Account_service.Recipient.read Account_service.Recipient.grant")


def qualify_asset_starter(base, profile, env):
    starter = base / "asset-starter"
    starter.mkdir()
    (starter / "frontend").mkdir()
    shutil.copyfile(ROOT / "test/http_consumer/dune-project", starter / "dune-project")
    for name in ["dune", "main.ml"]:
        shutil.copyfile(ROOT / "examples/assets_starter" / name, starter / name)
    shutil.copytree(ROOT / "examples/assets_starter/routes", starter / "routes")
    env = dict(env, PATH=str(base / "stage/bin") + os.pathsep + env["PATH"])
    run(["dune", "build", "--profile", profile, "--root", ".", "main.exe"], starter, env)
    result = run([sys.executable, "-B", ROOT / "test/test_assets_wire.py",
                  starter / "_build/default/main.exe"], starter, env)
    ordinary = starter / "routes/starter_routes.ml"
    original = ordinary.read_text()
    ordinary.write_text(original + '\nlet _ = Sys.getenv_opt "FRAMEWORK_POLICY_PROBE"\n')
    try:
        run(["dune", "build", "--profile", profile, "--root", ".", "main.exe"], starter, env,
            rejection="restricted-module: starter_routes.ml")
    finally:
        ordinary.write_text(original)
    print(f"{profile}: independently installed asset starter\n{result}", end="", flush=True)


def qualify(profile, inventory_path):
    with tempfile.TemporaryDirectory(prefix="fw-http-consumer-") as temp:
        base = Path(temp).resolve()
        producer, stage, consumer = base / "producer", base / "stage", base / "consumer"
        copy_project(producer)
        env = os.environ.copy()
        env.pop("DUNE_BUILD_DIR", None)
        postgres_environment(env, ROOT)
        # Verify producer checkouts without a local install leave pg_config discovery intact.
        discovery = {k: v for k, v in env.items() if k != "PG_BINDIR"}
        postgres_environment(discovery, producer)
        assert "PG_BINDIR" not in discovery
        explicit = {"PG_BINDIR": "operator-selection"}
        postgres_environment(explicit, ROOT)
        assert explicit["PG_BINDIR"] == "operator-selection"
        for key, directory in [("FRAMEWORK_OPENSSL_PREFIX", "openssl"), ("FRAMEWORK_ARGON2_PREFIX", "argon2")]:
            local = ROOT / ".postgres" / directory
            if local.is_dir():
                env.setdefault(key, str(local))
        qualify_workspace(producer, profile, env)
        # Exercise the installed pg_config branch with an actual owned cluster.
        # The development checkout may use a private server build outside PATH.
        installed = env.get("PG_BINDIR")
        if installed:
            shims = base / "pg-discovery"
            shims.mkdir()
            config = shims / "pg_config"
            config.write_text("#!" + sys.executable + "\nimport sys\nassert sys.argv[1:] == ['--bindir']\nprint(" +
                              repr(installed) + ")\n")
            config.chmod(0o700)
            discovery["PATH"] = str(shims) + os.pathsep + discovery["PATH"]
        run([sys.executable, "test/with_postgres.py", sys.executable, "-c",
             "import os; assert os.path.isdir(os.environ['FRAMEWORK_TEST_SOCKET'])"], producer, discovery)
        qualify_registration(producer, profile, env)
        run(["dune", "build", "--profile", profile,
             *(package + ".install" for package in KIT_DEPENDENCIES)], producer, env)
        run(["dune", "install", "--profile", profile, "--prefix", stage, *KIT_DEPENDENCIES],
            producer, env)
        check_fixture_absence(path.relative_to(stage) for path in stage.rglob("*"))
        if inventory_path:
            inventory = {str(path.relative_to(stage)): hashlib.sha256(path.read_bytes()).hexdigest()
                         for path in sorted(stage.rglob("*")) if path.is_file()}
            inventory_path.write_text(json.dumps(inventory, indent=2) + "\n")
        for package in KIT_DEPENDENCIES:
            check_fixture_absence((producer / "_build/default" / (package + ".install")).read_text().splitlines())
        env["OCAMLPATH"] = os.pathsep.join(filter(None, [str(stage / "lib"), env.get("OCAMLPATH")]))
        qualify_kit_package(base, stage, profile, env)
        qualify_asset_starter(base, profile, env)
        shutil.copytree(ROOT / "test/http_consumer", consumer)
        cmd = ["dune", "build", "--profile", profile, "--root", ".", "main.exe", "main.bc"]
        project = consumer / "dune-project"
        strict = project.read_text()
        source = consumer / "main.ml"
        sentinel = source.read_text()
        run(cmd, consumer, env)
        output = run([consumer / "_build/default/main.exe"], consumer, env)
        if output != "ready\n":
            raise AssertionError("installed facade failed its positive control")
        cmts = list((consumer / "_build/default/.main.eobjs/byte").glob("*.cmt"))
        if len(cmts) != 1:
            raise AssertionError(f"expected one ordinary byte CMT, got {cmts}")
        info = run(["ocamlobjinfo", cmts[0]], consumer, env)
        visible = next(line for line in info.splitlines() if line.startswith("  Visible:")).split()[1:]
        local = ".main.eobjs/byte"
        stdlib = run(["ocamlc", "-where"], consumer, env).strip()
        expected = {local, stdlib, *(str(stage / "lib" / package) for package in PACKAGES)}
        if set(visible) != expected:
            raise AssertionError("installed consumer has unexpected visible CMI directories")
        for name, owner in OWNERS.items():
            source.write_text(sentinel + f"\nlet _loopback = {owner}.Ipaddr.V4.loopback\n")
            run(cmd, consumer, env, rejection=f"Unbound module {name}")
            # The identical expression must resolve when the consumer omits strict visibility.
            project.write_text(strict.replace("(implicit_transitive_deps false)", ""))
            run(cmd, consumer, env)
            project.write_text(strict)
        strict_compile = ["ocamlc", "-i", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for package in PACKAGES:
            strict_compile += ["-I", str(stage / "lib" / package)]
        hidden = str(stage / "lib/framework-http/internal")
        def retype(*paths, rejection=None):
            return run([*strict_compile, *paths, "-impl", str(source)], consumer, env, rejection=rejection)

        source.write_text(sentinel)
        retype("-H", hidden)
        for expression, deferred in OWNER_CASES:
            source.write_text(sentinel + "\n" + expression + "\n")
            if deferred:
                run(cmd, consumer, env)
            else:
                run(cmd, consumer, env, rejection="Unbound module Framework_http_internal")
            retype("-H", hidden, rejection="Unbound module Framework_http_internal")
            retype("-I", hidden)
            project.write_text(strict.replace("(implicit_transitive_deps false)", ""))
            run(cmd, consumer, env)
            project.write_text(strict)
            print(f"{profile}: {expression.splitlines()[-1]}: ordinary strict retype rejected; "
                  "explicit installed owner compiled", flush=True)
        typed_id_controls = [
            ('let _id : Framework_http.Http.Numeric_id.t = 1L', 'Numeric_id.t'),
            ('let _link endpoint = Framework_http.Http.numeric_link endpoint 1L', 'Numeric_id.t'),
            ('let _implicit_public = Framework_http.Http.protected_numeric_get', 'Unbound value'),
            ('let _slug : Framework_http.Http.Slug.t = "first-story"', 'Slug.t'),
            ('let _link endpoint = Framework_http.Http.slug_link endpoint "first-story"', 'Slug.t'),
            ('let _wrong_link endpoint (id : Framework_http.Http.Numeric_id.t) = Framework_http.Http.slug_link endpoint id',
             'Slug.t'),
            ('let _implicit_public = Framework_http.Http.protected_slug_get', 'Unbound value'),
        ]
        for expression, diagnostic in typed_id_controls:
            source.write_text(sentinel + "\n" + expression + "\n")
            run(cmd, consumer, env, rejection=diagnostic)
            retype("-H", hidden, rejection=diagnostic)
        source.write_text(sentinel + """
module Internal = Framework_http_internal
let _misbind (d : (Internal.Declaration.protected_access, unit) Internal.Declaration.numeric) =
  Internal.Contract.bind_public_numeric d
""")
        retype("-I", hidden, rejection="public_access")
        source.write_text(sentinel + """
module Internal = Framework_http_internal
let _misbind (d : (Internal.Declaration.protected_access, unit) Internal.Declaration.slug) =
  Internal.Contract.bind_public_slug d
""")
        retype("-I", hidden, rejection="public_access")
        for entry in ("validate", "run_validated"):
            source.write_text(sentinel + f"\nlet _restricted = Framework_http_bootstrap.{entry}\n")
            run(cmd, consumer, env, rejection="Unbound module Framework_http_bootstrap")
            retype("-H", hidden, rejection="Unbound module Framework_http_bootstrap")
        source.write_text(sentinel + "\nmodule B = Framework_http_bootstrap\nlet _restricted = B.run\n")
        run(cmd, consumer, env, rejection="Framework_http_bootstrap, which is missing")
        retype("-H", hidden, rejection="Unbound module Framework_http_bootstrap")
        source.write_text(sentinel)
        run(["dune", "build", "--profile", profile, "runner/runner.exe"], consumer, env)
        result = run([consumer / "_build/default/runner/runner.exe"], consumer, dict(env, FRAMEWORK_ENV="production"))
        if result != "composed\n":
            raise AssertionError("reviewed provider, ordinary handler and reviewed startup failed to compose")
        print(f"{profile}: installed public facade ran; strict public/wrapped transport names rejected; "
              "normal Dune aliases discriminated from mandatory strict retyping, explicit owner controls and reviewed composition passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--inventory", type=Path, help="Record SHA-256 for every staged dependency file")
    options = parser.parse_args()
    qualify(options.profile, options.inventory)
