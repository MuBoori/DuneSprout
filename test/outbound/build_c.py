"""Compile one test-only C program against the pinned static OpenSSL 3.5.10+ds.1."""
import argparse
import os
from pathlib import Path
import subprocess
import sys


def resolve_prefix(value):
    """The pinned OpenSSL prefix: the given value, else $DUNE_SOURCEROOT/.postgres/openssl."""
    if value:
        prefix = Path(value)
    elif os.environ.get("DUNE_SOURCEROOT"):
        prefix = Path(os.environ["DUNE_SOURCEROOT"]) / ".postgres/openssl"
    else:
        raise SystemExit("Set FRAMEWORK_OPENSSL_PREFIX to the absolute pinned OpenSSL prefix")
    if not prefix.is_absolute():
        raise SystemExit("Set FRAMEWORK_OPENSSL_PREFIX to the absolute pinned OpenSSL prefix")
    return prefix


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl-prefix", required=True)
    parser.add_argument("--include", action="append", default=[], type=Path)
    parser.add_argument("--define", action="append", default=[])
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("compiler", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    prefix = resolve_prefix(args.openssl_prefix)
    lib = next((prefix / name for name in ("lib", "lib64") if (prefix / name / "libssl.a").is_file()), None)
    if lib is None or not (lib / "libcrypto.a").is_file():
        raise SystemExit("Missing qualified static OpenSSL archives")
    system_libraries = ["-ldl", "-pthread"] if sys.platform.startswith("linux") else []
    subprocess.run([*args.compiler[1:], "-std=c11", "-Wall", "-Wextra", "-Werror",
                    *[f"-D{name}" for name in args.define], f"-I{prefix / 'include'}",
                    *[f"-I{path}" for path in args.include], args.source,
                    lib / "libssl.a", lib / "libcrypto.a", *system_libraries, "-o", args.output], check=True)


if __name__ == "__main__":
    main()
