"""Compile a separate consumer of the installed two-domain listener and DB pools."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

fixture = Path(__file__).resolve().parent
root = fixture.parents[1]
sys.path.insert(0, str(root / "test"))
from test_account_install import stage_binding

packages = ["framework-core", "framework-view", "framework-db", "framework-http"]


def run(command, cwd, env=None):
    subprocess.run(command, cwd=cwd, env=env, check=True, timeout=240)


@contextmanager
def stage_consumer(profile_name, *, byte, source_root=root):
    profile = ["--profile", profile_name]
    with tempfile.TemporaryDirectory(prefix="fw-installed-multicore-") as temporary:
        work = Path(temporary).resolve()
        stage, app = work / "stage", work / "app"
        env = os.environ.copy()
        env.pop("DUNE_BUILD_DIR", None)
        run(["dune", "build", "--root", ".", "-j1", *profile, *(p + ".install" for p in packages)], source_root, env)
        run(["dune", "install", "--root", ".", *profile, "--prefix", stage, *packages], source_root, env)
        binding_env = dict(env)
        binding_env.pop("OCAMLPATH", None)
        stage_binding(stage, source_root, binding_env)
        app.mkdir()
        modes = "byte exe" if byte else "exe"
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (app / "dune").write_text(
            f"(executable (name consumer) (modes {modes}) "
            "(libraries framework-core framework-db framework-http framework-http.bootstrap caqti-eio eio eio_main unix))\n")
        shutil.copyfile(source_root / "test/multicore_notes/consumer.ml", app / "consumer.ml")
        env["OCAMLPATH"] = str(stage / "lib")
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join([
            str(stage / "lib/stublibs"), str(Path(env["OPAM_SWITCH_PREFIX"]) / "lib/stublibs")])
        for package in [*packages, "framework-http.bootstrap", "framework-db.driver",
                        "postgresql", "postgresql.framework-bytecode-abi1"]:
            installed = subprocess.check_output(["ocamlfind", "query", package], cwd=app, env=env, text=True)
            assert Path(installed.strip()).resolve().is_relative_to(stage), package
        targets = ["consumer.exe", "consumer.bc"] if byte else ["consumer.exe"]
        run(["dune", "build", "-j1", *profile, *targets], app, env)
        yield app, env


def check(profile_name):
    with stage_consumer(profile_name, byte=True) as (app, env):
        bytecode = subprocess.check_output(["ocamlobjinfo", app / "_build/default/consumer.bc"],
                                           text=True, cwd=app, env=env)
        primitives = [line.strip() for line in bytecode.splitlines() if "PQsendQueryParams_stub" in line]
        assert primitives == ["PQsendQueryParams_stub_bc_framework1"], primitives
        for source, diagnostic in [
            ("let misuse ~stdenv (m : Framework_db.Postgres.migration Framework_db.Postgres.Config.t) ="
             " Framework_db.Postgres.Domain_pools.prepare ~stdenv m", "runtime"),
            ("let misuse (p : Framework_db.Postgres.pool) : Framework_db.Postgres.Domain_pools.slot = p", "slot")]:
            (app / "misuse.ml").write_text(source)
            result = subprocess.run(["ocamlfind", "ocamlc", "-package", "framework-db", "-c", "misuse.ml"],
                                    cwd=app, env=env, capture_output=True, text=True, timeout=15)
            assert result.returncode != 0 and diagnostic in result.stderr and "Unbound module" not in result.stderr
        for kind in ["exe", "bc"]:
            run([sys.executable, "-B", root / "test/with_postgres.py", "--owned-tree",
                 sys.executable, "-B", fixture / "test_wire.py", app / "_build/default" / ("consumer." + kind)], app, env)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    check(parser.parse_args().profile)
