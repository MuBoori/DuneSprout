"""Exercise actual framework-testing native/bytecode consumers without Framework Kit."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PACKAGES = ["framework-core", "framework-view", "framework-http", "framework-console", "framework-testing"]


def checked(args, cwd, env, *, timeout=180):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, timeout=timeout)
    assert result.returncode == 0, ("installed test client stage", Path(args[0]).name,
                                   result.returncode, len(result.stdout), len(result.stderr))
    return result.stdout


def qualify(profile):
    env = dict(os.environ, FRAMEWORK_ENV="test")
    env.pop("OCAMLPATH", None)
    env.pop("DUNE_BUILD_DIR", None)
    with tempfile.TemporaryDirectory(prefix="fw-test-client-install-") as raw:
        work = Path(raw).resolve()
        stage = work / "prefix"
        with tempfile.TemporaryDirectory(prefix=".test-client-install-", dir=ROOT) as build:
            options = ["--root", ".", "--build-dir", Path(build).name, "--profile", profile]
            checked(["dune", "build", *options, "-j", "2", *(p + ".install" for p in PACKAGES)], ROOT, env)
            checked(["dune", "install", *options, "--prefix", stage, *PACKAGES], ROOT, env)
        env["OCAMLPATH"] = str(stage / "lib")
        for name in ("framework-testing.http", "framework-testing.console", "framework-testing.log"):
            path = Path(os.fsdecode(checked(["ocamlfind", "query", name], work, env).strip())).resolve()
            assert path.is_relative_to(stage)
        assert not (stage / "bin/framework-demo").exists()
        (work / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (work / "dune").write_text("""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(executable
 (name test_clients)
 (modes native byte)
 (libraries framework-testing.http framework-testing.console framework-core framework-http
  framework-console cmdliner eio eio_main unix yojson))
(executable
 (name test_log_capture)
 (modes native byte)
 (modules test_log_capture)
 (libraries framework-testing.log framework-core eio eio_main))
""")
        (work / "test_clients.ml").write_bytes((HERE / "test_clients.ml").read_bytes())
        (work / "test_log_capture.ml").write_bytes((HERE.parent / "fake_redaction/test_log_capture.ml").read_bytes())
        build = ["--root", ".", "--profile", profile]
        checked(["dune", "build", *build, "-j", "2", "test_clients.exe", "test_clients.bc",
                 "test_log_capture.exe", "test_log_capture.bc"], work, env)
        object_dir = work / "_build/default"
        native = object_dir / "test_clients.exe"
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if existing := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(existing)
        loader = dict(env, CAML_LD_LIBRARY_PATH=os.pathsep.join(stubs))
        for executable in ("test_clients.exe", "test_clients.bc"):
            out = checked([object_dir / executable, native], work, loader, timeout=40)
            assert out == b"HTTP and console test clients verified\n"
            print(f"{profile}: {executable} installed HTTP and console assertions and cancellation passed")
        for executable in ("test_log_capture.exe", "test_log_capture.bc"):
            out = checked([object_dir / executable], work, loader, timeout=40)
            assert out.startswith(b"Log capture returned fixed fields"), executable
            print(f"{profile}: {executable} installed log capture passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    qualify(parser.parse_args().profile)
