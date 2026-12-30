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
    with (tempfile.TemporaryDirectory(prefix="storage-handlers-install-", dir="/tmp") as temporary,
          tempfile.TemporaryDirectory(prefix=".storage-handlers-build-", dir=root) as build):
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
                    "framework-queue", "framework-storage", "framework-storage-handlers"]
        options = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
        run(["dune", "build", *options, "-j", "2", *[p + ".install" for p in packages],
             "examples/demo/main.exe", "bin/policy_main.exe"], cwd=root)
        run(["dune", "install", *options, "--prefix", stage, *packages], cwd=root)
        for default in ("framework-http.bootstrap", "framework-queue.worker", "framework-storage"):
            linked = run(["ocamlfind", "query", "-recursive", default]).splitlines()
            assert str(stage / "lib/framework-storage-handlers") not in linked, linked
        assert run(["ocamlfind", "query", "framework-storage-handlers"]).strip() == str(
            stage / "lib/framework-storage-handlers")

        shutil.copy(root / "test/storage_handlers/consumer.ml", app / "consumer.ml")
        shutil.copy(root / "test/multipart_upload/test_diagnostics.ml", app / "test_diagnostics.ml")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (app / "dune").write_text("""(executable
 (name consumer)
 (modes byte exe)
 (libraries framework-core framework-storage framework-storage.bootstrap framework-storage-handlers
  framework-http framework-http.bootstrap framework-db framework-queue.producer
  framework-queue.bootstrap framework-queue.worker framework-queue.declaration caqti-eio eio eio_main)
 (modules consumer))

(executable
 (name test_diagnostics)
 (modes byte exe)
 (libraries framework-core)
 (modules test_diagnostics))
""")
        policy = Path(build) / "default/bin/policy_main.exe"
        ordinary = app / "ordinary.ml"
        ordinary.write_text("""module C = Framework_storage
let view caller key = C.read caller key
let upload_policy = Framework_core.Multipart.policy ~field:"document" ~format:Utf8_text ~max_bytes:1024
let parse_upload = Framework_core.Multipart.Stream.create
""")
        ambient = app / "ambient.ml"
        ambient.write_text("let acquire = Framework_storage.current\n")
        wiring = app / "wiring.ml"
        wiring.write_text("module Capability = Framework_storage_handlers\nlet attach = Capability.create_upload\n")
        bind_upload = app / "bind_upload.ml"
        bind_upload.write_text("let attach = Framework_http_internal.Contract.bind_linked_multipart\n")
        fabricated = app / "fabricated.ml"
        fabricated.write_text("""let upload : Framework_core.Multipart.upload =
  { filename = "report.txt"; format = Utf8_text; content = "unvalidated" }
""")
        forged_diagnostic = app / "forged_diagnostic.ml"
        forged_diagnostic.write_text("""open Framework_core.Multipart
let forged : diagnostic = { location = File "unreviewed"; reason = Missing_file }
""")
        synchronous = app / "synchronous.ml"
        synchronous.write_text("""let borrow (scope : Framework_storage.t) =
  Framework_storage_bootstrap.with_caller scope
""")
        for compiler in ("ocamlc", "ocamlopt"):
            compile = ["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
            run([*compile, "-package", "framework-storage,framework-core", "-c", ordinary])
            # The storage facade is the reviewed root ordinary code names directly.
            run([policy, "--allow-root", "Framework_storage", app / "ordinary.cmt"])
            run([*compile, "-package", "framework-core", "-c", fabricated],
                error="Unbound record field filename")
            run([*compile, "-package", "framework-core", "-c", forged_diagnostic],
                error="private type")
            run([*compile, "-package", "framework-storage", "-c", ambient],
                error="Unbound value Framework_storage.current")
            run([*compile, "-package", "framework-storage.bootstrap", "-c", synchronous],
                error="Framework_storage_bootstrap.offloaded")
            run([*compile, "-package", "framework-storage-handlers", "-c", wiring])
            run([policy, app / "wiring.cmt"], error="restricted-module")
            run([*compile, "-package", "framework-http.internal", "-c", bind_upload])
            run([policy, app / "bind_upload.cmt"], error="restricted-module")

        run(["dune", "build", "--root", ".", "--profile", args.profile, "consumer.bc", "consumer.exe",
             "test_diagnostics.bc", "test_diagnostics.exe"])
        for executable in ("test_diagnostics.bc", "test_diagnostics.exe"):
            assert "Multipart diagnostics identify declared fields" in run([app / "_build/default" / executable])
        for executable in ("consumer.bc", "consumer.exe"):
            output = run([sys.executable, "-B", root / "test/with_postgres.py", sys.executable, "-B",
                          root / "test/storage_handlers/test_handlers.py", app / "_build/default" / executable,
                          Path(build) / "default/examples/demo/main.exe",
                          root / "config/postgresql/queue-grants.sql"])
            assert "Scoped HTTP and queue storage injection verified" in output, output
        print(f"Installed {args.profile} scoped storage handlers passed native, bytecode and policy gates.")


if __name__ == "__main__":
    main()
