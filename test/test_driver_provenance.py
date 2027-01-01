"""Reconstruct the reviewed Caqti 3.1.0 inputs from the distributed driver patch."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


ARCHIVE = "43cfd7d41627be269449d1f17c4962876d2b383d12fe8c0574e0e07aa3d95243"
ORIGINAL = "caqti-driver-postgresql/lib/caqti_driver_postgresql"
# Digests of the unmodified members of caqti-v3.1.0.tbz.
MEMBERS = {
    ORIGINAL + ".ml": "b64f79b85cae584f5a4677adfc2321c51ae85a5398aa54d92f7900052758acb0",
    ORIGINAL + ".mli": "8662aa5662e220a5951ae7ddc372c8372dfdff4aa46636b7e67301161b2a05ef",
    "shared/postgresql_conv.ml": "68d567b57da09d3867745388f9928a8395c627ff3f6ec75db550a143ea212125",
    "COPYING": "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903",
    "COPYING.LESSER": "da7eabb7bafdf7d3ae5e9f223aa5bdc1eece45ac569dc21b3b037520b4464768",
    "COPYING.LINKING": "b3772809857a9a804a7dac20e67df69ad409583501323303c4aa460c41108f55",
}


def check(name, data):
    if hashlib.sha256(data).hexdigest() != MEMBERS[name]:
        raise ValueError(f"Caqti source mismatch for {name}")


def verify_archive(path):
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != ARCHIVE:
            raise ValueError("unexpected Caqti source archive")
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:bz2") as archive:
            for name in MEMBERS:
                with archive.extractfile("caqti-v3.1.0/" + name) as member:
                    check(name, member.read())


def verify_distribution(driver):
    for name in ("COPYING", "COPYING.LESSER", "COPYING.LINKING"):
        check(name, (driver / name).read_bytes())
    header = b'# 1 "shared/postgresql_conv.ml"\n'
    conv = (driver / "postgresql_conv.ml").read_bytes()
    if not conv.startswith(header):
        raise ValueError("missing conversion source directive")
    check("shared/postgresql_conv.ml", conv[len(header):])

    # The two old labels are release names. Use the installed filenames
    # on both sides so Git can apply the reverse diff to temporary copies.
    diff = (driver / "upstream.patch").read_bytes()
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory).resolve()
        for suffix, old in ((".ml", "caqti-driver-postgresql.3.1.0"),
                            (".mli", "caqti_driver_postgresql.mli")):
            target = "framework_pg_driver" + suffix
            (tmp / target).write_bytes((driver / target).read_bytes())
            labels = f"--- {old}\n+++ {target}\n".encode()
            if diff.count(labels) != 1:
                raise ValueError("unexpected driver patch labels")
            diff = diff.replace(labels, f"--- {target}\n+++ {target}\n".encode())
        env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        env.update(GIT_CEILING_DIRECTORIES=str(tmp.parent), GIT_CONFIG_NOSYSTEM="1",
                   GIT_CONFIG_GLOBAL=os.devnull)

        def apply(*flags):
            return subprocess.run(["git", "apply", "--no-index", "--reverse", "-p0", *flags],
                                  cwd=tmp, env=env, input=diff, check=True, timeout=10,
                                  capture_output=True).stdout

        # An include filter alone would silently ignore a third file.
        entries = apply("--numstat", "-z").split(b"\0")
        if sorted(line.split(b"\t", 2)[-1] for line in entries) != [
                b"", b"framework_pg_driver.ml", b"framework_pg_driver.mli"]:
            raise ValueError("unexpected files in driver patch")
        apply("--include=framework_pg_driver.ml", "--include=framework_pg_driver.mli")
        for suffix in (".ml", ".mli"):
            check(ORIGINAL + suffix, (tmp / ("framework_pg_driver" + suffix)).read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("driver", type=Path)
    parser.add_argument("--archive", type=Path)
    args = parser.parse_args()
    try:
        if args.archive:
            verify_archive(args.archive)
        verify_distribution(args.driver)
    except (OSError, subprocess.SubprocessError, tarfile.TarError):
        sys.exit("Could not reconstruct the Caqti sources from the distributed driver")
    except ValueError as error:
        sys.exit(str(error))
    print("Caqti 3.1.0 driver, interface, conversion source and three notices verified.")
