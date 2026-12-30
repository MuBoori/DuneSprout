"""Stage the audit package and qualify an independent installed consumer.

The consumer is a separate Dune project that resolves every framework library
from the staged prefix. It builds the store fixture natively and as bytecode
against the installed libraries, runs the pure codec and chain cases, then the
owned-cluster store qualification against each binary. It also checks the
package boundary: the installed grants file matches the reviewed one and the
installed policy checker refuses ordinary code that names the store.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ["framework-core", "framework-policy", "framework-db", "framework-migrate", "framework-crypto",
            "framework-console-eio", "framework-audit", "framework-grant"]
LIBRARIES = ("framework-audit framework-audit.postgres framework-audit.grant framework-grant.issuer framework-core "
             "framework-crypto framework-crypto.bootstrap framework-db framework-migrate caqti-eio base64 digestif eio "
             "eio_main unix")

# Stands in for the demo application's migrations: one ordinary table the
# audit logins must not reach.
DEMO_DATA = """module App_migrations = struct
  let manifest = Framework_migrate.Migration.manifest [M20261203000001_create_notes.migration]
  (* The audit-store manifest shape the fixture's v1-store mode takes the
     first three migrations of; only test/grant/test_upgrade.py uses it. *)
  let operator_audit = Framework_migrate.Migration.manifest
    [M20261207010000_create_operator_audit.migration; M20261207010001_provision_fixture_audit.migration;
     M20261207111020_add_audit_key_pin.migration; M20261208120000_add_operator_grants.migration]
end
"""

OWNER = """(* Ordinary code that names the audit store: compiles, refused by policy. *)
let append = Framework_audit_postgres.append
let verify = Framework_audit_postgres.verify
"""

# The shared command composition is restricted as well.
COMMANDER = """let gate = Framework_audit_command.gate
let install = Framework_audit_command.install
"""


def run(args, cwd, env, *, timeout=900):
    result = subprocess.run([str(a) for a in args], cwd=cwd, env=env, capture_output=True, text=True,
                            timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout[-2000:]}{result.stderr[-2000:]}")
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    profile = args.profile
    env = dict(os.environ)
    env.pop("DUNE_BUILD_DIR", None)
    env.pop("OCAMLPATH", None)
    with tempfile.TemporaryDirectory(prefix="fw-audit-install-") as temp:
        owned = Path(temp).resolve()
        stage, app = owned / "prefix", owned / "application"
        with tempfile.TemporaryDirectory(prefix=".fw-audit-build-", dir=ROOT) as build:
            options = ["--root", ".", "--build-dir", Path(build).name, "--profile", profile]
            run(["dune", "build", *options, "--only-packages", ",".join(PACKAGES), "-j", str(args.jobs),
                 *(p + ".install" for p in PACKAGES)], ROOT, env)
            run(["dune", "install", *options, "--prefix", stage, *PACKAGES], ROOT, env)
        env["OCAMLPATH"] = str(stage / "lib")
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)

        for name in ("framework-audit", "framework-audit.postgres", "framework-audit.command"):
            resolved = Path(run(["ocamlfind", "query", name], owned, env).strip()).resolve()
            assert resolved.is_relative_to(stage), (name, resolved)
        grants = stage / "share/framework-audit/audit-grants.sql"
        assert grants.read_bytes() == (ROOT / "config/postgresql/audit-grants.sql").read_bytes()
        assert (stage / "doc/framework-audit/audit.md").read_bytes() == (ROOT / "docs/audit.md").read_bytes()
        checker = stage / "bin/framework-policy"
        assert checker.is_file()

        app.mkdir()
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        for source in ("audit_fixture.ml", "test_audit.ml", "audit_v1_vector.txt", "audit_v2_vector.txt",
                       "m20261207010001_provision_fixture_audit.ml"):
            shutil.copy(ROOT / "test/audit" / source, app)
        shutil.copy(ROOT / "database/migrations/m20261207010000_create_operator_audit.ml", app)
        shutil.copy(ROOT / "database/migrations/m20261207111020_add_audit_key_pin.ml", app)
        shutil.copy(ROOT / "database/migrations/m20261208120000_add_operator_grants.ml", app)
        shutil.copy(ROOT / "database/migrations/m20261207020001_provision_operator_audit.ml", app)
        shutil.copy(ROOT / "examples/demo/m20261203000001_create_notes.ml", app)
        (app / "demo_data.ml").write_text(DEMO_DATA)
        (app / "owner.ml").write_text(OWNER)
        (app / "commander.ml").write_text(COMMANDER)
        (app / "dune").write_text(f"""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(executable (name audit_fixture) (modes native byte)
 (modules audit_fixture demo_data m20261203000001_create_notes m20261207010000_create_operator_audit
  m20261207010001_provision_fixture_audit m20261207111020_add_audit_key_pin m20261208120000_add_operator_grants
  m20261207020001_provision_operator_audit)
 (libraries {LIBRARIES}))
(executable (name test_audit) (modes native byte) (modules test_audit) (libraries {LIBRARIES}))
(library (name owner) (modules owner) (libraries framework-audit.postgres))
(library (name commander) (modules commander) (libraries framework-audit.command))
""")
        build = ["dune", "build", "--root", ".", "--profile", profile, "-j", str(args.jobs)]
        run([*build, "audit_fixture.exe", "audit_fixture.bc", "test_audit.exe", "test_audit.bc", "owner.cma",
             "commander.cma"],
            app, env)
        objs = app / "_build/default"

        refused = subprocess.run([str(checker), str(objs / ".owner.objs/byte/owner.cmt")],
                                 cwd=app, env=env, capture_output=True, text=True, timeout=60)
        assert refused.returncode != 0 and "restricted-module" in refused.stderr, refused.stderr
        for symbol in ("Framework_audit_postgres.append", "Framework_audit_postgres.verify"):
            assert symbol in refused.stderr, (symbol, refused.stderr)
        refused = subprocess.run([str(checker), str(objs / ".commander.objs/byte/commander.cmt")],
                                 cwd=app, env=env, capture_output=True, text=True, timeout=60)
        assert refused.returncode != 0 and "restricted-module" in refused.stderr, refused.stderr
        for symbol in ("Framework_audit_command.gate", "Framework_audit_command.install"):
            assert symbol in refused.stderr, (symbol, refused.stderr)
        print(f"{profile}: installed policy refuses ordinary access to the audit store and command composition",
              flush=True)

        for binary in (objs / "test_audit.exe", objs / "test_audit.bc"):
            output = run([binary], app, env)
            print(f"{profile} {binary.suffix[1:]}: {output.strip().splitlines()[-1]}", flush=True)
        for binary in (objs / "audit_fixture.exe", objs / "audit_fixture.bc"):
            output = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
                          sys.executable, "-B", ROOT / "test/audit/test_store.py", binary, grants],
                         ROOT / "test/audit", env)
            print(f"{profile} {binary.suffix[1:]}: {output.strip().splitlines()[-1]}", flush=True)
        print(f"{profile}: independently installed audit consumer qualified", flush=True)


if __name__ == "__main__":
    main()
