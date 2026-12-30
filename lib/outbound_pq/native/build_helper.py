"""Build a fixed-profile static helper and record the exact build inputs."""

import argparse
import hashlib
import json
from pathlib import Path
import os
import subprocess
import sys


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl-prefix", required=True)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--cert-policy", type=Path, required=True)
    parser.add_argument("--test-variant", type=Path, metavar="OUTPUT")
    parser.add_argument("compiler", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    prefix = Path(args.openssl_prefix) if args.openssl_prefix else (
        Path(os.environ["DUNE_SOURCEROOT"]) / ".postgres/openssl")
    if not prefix.is_absolute():
        raise SystemExit("Set FRAMEWORK_OPENSSL_PREFIX to the absolute pinned OpenSSL prefix")
    lib = next((prefix / name for name in ("lib", "lib64") if (prefix / name / "libssl.a").is_file()), None)
    if lib is None or not (lib / "libcrypto.a").is_file():
        raise SystemExit("Missing qualified static OpenSSL archives")
    ssl, crypto = lib / "libssl.a", lib / "libcrypto.a"
    target = args.test_variant or Path("framework-pq-outbound-helper")
    flags = ["-DFRAMEWORK_OUTBOUND_TEST_PROVIDER_WITHOUT_MLKEM"] if args.test_variant else []
    system_libraries = ["-ldl", "-pthread"] if sys.platform.startswith("linux") else []
    input_files = [Path(__file__), args.source, args.cert_policy, ssl, crypto]
    inputs = {file.name: sha256(file) for file in input_files} if not args.test_variant else {}
    subprocess.run([*args.compiler[1:], "-std=c11", "-Wall", "-Wextra", "-Werror",
                    *flags, f"-I{prefix / 'include'}", f"-I{args.cert_policy.parent}", args.source,
                    ssl, crypto, *system_libraries, "-o", target], check=True)
    if not args.test_variant:
        digest = sha256(target)
        Path("outbound_helper_digest.ml").write_text(f'let sha256 = "{digest}"\n', encoding="ascii")
        if {file.name: sha256(file) for file in input_files} != inputs:
            raise SystemExit("PQ outbound native build input changed")
        provenance = {"schema_version": 1, "profile": "pq_https_1_1_client_v1",
                      "openssl": "3.5.10+ds.1", "helper_sha256": digest, "inputs_sha256": inputs}
        Path("provenance-v1.json").write_text(json.dumps(provenance, sort_keys=True) + "\n", encoding="ascii")


if __name__ == "__main__":
    main()
