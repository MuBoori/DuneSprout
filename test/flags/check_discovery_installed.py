"""Qualify opt-in discovery and the unmodified default in independent generated applications."""
import argparse
import json
from pathlib import Path
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/application_skeleton"))
from test_generator import STARTER_CONTRACTS, installed, repin, run
from test_discovery import DiscoverySchema, check
from test_package_inventory import units

JOB = """module D = Queue_declaration
module B = Queue_bootstrap
let checked = Result.get_ok
let codec = checked (D.Codec.enum [(), "admitted"] ~equal:( = ))
let work = checked (D.declare ~name:"flag.legacy" ~version:1 ~codec)
let binding job = B.bind job (fun _ _ -> failwith "inspection ran a handler")
let declarations = [B.Declare work]
let bindings = [binding work]
"""
ROUTED = """let channel = checked (D.Queue.make "batch")
let batch = checked (D.declare_routed_batch_job ~name:"flag.batch" ~version:1
  ~codec ~default:channel ~allow:[D.Queue.default])
let declarations = B.Declare batch :: declarations
let bindings = binding batch :: bindings
"""
REGISTER = "let registry = B.registry declarations bindings\n"


def generate(executable, work, env):
    for name, args in [("ordinary", []), ("enabled", ["--feature-flags"])]:
        parent = work / name
        parent.mkdir()
        run([executable, "flag-probe", *args], parent, env)
        app = parent / "flag-probe"
        opted_in = bool(args)
        assert (app / "bootstrap/app_flags.ml").exists() == opted_in
        for file in ["bootstrap/dune", "app-flag-probe.opam", "app-flag-probe.opam.locked"]:
            assert ("framework-flags" in (app/file).read_text()) == opted_in
    return work / "enabled/flag-probe"


def qualify(app, env, profile):
    plain = app.parents[1] / "ordinary/flag-probe"
    jobs = Path("app/jobs/app_jobs.ml")
    for root in [app, plain]:
        (root/jobs).write_text(JOB + REGISTER)
    build = ["dune", "build", "--profile", profile, "-j", "1"]
    def compile(root):
        run([*build, "app-flag-probe.install"], root, env)
        return root / "_build/default/bootstrap/main.exe"
    plain_exe = compile(plain)
    assert not {"Flag_discovery", "Flag_engine", "Flag_postgres", "Flag_memory"} & units(plain_exe)
    exe = compile(app)
    linked = units(exe)
    assert {"Flag_discovery", "Flag_engine"} <= linked and not {"Flag_postgres", "Flag_memory"} & linked
    package_dir = Path(run(["ocamlfind", "query", "framework-flags"], app, env).strip())
    installed_schema = package_dir.parents[1] / "share/framework-flags/inspect-output-v26.schema.json"
    assert installed_schema.read_bytes() == (ROOT / "docs/inspect-output-v26.schema.json").read_bytes()
    dependencies = run(["ocamlfind", "query", "-recursive", "-format", "%p",
                        "framework-flags.discovery"], app, env).splitlines()
    assert not {"framework-db", "framework-flags.postgres", "framework-flags.memory", "caqti", "eio"}.intersection(dependencies)
    safe = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="sentinel",
                FRAMEWORK_MIGRATION_DATABASE_URL="sentinel")
    catalog = app / "bootstrap/app_flags.ml"
    empty_registration = catalog.read_bytes()
    with tempfile.TemporaryDirectory(prefix="fw-flag-inspect-") as temp:
        empty = Path(temp)
        empty.chmod(0o500)
        try:
            def command(executable, *args, code=0):
                return run([executable, *args, "--json"], empty, safe, code=code)
            ordinary = command(plain_exe, "inspect")
            assert json.loads(ordinary)["data"]["manifest_version"] == 7
            assert command(exe, "inspect") == ordinary
            assert json.loads(command(plain_exe, "schema"))["data"]["contracts"] == list(STARTER_CONTRACTS)
            assert json.loads(command(exe, "schema"))["data"]["contracts"] == sorted((*STARTER_CONTRACTS, "inspect-output-v26"))
            reviewed = json.loads((ROOT/"docs/inspect-output-v26.schema.json").read_bytes())
            previous = json.loads((ROOT/"docs/inspect-output-v25.schema.json").read_bytes())
            shutil.copyfile(ROOT/"test/flags/discovery_catalog.ml", catalog)
            compile(app)
            first = json.loads(command(exe, "inspect"))
            check(first, reviewed, previous)
            job, = first["data"]["jobs"]
            assert job["name"] == "flag.legacy" and job["batch"] == {"kind": "none"} and not job["chain_step"]
            for key in ("routes", "migrations", "events", "application", "commands"):
                assert first["data"][key] == json.loads(ordinary)["data"][key]
            (app/jobs).write_text(JOB + ROUTED + REGISTER)
            catalog.write_bytes(empty_registration)
            compile(app)
            old = json.loads(command(exe, "inspect"))
            assert DiscoverySchema(previous).accepts(old)
            shutil.copyfile(ROOT/"test/flags/discovery_catalog.ml", catalog)
            compile(app)
            prefix = app.parent / "installed"
            run(["dune", "install", "--profile", profile, "--prefix", prefix, "app-flag-probe"], app, env)
            deployed = prefix / "bin/app-flag-probe"
            app_report = command(deployed, "inspect")
            assert app_report == command(exe, "inspect")
            report = json.loads(app_report)
            check(report, reviewed, previous)
            assert old["data"] | {"manifest_version": 26, "feature_flags": first["data"]["feature_flags"]} == report["data"]
            assert json.loads(command(deployed, "schema", "inspect-output-v26"))["data"] == {
                "contract": "inspect-output-v26", "document": reviewed}
            # Add both limiter key kinds through reviewed bootstrap route composition.
            bootstrap = app / "bootstrap/main.ml"
            dune = app / "bootstrap/dune"
            route_anchor = "  Web_routes.make ?assets ~bind extra"
            source = bootstrap.read_text()
            assert source.count(route_anchor) == 1
            bootstrap.write_text(source.replace(route_anchor, """  let module I = Framework_http_internal in
  let module D = I.Declaration in
  let make name declaration =
    let path = Result.get_ok (Framework_core.Safe_url.of_string ("/" ^ name)) in
    let route = Result.get_ok (declaration ~name ~path) in
    H.route (I.Contract.bind route ~prepare:(fun _ _ -> Error I.Contract.Forbidden))
      (fun () () -> failwith "offline route fixture handler") in
  let policy = Result.get_ok (D.account_rate_limit ~name:"fixture.account" ~limit:2 ~window_seconds:60) in
  let account = make "account-limit" (D.protected_account_rate_limited_get
      ~limit:policy ~policy:"accounts.authenticated") in
  let policy = Result.get_ok (D.rate_limit ~name:"fixture.peer" ~limit:3 ~window_seconds:60) in
  let peer = make "peer-limit" (D.public_rate_limited_get ~policy ~reason:"Fixture peer admission") in
  Web_routes.make ?assets ~bind (account :: peer :: extra)"""))
            dune_source = dune.read_text()
            assert dune_source.count("framework-http.bootstrap") == 1
            dune.write_text(dune_source.replace("framework-http.bootstrap",
                                                "framework-http.bootstrap framework-http.internal"))
            # bootstrap/dune is a pinned build input: record the reviewed edit.
            repin(app)
            compile(app)
            run(["dune", "install", "--profile", profile, "--prefix", prefix, "app-flag-probe"], app, env)
            with_limits = json.loads(command(deployed, "inspect"))
            v27 = json.loads((ROOT/"docs/inspect-output-v27.schema.json").read_bytes())
            selected = json.loads(command(deployed, "schema", "--operation", "inspect"))["data"]
            assert selected == {"contract":"inspect-output-v27","document":v27}
            condition = DiscoverySchema(v27)
            assert condition.accepts(with_limits)
            assert with_limits["data"]["manifest_version"] == 27
            assert with_limits["data"]["jobs"] == report["data"]["jobs"]
            assert with_limits["data"]["feature_flags"] == report["data"]["feature_flags"]
            limited = {r["name"]:r for r in with_limits["data"]["routes"] if "rate_limit" in r}
            assert limited["peer-limit"]["rate_limit"]["key"] == "direct_ipv4"
            assert limited["account-limit"]["rate_limit"]["key"] == "verified_account"
            limited["account-limit"]["access"] = {"kind":"public","reason":"Wrong identity boundary"}
            assert not condition.accepts(with_limits)
            account_and_peer = bootstrap.read_text()
            combined_anchor = "  Web_routes.make ?assets ~bind (account :: peer :: extra)"
            assert account_and_peer.count(combined_anchor) == 1
            bootstrap.write_text(account_and_peer.replace(combined_anchor, """  let policy = Result.get_ok (D.tenant_rate_limit ~name:"fixture.tenant" ~limit:4 ~window_seconds:60) in
  let prefix = Result.get_ok (Framework_core.Safe_url.of_string "/tenant-limit") in
  let tenant = Result.get_ok (D.protected_tenant_rate_limited_numeric_get
      ~limit:policy ~name:"tenant-limit" ~prefix ~parameter:"tenant" ~policy:"accounts.tenant_member") in
  let tenant = I.Contract.bind_protected_numeric_browser tenant ~with_frame:(fun _ use -> use ())
      ~prepare:(fun _ _ _ -> Error I.Contract.Forbidden) in
  let tenant = I.Contract.route_numeric tenant (fun () _ -> failwith "offline route fixture handler") in
  Web_routes.make ?assets ~bind (tenant :: account :: peer :: extra)"""))
            compile(app)
            run(["dune", "install", "--profile", profile, "--prefix", prefix, "app-flag-probe"], app, env)
            combined = json.loads(command(deployed, "inspect"))
            v28 = json.loads((ROOT/"docs/inspect-output-v28.schema.json").read_bytes())
            assert json.loads(command(deployed, "schema", "--operation", "inspect"))["data"] == {
                "contract":"inspect-output-v28","document":v28}
            assert DiscoverySchema(v28).accepts(combined)
            assert combined["data"]["jobs"] == report["data"]["jobs"]
            assert combined["data"]["feature_flags"] == report["data"]["feature_flags"]
            tenant = next(r for r in combined["data"]["routes"] if r["name"]=="tenant-limit")
            assert tenant["rate_limit"]["key"] == "verified_tenant"
            del tenant["path_parameter"]
            assert not DiscoverySchema(v28).accepts(combined)
            bootstrap.write_text(source)
            dune.write_text(dune_source)
            repin(app)
            catalog.write_text(catalog.read_text().replace("[Flag labels; Flag toggle; Flag title]", "[Flag title; Flag title]"))
            compile(app)
            refused = json.loads(command(exe, "inspect", code=2))
            assert DiscoverySchema(reviewed).accepts(refused) and refused["error"]["code"] == "invalid_flag_catalog"
            assert not list(empty.iterdir())
        finally:
            empty.chmod(0o700)
    print("Installed compiled flag catalogs selected v26, preserved v7/v25 and routes, and linked no feature store.")


def generate_recovery(executable, work, env):
    run([executable, "flag-recovery", "--authenticated", "--registration", "--recovery",
         "--feature-flags"], work, env)
    return work / "flag-recovery"


def qualify_recovery(app, env, profile):
    package = "app-flag-recovery"
    safe = dict(env, FRAMEWORK_ENV="production", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid",
                FRAMEWORK_OWNER_NOTES_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    prefix = app.parent / "deployed"
    def inspect():
        run(["dune", "build", "-j", "1", "--profile", profile, package + ".install"], app, env)
        run(["dune", "install", "--profile", profile, "--prefix", prefix, package], app, env)
        return json.loads(run([prefix/"bin"/package, "inspect", "--json"], prefix, safe))

    baseline = inspect()
    assert baseline["data"]["manifest_version"] == 12
    assert DiscoverySchema(json.loads((ROOT/"docs/inspect-output-v12.schema.json").read_bytes())).accepts(baseline)
    shutil.copyfile(ROOT/"test/flags/discovery_catalog.ml", app/"bootstrap/app_flags.ml")
    report = inspect()
    check(report, json.loads((ROOT/"docs/inspect-output-v26.schema.json").read_bytes()),
          json.loads((ROOT/"docs/inspect-output-v25.schema.json").read_bytes()))
    for key in ("routes", "commands", "events", "migrations", "application"):
        assert report["data"][key] == baseline["data"][key], key
    print("Installed authenticated recovery starter preserved its v12 routes and migrations with a v26 flag catalog.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release")
    parser.add_argument("--authenticated", action="store_true", help="Check the authenticated recovery starter.")
    args = parser.parse_args()
    if args.authenticated:
        installed(args.profile, generate_project=generate_recovery, qualify=qualify_recovery,
                  extra_packages=["framework-auth", "framework-crypto", "framework-mail",
                                  "framework-account-registration", "framework-account-recovery", "framework-flags"],
                  jobs=1)
    else:
        installed(args.profile, generate_project=generate, qualify=qualify,
                  extra_packages=["framework-flags"], jobs=1)
