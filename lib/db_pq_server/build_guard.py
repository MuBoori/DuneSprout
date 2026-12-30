#!/usr/bin/env python3
"""Build a reviewed PostgreSQL server module without probing ambient toolchains."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tempfile


def private_directory(path):
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError("output directory must be canonical")
    info = path.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise ValueError("output directory must be private")
    return path


def regular(path):
    if not path.is_absolute():
        raise ValueError("toolchain paths must be absolute")
    path = path.resolve(strict=True)
    if not path.is_file():
        raise ValueError("toolchain files must be regular")
    return path


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(65536), b""):
            result.update(chunk)
    return result.hexdigest()


def version(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=10,
                            env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "OPENSSL_CONF": "/dev/null"})
    if result.returncode:
        raise ValueError("toolchain probe refused")
    return result.stdout.strip()


def build(args):
    package = Path(__file__).resolve().parent.parent / "share/framework-db-pq-server"
    source = regular(package / "server_guard.c")
    policy = regular(package / "cert_policy.h")
    private_pair = regular(package / "private_pair.h")
    pg_config = regular(args.pg_config)
    compiler = regular(args.cc)
    if version(pg_config, "--version") != "PostgreSQL 19.0":
        raise ValueError("expected PostgreSQL 19.0 build tools")
    postgres = regular(Path(version(pg_config, "--bindir")) / "postgres")
    if version(postgres, "--version") != "postgres (PostgreSQL) 19.0":
        raise ValueError("expected PostgreSQL 19.0 server")
    pg_include = Path(version(pg_config, "--includedir-server"))
    pg_header = regular(pg_include / "pg_config.h")
    pg_magic = regular(pg_include / "fmgr.h")
    if not args.openssl_prefix.is_absolute():
        raise ValueError("OpenSSL prefix must be absolute")
    prefix = args.openssl_prefix.resolve(strict=True)
    openssl = regular(prefix / "bin/openssl")
    if not version(openssl, "version").startswith("OpenSSL 3.5.10+ds.1 "):
        raise ValueError("expected OpenSSL 3.5.10+ds.1")
    openssl_header = regular(prefix / "include/openssl/opensslv.h")
    if sys.platform == "darwin":
        suffix, linkage = ".3.dylib", ["-bundle", "-undefined", "dynamic_lookup"]
    elif sys.platform.startswith("linux"):
        suffix, linkage = ".so.3", ["-shared"]
    else:
        raise ValueError("unsupported module target")
    libraries = next((prefix / directory for directory in ("lib", "lib64")
                      if (prefix / directory / ("libssl" + suffix)).is_file()), None)
    if libraries is None:
        raise ValueError("expected OpenSSL shared libraries")
    ssl = regular(libraries / ("libssl" + suffix))
    crypto = regular(libraries / ("libcrypto" + suffix))
    destination = private_directory(args.output_directory)
    target = destination / "framework_pq_sql_guard.so"
    manifest = destination / "framework_pq_sql_guard.provenance.json"
    if os.path.lexists(target) or os.path.lexists(manifest):
        raise ValueError("guard output already exists")

    with tempfile.TemporaryDirectory(prefix=".guard-", dir=destination) as tmp:
        artifact = Path(tmp) / target.name
        command = [compiler, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-fPIC",
                   "-isystem", pg_include, "-isystem", prefix / "include", *linkage,
                   source, ssl, crypto, "-Xlinker", "-rpath", "-Xlinker", libraries,
                   "-o", artifact]
        result = subprocess.run(command, capture_output=True, timeout=60,
                                env={"PATH": "/usr/bin:/bin", "LC_ALL": "C"})
        if result.returncode:
            raise ValueError("guard compilation refused")
        provenance = {
            "schema_version": 1,
            "profile": "pq_sql_server_v1",
            "supported_profiles": [
                "pq_sql_server_v1", "pq_sql_physical_loopback_v2",
                "pq_private_pair_staging_v3", "pq_sql_physical_private_v4", "pq_standby_reader_private_v5",
            ],
            "postgresql": "19.0",
            "openssl": "3.5.10+ds.1",
            "os": sys.platform,
            "architecture": platform.machine(),
            "sha256": {name: digest(path) for name, path in (
                ("artifact", artifact), ("guard_source", source), ("certificate_policy", policy),
                ("private_pair_policy", private_pair),
                ("compiler", compiler), ("postgres", postgres), ("pg_config", pg_config),
                ("postgres_config_header", pg_header), ("postgres_magic_header", pg_magic),
                ("openssl_version_header", openssl_header), ("libssl", ssl), ("libcrypto", crypto),
            )},
        }
        details = Path(tmp) / manifest.name
        details.write_text(json.dumps(provenance, sort_keys=True) + "\n")
        artifact.chmod(0o500)
        details.chmod(0o400)
        for file in (artifact, details):
            with file.open("rb") as handle:
                os.fsync(handle.fileno())
        os.link(artifact, target)
        os.link(details, manifest)
        directory = os.open(destination, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("pg-config", "openssl-prefix", "output-directory"):
        parser.add_argument("--" + arg, type=Path, required=True)
    parser.add_argument("--cc", type=Path, default=Path("/usr/bin/cc"))
    args = parser.parse_args()
    try:
        build(args)
    except ValueError as exc:
        parser.exit(2, f"{exc}\n")
    except (OSError, subprocess.TimeoutExpired):
        parser.exit(2, "server guard build unavailable\n")


if __name__ == "__main__":
    main()
