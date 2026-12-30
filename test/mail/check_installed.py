"""Build and exercise localized capture using staged mail packages only."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def run(command, *, cwd, env=None):
    return subprocess.run(command, cwd=cwd, env=env, check=True, timeout=120)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release")
    args = parser.parse_args()
    fixture = Path(__file__).resolve().parent
    root = fixture.parents[1]
    packages = ["framework-core", "framework-view", "framework-mail"]
    with tempfile.TemporaryDirectory(prefix="fw-mail-install-") as directory:
        base = Path(directory)
        stage, app = base / "stage", base / "app"
        app.mkdir()
        profile = ["--profile", args.profile]
        run(["dune", "build", "--root", str(root), "-j", "1", *profile, *(p + ".install" for p in packages)], cwd=root)
        run(["dune", "install", "--root", str(root), *profile, "--prefix", str(stage), *packages], cwd=root)
        env = dict(os.environ, OCAMLPATH=str(stage / "lib"))
        for package in [*packages, "framework-mail.testing"]:
            resolved = subprocess.check_output(["ocamlfind", "query", package], cwd=app,
                                               env=env, text=True, timeout=10).strip()
            assert Path(resolved).resolve().is_relative_to(stage.resolve()), package
        shutil.copyfile(fixture / "localized_fixture.ml", app / "fixture.ml")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        shutil.copyfile(fixture / "test_assertions.ml", app / "assertions.ml")
        (app / "dune").write_text(
            "(executable (name fixture) (modules fixture) (modes exe byte) "
            "(libraries framework-core framework-mail framework-mail.testing))\n"
            "(executable (name assertions) (modules assertions) (modes exe byte) "
            "(libraries framework-core framework-mail framework-mail.testing framework-view))\n")
        run(["dune", "build", "-j", "1", *profile, "fixture.exe", "fixture.bc",
             "assertions.exe", "assertions.bc"], cwd=app, env=env)
        stubs = [str(stage / "lib" / "stublibs")]
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        loader = dict(env, CAML_LD_LIBRARY_PATH=os.pathsep.join(stubs))
        for mode in ["exe", "bc"]:
            run([sys.executable, "-B", str(fixture / "test_localized.py"),
                 str(app / "_build/default" / f"fixture.{mode}")], cwd=app, env=loader)
            run([str(app / "_build/default" / f"assertions.{mode}")], cwd=app, env=loader)
        source = app / "misuse.ml"
        source.write_text(
            "module T = Framework_core.Translation\n"
            'let count = Option.get (T.message ~key:"report.count" (T.Integer ("n", T.End)))\n'
            "let denied = Framework_mail.compose_localized ~subject:(count, (false, ()))\n")
        negative = subprocess.run(
            ["ocamlfind", "ocamlc", "-package", "framework-core,framework-mail", "-c", "misuse.ml"],
            cwd=app, env=env, capture_output=True, text=True, timeout=10)
        assert negative.returncode and "bool" in negative.stderr and "int" in negative.stderr
        print("Installed native and bytecode consumers parsed MIME, asserted fixed categories and refused a mistyped subject.")


if __name__ == "__main__":
    main()
