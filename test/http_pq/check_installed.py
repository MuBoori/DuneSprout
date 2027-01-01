"""Independently stage the optional transport and qualify installed consumers."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def call(args, cwd, env, *, expected=None, timeout=160):
    result = subprocess.run(args, cwd=cwd, env=env, text=True, capture_output=True, timeout=timeout)
    if expected is None:
        if result.returncode:
            raise RuntimeError(result.stdout + result.stderr)
    elif result.returncode == 0 or expected not in result.stderr:
        raise RuntimeError(f"missing installed refusal {expected!r}: " + result.stdout + result.stderr)
    return result.stdout


def sha256(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def provenance(stage, helper, prefix):
    path = stage / "share/framework-http-pq/provenance-v1.json"
    value = json.loads(path.read_text())
    lib = next(prefix / name for name in ("lib", "lib64") if (prefix / name / "libssl.a").is_file())
    inputs = [ROOT / "lib/http_pq/native/build_helper.py", ROOT / "lib/http_pq/native/server.c",
              ROOT / "lib/db_pq/native/cert_policy.h", lib / "libssl.a", lib / "libcrypto.a"]
    assert value == {"schema_version": 1, "profile": "pq_http_1_1_loopback_v1", "openssl": "3.5.10+ds.1",
                     "helper_sha256": sha256(helper), "inputs_sha256": {file.name: sha256(file) for file in inputs}}
    print("installed native helper and exact source and archive provenance verified", flush=True)


def compile_consumers(stage, owned, env):
    module = "Framework_http_pq_bootstrap"
    explicit = "framework-http-pq.bootstrap,framework-http.internal,eio,eio_main,framework-core,framework-http"
    ordinary = owned / "ordinary.ml"
    checker = stage / "bin/framework-policy"
    probe = owned / "installed_probe.ml"
    shutil.copyfile(ROOT / "test/http_pq/installed_probe.ml", probe)
    for compiler, mode in (("ocamlopt", "native"), ("ocamlc", "byte")):
        command = ["ocamlfind", compiler, "-thread", "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", "-package"]
        for source, package, diagnostic in (
            (f"let run = {module}.serve_one", "framework-http", f"Unbound module {module}"),
            (f"let value : {module}.configuration = ()", explicit, f"{module}.configuration"),
            (f"let value : {module}.public_routes = ()", explicit, f"{module}.public_routes"),
            (f"let origin = {module}.verified_origin", explicit, "Unbound value"),
            (f"let raw = {module}.serve_fd", explicit, "Unbound value"),
            (f"let value : {module}.Operator.t = ()", explicit, "Operator.t"),
            (f"let value : {module}.Operator.generation = ()", explicit, "Operator.generation"),
            (f"let run op (app : Framework_http.Http.t) g = "
             f"{module}.Operator.serve_enrolled op [g, app]", explicit, "public_routes"),
            (f"let value : {module}.Operator.floor = ()", explicit, "Operator.floor"),
        ):
            ordinary.write_text(source + "\n")
            call([*command, package, "-c", ordinary], owned, env, expected=diagnostic)
        for source, forbidden in (
            ("let response = Framework_http.Http.text \"ok\"", False),
            (f"let run = {module}.serve_one", True),
            (f"module Run = {module}\nlet run = Run.serve_one", True),
            (f"let run = {module}.serve", True),
            (f"module Run = {module}\nlet run = Run.serve", True),
            (f"let revoke = {module}.Operator.revoke", True),
            (f"let serve = {module}.Operator.serve_enrolled", True),
            (f"let retain = {module}.Operator.with_retained_operator", True),
            (f"module O = {module}.Operator\nlet journal = O.retained_floor", True),
            (f"module O = {module}.Operator\nlet activate = O.activate", True),
        ):
            ordinary.write_text(source + "\n")
            call([*command, explicit, "-c", ordinary], owned, env)
            call([checker, ordinary.with_suffix(".cmt")], owned, env,
                 expected="restricted-module" if forbidden else None)
        executable = owned / ("probe-" + mode)
        call([*command, explicit, "-linkpkg", probe, "-o", executable], owned, env)
        print(f"installed {mode} bootstrap, opacity and ordinary policy qualified", flush=True)
        yield executable, mode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    parser.add_argument("--profile", choices=("dev", "release"), default="release")
    parser.add_argument("--jobs", choices=range(1, 4), type=int, default=1)
    parser.add_argument("--operator-only", action="store_true",
                        help="run the installed operator fixtures and package boundary checks")
    args = parser.parse_args()
    openssl = args.openssl_prefix.resolve()
    with tempfile.TemporaryDirectory(prefix="fw-pq-http-install-") as directory:
        owned = Path(directory).resolve()
        stage = owned / "stage"
        env = dict(os.environ, FRAMEWORK_OPENSSL_PREFIX=str(openssl))
        env.pop("DUNE_BUILD_DIR", None)
        env.pop("OCAMLPATH", None)

        def install(packages, name):
            with tempfile.TemporaryDirectory(prefix=f".fw-pq-http-{name}-", dir=ROOT) as build:
                options = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
                call(["dune", "build", *options, "--only-packages", ",".join(packages), "-j", str(args.jobs),
                      *(p + ".install" for p in packages)], ROOT, env)
                call(["dune", "install", *options, "--prefix", stage, *packages], ROOT, env)

        install(["framework-core", "framework-view", "framework-http", "framework-policy"], "prerequisites")
        env["OCAMLPATH"] = str(stage / "lib")
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
        install(["framework-http-pq"], "transport")
        resolved = call(["ocamlfind", "query", "framework-http-pq.bootstrap"], owned, env)
        assert Path(resolved.strip()).resolve().is_relative_to(stage)
        ordinary = call(["ocamlfind", "query", "-recursive", "framework-http"], owned, env)
        assert not any(Path(path).name == "framework-http-pq" for path in ordinary.splitlines())
        assert not list((stage / "lib").glob("framework-db*"))

        helper = stage / "lib/framework-http-pq/framework-pq-http-helper"
        assert helper.is_file() and not helper.is_symlink() and os.access(helper, os.X_OK)
        provenance(stage, helper, openssl)
        for executable, mode in compile_consumers(stage, owned, env):
            if args.operator_only:
                continue
            options = ["--installed-byte"] if mode == "byte" else []
            checked = call(["python3", "-B", ROOT / "test/http_pq/qualify_dispatch.py",
                            "--worker", executable, "--helper", helper, "--openssl-prefix", openssl,
                            "--rsa-certificate", ROOT / "test/pq_postgres/rejected-test-root.pem", *options],
                           owned, env)
            print(checked, end="", flush=True)
        features = ("operator",) if args.operator_only else ("listener", "operator")
        for feature in features:
            source = owned / (feature + "_probe.ml")
            shutil.copyfile(ROOT / "test/http_pq" / source.name, source)
            for compiler, mode in (("ocamlopt", "native"), ("ocamlc", "byte")):
                executable = owned / (feature + "-" + mode)
                call(["ocamlfind", compiler, "-thread", "-w", "+8+74", "-warn-error", "+8+74", "-package",
                      "framework-http-pq.bootstrap,eio,eio.unix,eio_main,framework-core,framework-http",
                      "-linkpkg", source, "-o", executable], owned, env)
                options = ["--installed-byte"] if mode == "byte" else []
                output = call(["python3", "-B", ROOT / "test/http_pq" / f"qualify_{feature}.py",
                               "--worker", executable, "--helper", helper, "--openssl-prefix", openssl,
                               "--rsa-certificate", ROOT / "test/pq_postgres/rejected-test-root.pem", *options],
                              owned, env)
                print(output, end="", flush=True)
        subject = "operator" if args.operator_only else "package"
        print(f"independently staged optional PQ HTTP {subject} qualified", flush=True)


if __name__ == "__main__":
    main()
