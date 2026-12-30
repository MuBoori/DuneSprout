"""Build a separate installed consumer and exercise its real PostgreSQL lifetimes."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    with (tempfile.TemporaryDirectory(prefix="cache-handlers-install-", dir="/tmp") as temporary,
          tempfile.TemporaryDirectory(prefix=".cache-handlers-build-", dir=root) as build):
        app = Path(temporary).resolve()
        stage = app / "stage"
        env = dict(os.environ)
        env.pop("DUNE_BUILD_DIR", None)
        env["OCAMLPATH"] = str(stage / "lib")
        stublibs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stublibs.append(str(Path(switch) / "lib/stublibs"))
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stublibs)

        def run(command, *, cwd=app, error=None):
            result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, timeout=180)
            if error is not None:
                assert result.returncode and error in result.stderr, (command, result.stderr)
            else:
                assert result.returncode == 0, (command, result.stderr[-4000:], result.stdout[-2000:])
            return result.stdout

        packages = ["framework-core", "framework-view", "framework-http", "framework-db",
                    "framework-queue", "framework-cache", "framework-cache-handlers"]
        options = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
        run(["dune", "build", *options, "-j", "2", *[p + ".install" for p in packages],
             "examples/demo/main.exe", "bin/policy_main.exe"], cwd=root)
        run(["dune", "install", *options, "--prefix", stage, *packages], cwd=root)
        for default in ("framework-http.bootstrap", "framework-queue.worker", "framework-cache.scoped"):
            linked = run(["ocamlfind", "query", "-recursive", default]).splitlines()
            assert str(stage / "lib/framework-cache-handlers") not in linked, linked
        assert run(["ocamlfind", "query", "framework-cache-handlers"]).strip() == str(
            stage / "lib/framework-cache-handlers")

        shutil.copy(root / "test/cache_handlers/consumer.ml", app / "consumer.ml")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (app / "dune").write_text("""(executable
 (name consumer)
 (modes byte exe)
 (libraries framework-core framework-cache framework-cache.scoped framework-cache-handlers
  framework-http framework-http.bootstrap framework-db framework-queue.producer
  framework-queue.bootstrap framework-queue.worker framework-queue.declaration caqti-eio eio eio_main))
""")
        policy = Path(build) / "default/bin/policy_main.exe"
        ordinary = app / "ordinary.ml"
        ordinary.write_text("""module C = Framework_cache_scoped
let view caller key = C.get caller key
""")
        ambient = app / "ambient.ml"
        ambient.write_text("let acquire = Framework_cache_scoped.current\n")
        wiring = app / "wiring.ml"
        wiring.write_text("module Capability = Framework_cache_handlers\nlet attach = Capability.route\n")
        for compiler in ("ocamlc", "ocamlopt"):
            compile = ["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
            run([*compile, "-package", "framework-cache.scoped", "-c", ordinary])
            # The scoped cache facade is the reviewed root ordinary code names directly.
            run([policy, "--allow-root", "Framework_cache_scoped", app / "ordinary.cmt"])
            run([*compile, "-package", "framework-cache.scoped", "-c", ambient],
                error="Unbound value Framework_cache_scoped.current")
            run([*compile, "-package", "framework-cache-handlers", "-c", wiring])
            run([policy, app / "wiring.cmt"], error="restricted-module")

        run(["dune", "build", "--root", ".", "--profile", args.profile, "consumer.bc", "consumer.exe"])
        for executable in ("consumer.bc", "consumer.exe"):
            output = run([sys.executable, "-B", root / "test/with_postgres.py", sys.executable, "-B",
                          root / "test/cache_handlers/test_handlers.py", app / "_build/default" / executable,
                          Path(build) / "default/examples/demo/main.exe",
                          root / "config/postgresql/queue-grants.sql"])
            assert "Scoped HTTP and queue cache injection verified" in output, output
        print(f"Installed {args.profile} scoped cache handlers passed native, bytecode and policy gates.")


if __name__ == "__main__":
    main()
