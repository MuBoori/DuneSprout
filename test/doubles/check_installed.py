"""Stage the outbound and process packages and qualify an independent installed consumer of both test doubles.

The consumer is a separate Dune project that resolves every framework library from the staged prefix. The application
modules, the tests and the example with a real program are those of docs/test-clients.md (test/guide_examples). It shows

- that both doubles work from the installed packages, natively and as bytecode, and need no native helper or guard;
- that the same application modules work with the installed runner, guard and program file;
- that the installed policy checker accepts the application modules and refuses code that names a double;
- that no installed library but a double needs one, by the closure of the installed META files, and that an
  application with both bootstraps links none, by the symbols of its executable.
"""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
EXAMPLES = ROOT / "test/guide_examples"
PACKAGES = ["framework-core", "framework-policy", "framework-db", "framework-migrate", "framework-crypto",
            "framework-console-eio", "framework-audit", "framework-outbound", "framework-process"]
DOUBLES = {"framework-core.scripted": "Framework_scripted", "framework-outbound.fake": "Framework_outbound_fake",
           "framework-process.fake": "Framework_process_fake"}
ENTRY = re.compile(r"(?:^|\s)_?caml([A-Za-z0-9_]+?)(?:\$entry|__entry|\.entry)$")

APPLICATION = """let () =
  Eio_main.run @@ fun env ->
  Framework_outbound_bootstrap.with_client env None Declared_endpoint.registry @@ fun client _ ->
  assert (Billing.notify client Declared_endpoint.billing "{}" = `Not_sent);
  Framework_process_bootstrap.with_runner env None Declared.registry @@ fun runner _ ->
  assert (Thumbnail.make runner Declared.thumbnail "one" = Error `Failed);
  print_endline "application: both refused without settings"
"""
NAMES_A_DOUBLE = """let client = Framework_outbound_fake.with_client
module Runner = Framework_process_fake
module Applied = (functor (X : sig type t end) -> struct type kept = X.t end) (Framework_scripted.Process)
"""


def run(args, cwd, env, *, timeout=900):
    result = subprocess.run([str(a) for a in args], cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout[-2000:]}{result.stderr[-4000:]}")
    return result.stdout


def units(path, env):
    found = {match.group(1) for line in run(["nm", "-g", path], ROOT, env).splitlines()
             if not re.search(r"\sU\s", line) if (match := ENTRY.search(line))}
    assert "Std_exit" in found, path
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    profile, env = args.profile, dict(os.environ)
    for name in ("DUNE_BUILD_DIR", "OCAMLPATH", *(name for name in env if name.startswith("FRAMEWORK_PROCESS_"))):
        env.pop(name, None)
    with tempfile.TemporaryDirectory(prefix="fw-doubles-install-") as temp:
        owned = Path(temp).resolve()
        stage, app = owned / "prefix", owned / "application"
        with tempfile.TemporaryDirectory(prefix=".fw-doubles-build-", dir=ROOT) as build:
            options = ["--root", ".", "--build-dir", Path(build).name, "--profile", profile]
            run(["dune", "build", *options, "--only-packages", ",".join(PACKAGES), "-j", args.jobs,
                 *(p + ".install" for p in PACKAGES)], ROOT, env)
            run(["dune", "install", *options, "--prefix", stage, *PACKAGES], ROOT, env)
        env["OCAMLPATH"] = str(stage / "lib")
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join([*stubs, *filter(None, [env.get("CAML_LD_LIBRARY_PATH")])])

        for name in DOUBLES:
            resolved = Path(run(["ocamlfind", "query", name], owned, env).strip()).resolve()
            assert resolved.is_relative_to(stage), (name, resolved)
        installed = [line.split()[0] for line in run(["ocamlfind", "list"], owned, env).splitlines()
                     if line.startswith("framework-")]
        closures = {name: set(run(["ocamlfind", "query", "-recursive", "-format", "%p", name], owned, env).split())
                    for name in installed if name not in DOUBLES}
        assert {"framework-outbound.bootstrap", "framework-process.bootstrap"} <= set(closures), sorted(closures)
        needy = {name: sorted(closure & set(DOUBLES)) for name, closure in closures.items() if closure & set(DOUBLES)}
        assert not needy, ("an installed library needs a test double", needy)
        control = set(run(["ocamlfind", "query", "-recursive", "-format", "%p", "framework-outbound.fake"], owned,
                          env).split())
        assert "framework-core.scripted" in control and not {name for name in control if re.search(
            r"\.(startup|bootstrap|testing|grant)$", name)}, sorted(control)
        print(f"{profile}: none of {len(closures)} installed libraries needs a test double", flush=True)

        app.mkdir()
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        for source in ("billing", "thumbnail", "declared", "test_calls", "test_runs", "real_program",
                       "fixture_thumbnail"):
            shutil.copy(EXAMPLES / f"{source}.ml", app)
        # The endpoint of test_calls.ml, for the application that links no double.
        text = (EXAMPLES / "test_calls.ml").read_text()
        (app / "declared_endpoint.ml").write_text(text[:text.index("module O =")])
        (app / "production.ml").write_text(APPLICATION)
        (app / "names_a_double.ml").write_text(NAMES_A_DOUBLE)
        facades = "framework-outbound framework-process"
        (app / "dune").write_text(f"""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(library (name application) (wrapped false) (modules billing thumbnail) (libraries {facades}))
(library (name declared) (wrapped false) (modules declared declared_endpoint) (libraries {facades}))
(executables (names test_calls test_runs) (modes native byte) (modules test_calls test_runs)
 (libraries application declared {facades} framework-outbound.fake framework-process.fake eio_main))
(executables (names production real_program fixture_thumbnail) (modules production real_program fixture_thumbnail)
 (libraries application declared {facades} framework-outbound.bootstrap framework-process.startup
  framework-process.bootstrap eio_main))
(library (name names_a_double) (modules names_a_double)
 (libraries framework-core.scripted framework-outbound.fake framework-process.fake))
""")
        targets = ["test_calls.exe", "test_calls.bc", "test_runs.exe", "test_runs.bc", "production.exe",
                   "real_program.exe", "fixture_thumbnail.exe", "names_a_double.cma"]
        run(["dune", "build", "--root", ".", "--profile", profile, "-j", args.jobs, *targets], app, env)
        built, checker = app / "_build/default", stage / "bin/framework-policy"

        test = {**env, "FRAMEWORK_ENV": "test"}
        for binary in ("test_calls.exe", "test_calls.bc", "test_runs.exe", "test_runs.bc"):
            print(f"{profile} {binary}: {run([built / binary], app, test, timeout=60).strip()}", flush=True)
        linked = units(built / "test_calls.exe", env) | units(built / "test_runs.exe", env)
        assert set(DOUBLES.values()) <= linked, "the search for modules does not find a double"
        production = units(built / "production.exe", env)
        assert {"Framework_outbound_bootstrap", "Framework_process_bootstrap"} <= production
        assert not production & set(DOUBLES.values()), production & set(DOUBLES.values())
        print(f"{profile} {run([built / 'production.exe'], app, test, timeout=60).strip()}, links no double", flush=True)

        roots = ["--build-root", built, "--allow-root", "Framework_outbound", "--allow-root", "Framework_process"]
        for unit in ("billing", "thumbnail"):
            run([checker, *roots, built / f".application.objs/byte/{unit}.cmt"], app, env, timeout=60)
        refused = subprocess.run([str(a) for a in (checker, *roots, built / ".names_a_double.objs/byte/names_a_double.cmt")],
                                 cwd=app, env=env, capture_output=True, text=True, timeout=60)
        assert refused.returncode == 1, (refused.returncode, refused.stderr)
        for module in DOUBLES.values():
            assert f"restricted-module: {module}" in refused.stderr, (module, refused.stderr)
        print(f"{profile}: the installed checker accepts the application and refuses the doubles", flush=True)

        work, listed = owned / "work", owned / "programs"
        work.mkdir(mode=0o700)
        program = built / "fixture_thumbnail.exe"
        listed.write_text("framework.process.programs.v1\nprogram=thumbnail "
                          f"path={program} sha256={hashlib.sha256(program.read_bytes()).hexdigest()}\n")
        listed.chmod(0o600)
        [guard] = (stage / "lib/framework-process").glob("framework-process-guard")
        print(f"{profile} " + run([built / "real_program.exe"], app, {
            **test, "FRAMEWORK_PROCESS_GUARD": str(guard), "FRAMEWORK_PROCESS_WORK_DIRECTORY": str(work),
            "FRAMEWORK_PROCESS_PROGRAM_FILE": str(listed)}, timeout=60).strip(), flush=True)
        print(f"{profile}: independently installed consumer of the test doubles qualified", flush=True)


if __name__ == "__main__":
    main()
