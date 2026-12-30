"""Exercise Dune discovery, C linking and runtime loading from literal prefixes."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


root = Path(__file__).resolve().parent.parent
prefix = Path(sys.argv[1]).resolve()
openssl = Path(os.environ.get("FRAMEWORK_OPENSSL_PREFIX") or root / ".postgres" / "openssl").resolve()
library = "libargon2.1.dylib" if sys.platform == "darwin" else "libargon2.so.1"
crypto = "libcrypto.dylib" if sys.platform == "darwin" else "libcrypto.so"
openssl_image = next((openssl / directory / crypto).resolve(strict=True)
                     for directory in ("lib", "lib64") if (openssl / directory / crypto).is_file())
findlib_paths = subprocess.check_output(["ocamlfind", "printconf", "path"], text=True).splitlines()
switch_stubs = [str(Path(path) / "stublibs") for path in findlib_paths]
failures = []

with tempfile.TemporaryDirectory(prefix="framework-crypto-discovery-") as directory:
    test_dir = Path(directory).resolve()
    marker = test_dir / "owned-marker"
    marker.write_text("unchanged")
    cases = ("with spaces", "$CAMLORIGIN-$literal'[]")
    for index, suffix in enumerate(cases):
        candidate = test_dir / f"argon-{suffix}"
        openssl_alias = test_dir / f"openssl-{suffix}"
        shutil.copytree(prefix, candidate, symlinks=True)
        openssl_alias.symlink_to(openssl, target_is_directory=True)
        env = dict(os.environ, FRAMEWORK_ARGON2_PREFIX=str(candidate),
                   FRAMEWORK_OPENSSL_PREFIX=str(openssl_alias), literal="decoy")
        build = test_dir / f"build-{index}"
        dune = ["dune", "build", "--build-dir", build]
        result = subprocess.run(
            [*dune, "test/test_crypto_token.exe", "test/test_crypto_token.bc", "framework-crypto.install"],
            cwd=root, env=env, text=True, capture_output=True, timeout=120,
        )
        if result.returncode:
            failures.append(f"{suffix}: Dune build exited {result.returncode}\n{result.stdout}{result.stderr}")
            continue
        artifacts = build / "default" / "lib" / "crypto"
        if (Path((artifacts / "argon2_artifact.path").read_text()) != candidate / "lib" / library
                or Path((artifacts / "crypto_artifact.path").read_text()) != openssl_image):
            failures.append(f"{suffix}: discovery recorded a different library image")
            continue
        install = build / "install" / "default" / "lib"
        files = [
            install / "framework-crypto" / "META",
            install / "framework-crypto" / "dune-package",
            install / "framework-crypto" / "internal" / "framework_crypto_internal.cma",
            install / "framework-crypto" / "internal" / "framework_crypto_internal.cmxa",
            install / "framework-crypto" / "internal" / "libframework_crypto_internal_stubs.a",
            install / "stublibs" / "dllframework_crypto_internal_stubs.so",
        ]
        if not all(path.is_file() for path in files):
            failures.append(f"{suffix}: framework-crypto install artifacts are incomplete")
            continue
        stub_paths = [str(install / "stublibs"), *switch_stubs]
        if env.get("CAML_LD_LIBRARY_PATH"):
            stub_paths.append(env["CAML_LD_LIBRARY_PATH"])
        byte_env = dict(env, CAML_LD_LIBRARY_PATH=os.pathsep.join(stub_paths))
        executables = build / "default" / "test"
        for mode, extension, execution_env in (("native", ".exe", env), ("bytecode", ".bc", byte_env)):
            result = subprocess.run(
                [executables / f"test_crypto_token{extension}", "test", "token contract", "0"],
                cwd=root, env=execution_env, text=True, capture_output=True, timeout=15,
            )
            if result.returncode:
                failures.append(f"{suffix}: {mode} exited {result.returncode}\n{result.stdout}{result.stderr}")
            else:
                print(f"Verified {mode} startup through native prefixes named {suffix!r}.")
    if marker.read_text() != "unchanged":
        failures.append("The unrelated local marker was disturbed.")

    def reject_discovery(name, setting, candidate, diagnostic):
        env = dict(os.environ, FRAMEWORK_OPENSSL_PREFIX=str(openssl), FRAMEWORK_ARGON2_PREFIX=str(prefix))
        env[setting] = str(candidate)
        result = subprocess.run(
            ["dune", "build", "--build-dir", test_dir / f"reject-{name}", "lib/crypto/crypto_artifact.path"],
            cwd=root, env=env, text=True, capture_output=True, timeout=120,
        )
        if result.returncode == 0 or diagnostic not in result.stdout + result.stderr:
            failures.append(f"{name}: expected discovery refusal\n{result.stdout}{result.stderr}")
        else:
            print(f"Verified build discovery rejects {name}.")

    # Alter only copied headers or metadata to exercise the build checks
    # against shared libraries that would otherwise link successfully.
    for name, header, directive, replacement, diagnostic in [
        ("unpatched OpenSSL headers", "opensslv.h", r"^#\s*define\s+OPENSSL_FULL_VERSION_STR\s+.*$",
         '#define OPENSSL_FULL_VERSION_STR "3.5.10"', "missing OpenSSL backports"),
        ("older OpenSSL headers", "opensslv.h", r"^#\s*define\s+OPENSSL_VERSION_PATCH\s+\d+.*$",
         "#define OPENSSL_VERSION_PATCH 9", "unsupported OpenSSL version"),
        ("unrestricted OpenSSL headers", "configuration.h", r"^#\s*define\s+OPENSSL_NO_DEPRECATED\s*$",
         "/* no qualified deprecation profile */", "unqualified OpenSSL configuration"),
    ]:
        candidate = test_dir / name
        shutil.copytree(openssl / "include", candidate / "include")
        (candidate / openssl_image.parent.name).symlink_to(openssl_image.parent, target_is_directory=True)
        config = candidate / "include" / "openssl" / header
        changed, count = re.subn(directive, replacement, config.read_text(), flags=re.MULTILINE)
        if count != 1:
            raise SystemExit(f"{name}: fixture did not change the expected definition")
        config.write_text(changed)
        reject_discovery(name, "FRAMEWORK_OPENSSL_PREFIX", candidate, diagnostic)

    older_argon = test_dir / "older Argon2 metadata"
    shutil.copytree(prefix, older_argon, symlinks=True)
    metadata = older_argon / "lib" / "pkgconfig" / "libargon2.pc"
    if not metadata.resolve().is_relative_to(older_argon):
        raise SystemExit("older Argon2 metadata fixture must use a file inside the copied prefix")
    contents = metadata.read_text()
    if contents.count("Version: 20190702") != 1:
        raise SystemExit("older Argon2 metadata fixture did not find the qualified version")
    metadata.write_text(contents.replace("Version: 20190702", "Version: 20171227"))
    reject_discovery("older Argon2 metadata", "FRAMEWORK_ARGON2_PREFIX", older_argon,
                     "framework-crypto requires the source-qualified Argon2 20190702")

if failures:
    raise SystemExit("\n".join(failures))
