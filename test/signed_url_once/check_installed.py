"""Stage the single-use signed-link package and qualify an independent installed consumer.

The consumer is a separate Dune project that resolves every framework library
from the staged prefix. It builds a native and a bytecode listener with one
single-use route, runs the owned-cluster wire qualification against each, and
checks the package boundary: the public package does not expose the raw
consumption library, and the installed policy checker rejects ordinary code
that names either owner.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ["framework-core", "framework-view", "framework-http", "framework-policy", "framework-db",
            "framework-migrate", "framework-crypto", "framework-signed-url", "framework-signed-url-once"]
WIRE_LIBRARIES = ("framework-signed-url framework-signed-url-once framework-core framework-http "
                  "framework-http.bootstrap framework-crypto framework-crypto.bootstrap framework-db "
                  "caqti-eio unix eio eio_main")

MIGRATE = """(* Application-owned migration runner: the framework table migration and the
   application's own reviewed slot seed, registered explicitly. *)
module M = Framework_migrate.Migration
let manifest = M.manifest [M20261206010000_create_signed_url_consumption.migration;
                           M20261206010001_seed_fixture_slots.migration]
let () = Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; "migrate"; "seeded"] ->
      let config = match Framework_db.Postgres.Config.migration
          ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") () with
        | Ok c -> c | Error e -> failwith (Framework_db.Error.code e) in
      (match Framework_migrate.Migrator.up ~stdenv:(env :> Caqti_eio.stdenv) config manifest with
       | Ok _ -> print_endline "migrated"
       | Error e -> failwith (Framework_migrate.Migrator.code e))
  | _ -> invalid_arg "usage: migrate seeded"
"""

ORDINARY = """(* Ordinary application code: the reusable public signed-link facade only. *)
let issue = Framework_signed_url.issue_once
let reusable = Framework_signed_url.route
"""

OWNER = """(* Ordinary code that names the single-use owners: compiles, refused by policy. *)
let store = Framework_signed_url_once.store
module O = Framework_signed_url_once
let route = O.route_once
let consume = Framework_signed_url_once_internal.consume
"""

# Sources compiled against the public package alone. The raw consumption
# library and any consumption value must stay unreachable through it.
UNREACHABLE = [
    ("let c = Framework_signed_url_once_internal.consume", "Unbound module Framework_signed_url_once_internal"),
    ("let c = Framework_signed_url_once.consume", "Unbound value Framework_signed_url_once.consume"),
    ("let c = Framework_signed_url_internal.claim_digest", "Unbound module Framework_signed_url_internal"),
]

DEFERRED_ALIAS = "module P = Framework_signed_url_once_internal\nlet c = P.consume\n"


def run(args, cwd, env, *, expected=None, timeout=600):
    result = subprocess.run([str(a) for a in args], cwd=cwd, env=env, capture_output=True, text=True,
                            timeout=timeout)
    if expected is None:
        if result.returncode:
            raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout}{result.stderr}")
    elif result.returncode == 0 or expected not in result.stdout + result.stderr:
        raise RuntimeError(f"missing refusal {expected!r}\n{result.stdout}{result.stderr}")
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
    with tempfile.TemporaryDirectory(prefix="fw-signed-once-install-") as temp:
        owned = Path(temp).resolve()
        stage, app = owned / "prefix", owned / "application"
        with tempfile.TemporaryDirectory(prefix=".fw-signed-once-build-", dir=ROOT) as build:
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

        for name in ("framework-signed-url-once", "framework-signed-url-once.internal",
                     "framework-signed-url", "framework-signed-url.internal"):
            resolved = Path(run(["ocamlfind", "query", name], owned, env).strip()).resolve()
            assert resolved.is_relative_to(stage), (name, resolved)
        grants = stage / "share/framework-signed-url-once/signed-url-once-grants.sql"
        assert grants.read_bytes() == (ROOT / "config/postgresql/signed-url-once-grants.sql").read_bytes()
        checker = stage / "bin/framework-policy"
        assert checker.is_file()

        app.mkdir()
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        shutil.copy(ROOT / "test/signed_url_once/wire_fixture.ml", app / "wire.ml")
        shutil.copy(ROOT / "database/migrations/m20261206010000_create_signed_url_consumption.ml", app)
        shutil.copy(ROOT / "test/signed_url_once/m20261206010001_seed_fixture_slots.ml", app)
        (app / "migrate.ml").write_text(MIGRATE)
        (app / "ordinary.ml").write_text(ORDINARY)
        (app / "owner.ml").write_text(OWNER)
        (app / "dune").write_text(f"""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(library (name ordinary) (modules ordinary) (libraries framework-signed-url))
(library (name owner) (modules owner)
 (libraries framework-signed-url-once framework-signed-url-once.internal))
(executable (name wire) (modules wire) (modes native byte) (libraries {WIRE_LIBRARIES}))
(executable (name migrate)
 (modules migrate m20261206010000_create_signed_url_consumption m20261206010001_seed_fixture_slots)
 (libraries framework-signed-url-once framework-db framework-migrate caqti-eio eio eio_main))
""")
        reach = app / "reach"
        reach.mkdir()
        (reach / "dune").write_text("(library (name reach) (libraries framework-signed-url-once))\n")
        build = ["dune", "build", "--root", ".", "--profile", profile, "-j", str(args.jobs)]
        run([*build, "wire.exe", "wire.bc", "migrate.exe", "ordinary.cma", "owner.cma"], app, env)

        for source, diagnostic in UNREACHABLE:
            (reach / "reach.ml").write_text(source + "\n")
            run([*build, "reach/reach.cma"], app, env, expected=diagnostic)
        # A deferred module alias can resolve through Dune's hidden transitive
        # include (dev refuses it only as warning 49). Stock Dune is not the
        # boundary here: whenever it compiles, the installed policy refuses it.
        (reach / "reach.ml").write_text(DEFERRED_ALIAS)
        deferred = subprocess.run([*build, "reach/reach.cma"], cwd=app, env=env, capture_output=True,
                                  text=True, timeout=600)
        if deferred.returncode:
            assert "Framework_signed_url_once_internal" in deferred.stderr, deferred.stderr
            alias_outcome = "refused by the compiler"
        else:
            alias = subprocess.run([str(checker), str(app / "_build/default/reach/.reach.objs/byte/reach.cmt")],
                                   cwd=app, env=env, capture_output=True, text=True, timeout=60)
            assert alias.returncode != 0 and "restricted-module" in alias.stderr, alias.stderr
            alias_outcome = "compiled, refused by policy"
        (reach / "reach.ml").write_text(
            "let route = Framework_signed_url_once.route_once\n"
            "let seed = Framework_signed_url_once.Migration.seed_slot\n")
        run([*build, "reach/reach.cma"], app, env)
        print(f"{profile}: public package compiles alone; raw consumption and claim owners unbound; "
              f"deferred owner alias {alias_outcome}", flush=True)

        objs = app / "_build/default"
        run([checker, "--allow-root", "Framework_signed_url", objs / ".ordinary.objs/byte/ordinary.cmt"], app, env)
        refused = subprocess.run([str(checker), str(objs / ".owner.objs/byte/owner.cmt")],
                                 cwd=app, env=env, capture_output=True, text=True, timeout=60)
        assert refused.returncode != 0 and "restricted-module" in refused.stderr, refused.stderr
        for symbol in ("Framework_signed_url_once.store", "Framework_signed_url_once.route_once",
                       "Framework_signed_url_once_internal.consume"):
            assert symbol in refused.stderr, (symbol, refused.stderr)
        print(f"{profile}: installed policy accepts the public facade and refuses ordinary owner access",
              flush=True)

        for binary in (objs / "wire.exe", objs / "wire.bc"):
            output = run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--owned-tree",
                          sys.executable, "-B", ROOT / "test/signed_url_once/test_wire.py",
                          objs / "migrate.exe", binary, grants], ROOT / "test/signed_url_once", env)
            print(f"{profile} {binary.suffix[1:]}: {output.strip().splitlines()[-1]}", flush=True)
        print(f"{profile}: independently installed single-use signed-link consumer qualified", flush=True)


if __name__ == "__main__":
    main()
