"""Qualify an application-authored compute kernel with staged framework packages."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def run(command, cwd, env, *, rejection=None):
    result = subprocess.run(command, cwd=cwd, env=env, text=True, capture_output=True, timeout=180)
    if rejection is None:
        assert result.returncode == 0, (command, result.returncode, result.stderr[-4000:])
    else:
        assert result.returncode != 0 and rejection in result.stderr, (
            command, result.returncode, result.stderr[-4000:])
    return result.stdout


def qualify(profile, work, build):
    stage = work / "installed"
    env = dict(os.environ)
    env.pop("OCAMLPATH", None)
    env.pop("DUNE_BUILD_DIR", None)
    options = ["--root", ".", "--build-dir", build.name, "--profile", profile]
    run(["dune", "build", *options, "-j", "3", "framework-compute.install",
         "framework-policy.install"], ROOT, env)
    run(["dune", "install", *options, "--prefix", stage, "framework-compute",
         "framework-policy"], ROOT, env)
    env["OCAMLPATH"] = str(stage / "lib")
    env["PATH"] = str(stage / "bin") + os.pathsep + env["PATH"]
    assert Path(run(["ocamlfind", "query", "framework-compute"], work, env).strip()).resolve() == (
        stage / "lib/framework-compute")

    app = work / "app"
    shutil.copytree(ROOT / "examples/compute", app, ignore=shutil.ignore_patterns("_build"))
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    fixture = app / "fixture"
    fixture.mkdir()
    shutil.copy(ROOT / "test/compute/test_compute.ml", fixture)
    (fixture / "dune").write_text("""(executable
 (name test_compute)
 (modes exe byte_complete)
 (libraries framework-compute framework-compute.bootstrap eio eio_main))
""")
    command = ["dune", "build", "--profile", profile, "main.exe",
               "fixture/test_compute.exe", "fixture/test_compute.bc.exe"]
    run(command, app, env)
    launcher = app / "_build/default/main.exe"
    result = run([launcher, "2", "4", "1000000"], work, env)
    assert "workers=2 jobs=4 limit=1000000 primes=78498" in result
    run([launcher, "2", "4", "5000001"], work, env, rejection="usage:")
    for suffix in (".exe", ".bc.exe"):
        output = run([app / ("_build/default/fixture/test_compute" + suffix)], work, env)
        assert "Two distinct worker domains overlapped" in output
        assert "cancellation drain passed" in output

    kernel = app / "prime_kernel.ml"
    original = kernel.read_text()
    try:
        kernel.write_text('let count limit = ignore (Sys.getenv_opt "UNAPPROVED_EFFECT"); limit\n')
        run(command, app, env, rejection="restricted-module: Stdlib.Sys.getenv_opt")
    finally:
        kernel.write_text(original)
    run(command, app, env)

    probe = work / "probe.ml"
    for compiler in ("ocamlc", "ocamlopt"):
        compile = ["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
        probe.write_text("""let submit pool (job : (int, int) Framework_compute.job) =
  Framework_compute.run pool job (fun () -> 1)
""")
        run([*compile, "-package", "framework-compute", "-c", probe], work, env,
            rejection="expected type is int")
        probe.write_text("""let submit pool (job : (int, int) Framework_compute.job) input =
  Framework_compute.run pool job input
""")
        run([*compile, "-package", "framework-compute", "-c", probe], work, env)
        # The compute facade is the reviewed root ordinary kernels name directly.
        run([stage / "bin/framework-policy", "--allow-root", "Framework_compute", work / "probe.cmt"], work, env)
        probe.write_text("""let job (bound : int Framework_compute_bootstrap.bound) =
  Framework_compute_bootstrap.job ~name:"capture" ~input:bound ~output:bound
    (fun input -> fun () -> input)
""")
        run([*compile, "-package", "framework-compute.bootstrap", "-c", probe], work, env,
            rejection="expected type is int")
        probe.write_text("let create = Framework_compute_bootstrap.job\n")
        run([*compile, "-package", "framework-compute.bootstrap", "-c", probe], work, env)
        run([stage / "bin/framework-policy", work / "probe.cmt"], work, env,
            rejection="restricted-module: Framework_compute_bootstrap.job")
        probe.write_text("let start = Framework_compute_internal.with_pool_start\n")
        run([*compile, "-package", "framework-compute.internal", "-c", probe], work, env,
            rejection="Unbound value Framework_compute_internal.with_pool_start")
        probe.write_text("module Private = Framework_compute_internal\nlet create = Private.job\n")
        run([*compile, "-package", "framework-compute.internal", "-c", probe], work, env)
        run([stage / "bin/framework-policy", work / "probe.cmt"], work, env,
            rejection="restricted-module: Framework_compute_internal")
    print(f"Installed {profile} compute package passed reviewed kernel, native/bytecode lifecycle and authority checks.")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True, choices=("dev", "release"))
    args = parser.parse_args()
    with (tempfile.TemporaryDirectory(prefix="framework-compute-installed-") as temporary,
          tempfile.TemporaryDirectory(prefix=".compute-install-", dir=ROOT) as build):
        qualify(args.profile, Path(temporary).resolve(), Path(build).resolve())


if __name__ == "__main__":
    main()
