"""Qualify installed local storage with independent processes and policy checks."""
import argparse
import fcntl
import os
from pathlib import Path
import shutil
import select
import stat
import subprocess
import tempfile
import sys


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    with (tempfile.TemporaryDirectory(prefix="fw-storage-install-", dir="/tmp") as temporary,
          tempfile.TemporaryDirectory(prefix=".fw-storage-build-", dir=root) as build):
        work = Path(temporary).resolve()
        stage = work / "stage"
        env = dict(os.environ, OCAMLPATH=str(stage / "lib"))
        env.pop("DUNE_BUILD_DIR", None)
        libs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            libs.append(str(Path(switch) / "lib/stublibs"))
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(libs)

        def run(command, *, cwd=work, error=None):
            response = subprocess.run(command, cwd=cwd, env=env, capture_output=True,
                                      text=True, timeout=120)
            if error is None:
                assert response.returncode == 0, (command, response.stderr)
            else:
                assert response.returncode and error in response.stderr, (command, response.stderr)
            return response.stdout.strip()

        options = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
        run(["dune", "build", *options, "-j2", "framework-storage.install", "bin/policy_main.exe"], cwd=root)
        run(["dune", "install", *options, "--prefix", stage, "framework-storage"], cwd=root)
        assert Path(run(["ocamlfind", "query", "framework-storage"])).is_relative_to(stage)
        linked = run(["ocamlfind", "query", "-recursive", "-format", "%p", "framework-storage"]).splitlines()
        assert "framework-storage.bootstrap" not in linked, linked

        sources = [
            ("ordinary", "let read store key = Framework_storage.read store key", "framework-storage", None),
            ("hidden_delete", "let remove = Framework_storage_delete.remove",
             "framework-storage", "Unbound module Framework_storage_delete"),
            ("delete_as_reader", """let remove (scope : Framework_storage.t) key =
  Framework_storage_delete.remove scope key
""", "framework-storage.delete", "Framework_storage_delete.t"),
            ("forge_key", 'let key : Framework_storage.Key.t = "../outside"', "framework-storage", "Key.t"),
            ("ambient", "let root = Framework_storage.with_root", "framework-storage", "Unbound value"),
            ("hidden_bootstrap", "let root = Framework_storage_bootstrap.with_root",
             "framework-storage", "Unbound module Framework_storage_bootstrap"),
            ("hidden_native", "let _ = Storage_engine.open_reader",
             "framework-storage.bootstrap", "Unbound module Storage_engine"),
            ("hidden_wrapped_native", "let _ = Framework_storage_bootstrap__Storage_engine.open_reader",
             "framework-storage.bootstrap", "Unbound module Framework_storage_bootstrap__Storage_engine"),
            ("no_root_bridge", "let root = Framework_storage_internal.with_root",
             "framework-storage.internal", "Unbound value Framework_storage_internal.with_root"),
            ("bootstrap", "module X = Framework_storage_bootstrap\nlet root = X.with_root",
             "framework-storage.bootstrap", None),
            ("internal", "module X = Framework_storage_internal\nlet make = X.make",
             "framework-storage.internal", None),
        ]
        policy = Path(build) / "default/bin/policy_main.exe"
        for compiler in ("ocamlc", "ocamlopt"):
            for name, source, package, error in sources:
                unit = work / (name + ".ml")
                unit.write_text(source + "\n")
                run(["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74",
                     "-package", package, "-c", unit], error=error)
                if error is None:
                    # The storage facade is the reviewed root ordinary code names directly.
                    run([policy, "--allow-root", "Framework_storage", unit.with_suffix(".cmt")],
                        error="restricted-module" if name in ("bootstrap", "internal") else None)

        shutil.copyfile(root / "test/local_storage/test_local_storage.ml", work / "consumer.ml")
        shutil.copyfile(root / "test/storage_delete/test_storage_delete.ml", work / "deletion.ml")
        (work / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (work / "dune").write_text("""(executable
 (name consumer)
 (modules consumer)
 (modes byte exe)
 (libraries framework-storage framework-storage.bootstrap unix eio eio.unix eio_main))
(executable
 (name deletion)
 (modules deletion)
 (modes byte exe)
 (libraries framework-storage framework-storage.bootstrap framework-storage.delete unix eio eio.unix eio_main))
""")
        run(["dune", "build", "--root", ".", "--profile", args.profile,
             "consumer.bc", "consumer.exe", "deletion.bc", "deletion.exe"])
        darwin = sys.platform == "darwin"
        fault = work / ("fault.dylib" if darwin else "fault.so")
        run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror", *(["-dynamiclib"] if darwin else ["-shared", "-fPIC"]),
             root / "test/storage_publication/publication_fault.c", "-o", fault, *([] if darwin else ["-ldl"])])
        fault_env = {**env, "DYLD_INSERT_LIBRARIES" if darwin else "LD_PRELOAD": str(fault),
                     "FW_TEST_PUBLICATION_MODE": "fail-sync"}
        # Dune's bytecode programs start through /bin/sh. The system integrity protection of macOS removes the DYLD
        # variables there, so with a fault the runtime is started directly.
        runtime = shutil.which("ocamlrun")
        assert runtime, "ocamlrun is not on the path"

        def begin_remove(executable, scope, *, settings=env):
            launcher = [runtime] if settings is not env and executable.suffix == ".bc" else []
            return subprocess.Popen([*launcher, executable, "remove", scope], cwd=work, env=settings,
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True)

        def ready(process):
            assert select.select([process.stdout], [], [], 5)[0]
            assert process.stdout.readline().strip() == "ready"

        def finish(process, signal=None):
            output, errors = process.communicate(signal, timeout=10)
            assert process.returncode == 0, errors
            return output.strip()

        for mode in ("bc", "exe"):
            executable = work / "_build/default" / f"consumer.{mode}"
            run([executable])
            scope = work / mode
            scope.mkdir(mode=0o700)
            with (subprocess.Popen([executable, "create", scope, "first"], cwd=work, env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True) as first,
                  subprocess.Popen([executable, "create", scope, "second"], cwd=work, env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, text=True) as second):
                for process in (first, second):
                    assert select.select([process.stdout], [], [], 5)[0]
                    assert process.stdout.readline().strip() == "staged"
                assert not (scope / "object").exists()
                for process in (first, second):
                    process.stdin.write("publish\n")
                    process.stdin.flush()
                a, err_a = first.communicate(timeout=10)
                b, err_b = second.communicate(timeout=10)
                assert first.returncode == second.returncode == 0, (err_a, err_b)
                assert sorted((a.strip(), b.strip())) == ["exists", "published"], (a, b)
                winning = "first" if a.strip() == "published" else "second"
            assert run([executable, "read", scope]) == winning
            assert sorted(child.name for child in scope.iterdir()) == ["object"]
            assert stat.S_IMODE((scope / "object").stat().st_mode) == 0o600
            deletion = work / "_build/default" / f"deletion.{mode}"
            run([deletion])
            directory = os.open(scope, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
            try:
                fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with begin_remove(deletion, scope) as blocked:
                    ready(blocked)
                    assert finish(blocked, "remove\n") == "busy"
                assert run([executable, "read", scope]) == winning
            finally:
                os.close(directory)
            with begin_remove(deletion, scope) as a, begin_remove(deletion, scope) as b:
                for process in (a, b):
                    ready(process)
                for process in (a, b):
                    process.stdin.write("remove\n")
                    process.stdin.flush()
                decisions = sorted((finish(a), finish(b)))
                assert decisions in (["absent", "removed"], ["busy", "removed"]), decisions
            assert not list(scope.iterdir())
            (scope / "object").write_text("fresh")
            (scope / "object").chmod(0o600)
            log = work / f"{mode}.log"
            settings = {**fault_env, "FW_TEST_PUBLICATION_DIRECTORY": str(scope), "FW_TEST_PUBLICATION_LOG": str(log)}
            with begin_remove(deletion, scope, settings=settings) as lost_sync:
                ready(lost_sync)
                decision = finish(lost_sync, "remove\n")
                assert log.exists(), "the interposer was not loaded"
                calls = ["unlink object", f"{'full' if darwin else 'plain'} directory"]
                assert (decision, log.read_text().splitlines()) == ("uncertain", calls), decision
            assert not list(scope.iterdir())
            with begin_remove(deletion, scope) as reconciled:
                ready(reconciled)
                assert finish(reconciled, "remove\n") == "absent"
        print(f"{args.profile} installed native/bytecode storage passed policy controls, competing creators and removers, "
              "and reconciliation after injected directory sync failure")


if __name__ == "__main__":
    main()
