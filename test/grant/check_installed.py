"""Stage the audit and grant packages and qualify an independent installed consumer.

The consumer is a separate Dune project that resolves every framework library
from the staged prefix. It builds the grant codec, verification and frozen
vector cases natively and as bytecode against the installed libraries and runs
them, then runs the framework-grant issue cases against the installed
executable. It also checks the package boundary: the installed documentation
and schema match the reviewed ones, the issuer resolves only from the stage,
and the installed policy checker refuses ordinary code that names the issuer.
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
LIBRARIES = ("framework-audit framework-audit.grant framework-grant.issuer framework-crypto "
             "framework-crypto.bootstrap base64 digestif eio eio_main")

# Ordinary code that names the issuer: compiles, refused by policy.
ISSUER_USER = """let issue = Framework_grant_issuer.issue
let sign = Framework_grant_issuer.sign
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
    with tempfile.TemporaryDirectory(prefix="fw-grant-install-") as temp:
        owned = Path(temp).resolve()
        stage, app = owned / "prefix", owned / "application"
        with tempfile.TemporaryDirectory(prefix=".fw-grant-build-", dir=ROOT) as build:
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

        for name in ("framework-audit.grant", "framework-grant.issuer"):
            resolved = Path(run(["ocamlfind", "query", name], owned, env).strip()).resolve()
            assert resolved.is_relative_to(stage), (name, resolved)
        assert (stage / "doc/framework-grant/grants.md").read_bytes() == (ROOT / "docs/grants.md").read_bytes()
        schema = stage / "share/framework-grant/grant-output-v1.schema.json"
        assert schema.read_bytes() == (ROOT / "docs/grant-output-v1.schema.json").read_bytes()
        grant_exe = stage / "bin/framework-grant"
        checker = stage / "bin/framework-policy"
        assert grant_exe.is_file() and checker.is_file()

        app.mkdir()
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        for source in ("test_grant.ml", "grant_v1_vector.txt"):
            shutil.copy(ROOT / "test/grant" / source, app)
        (app / "issuer_user.ml").write_text(ISSUER_USER)
        (app / "dune").write_text(f"""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(executable (name test_grant) (modes native byte) (modules test_grant) (libraries {LIBRARIES}))
(library (name issuer_user) (modules issuer_user) (libraries framework-grant.issuer))
""")
        build = ["dune", "build", "--root", ".", "--profile", profile, "-j", str(args.jobs)]
        run([*build, "test_grant.exe", "test_grant.bc", "issuer_user.cma"], app, env)
        objs = app / "_build/default"

        refused = subprocess.run([str(checker), str(objs / ".issuer_user.objs/byte/issuer_user.cmt")],
                                 cwd=app, env=env, capture_output=True, text=True, timeout=60)
        assert refused.returncode != 0 and "restricted-module" in refused.stderr, refused.stderr
        for symbol in ("Framework_grant_issuer.issue", "Framework_grant_issuer.sign"):
            assert symbol in refused.stderr, (symbol, refused.stderr)
        print(f"{profile}: installed policy refuses ordinary access to the grant issuer", flush=True)

        for binary in (objs / "test_grant.exe", objs / "test_grant.bc"):
            output = run([binary], app, env)
            print(f"{profile} {binary.suffix[1:]}: {output.strip().splitlines()[-1]}", flush=True)
        output = run([sys.executable, "-B", ROOT / "test/grant/test_issue.py", grant_exe, objs / "test_grant.exe",
                      schema], app, env)
        print(f"{profile} framework-grant: {output.strip().splitlines()[-1]}", flush=True)
        print(f"{profile}: independently installed grant consumer qualified", flush=True)


if __name__ == "__main__":
    main()
