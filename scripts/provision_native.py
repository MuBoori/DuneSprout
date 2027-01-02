#!/usr/bin/env python3
"""Build pinned OpenSSL, PostgreSQL and Argon2 into fresh workspace-local prefixes."""

import argparse
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DESTINATION = ROOT / ".postgres"


@dataclass(frozen=True)
class Source:
    name: str
    version: str
    extension: str
    url: str
    sha256: str

    @property
    def directory(self):
        return f"{self.name}-{self.version}"

    @property
    def filename(self):
        return f"{self.directory}.{self.extension}"


# The build label is bound to this exact ordered patch set and output hashes.
BACKPORT_SET = "97ce9dd8db649ae4ff4bcd7a71d20cf7e34bb50f8bdce8c7b3df5b767217b54f"
OPENSSL_BUILD = "3.5.10+ds.1"


def backports(data):
    fixes = data.get("openssl_backports")
    fingerprint = hashlib.sha256(json.dumps(fixes, sort_keys=True).encode()).hexdigest()
    if (fingerprint != BACKPORT_SET or data["openssl"]["version"] != "3.5.10"
            or data["openssl"]["sha256"] != "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"):
        raise ValueError("missing or unreviewed OpenSSL backports")
    return fixes


def patch_url(fix):
    return f"https://github.com/openssl/openssl/commit/{fix['commit']}.patch"


def patch_bytes(fix, source_dir):
    if source_dir is None:
        content = subprocess.check_output([
            "curl", "--disable", "--fail", "--silent", "--show-error", "--location",
            "--proto", "=https", "--proto-redir", "=https", "--retry", "2",
            "--connect-timeout", "20", "--max-time", "60", "--max-filesize", "131072",
            patch_url(fix)])
    else:
        content = (source_dir / (fix["commit"] + ".patch")).read_bytes()
    if hashlib.sha256(content).hexdigest() != fix["sha256"]:
        raise ValueError(f"checksum mismatch for {fix['cve']} patch")
    return content


def patch_openssl(source, source_dir, fixes):
    # Only library code is backported. Upstream's tests, docs and changelog
    # refer to the unreleased branch. Verify all final source bytes before Configure.
    for fix in fixes["patches"]:
        parts = patch_bytes(fix, source_dir).split(b"diff --git ")[1:]
        diff = b"".join(b"diff --git " + part for part in parts
                        if part.startswith((b"a/crypto/", b"a/providers/", b"a/ssl/")))
        if not diff:
            raise ValueError("empty OpenSSL backport")
        subprocess.run(["patch", "-f", "-F", "0", "-p1"], cwd=source, input=diff, check=True)
    for name, digest in fixes["outputs"].items():
        if hashlib.sha256((source / name).read_bytes()).hexdigest() != digest:
            raise ValueError(f"unexpected patched source: {name}")
    version = source / "VERSION.dat"
    contents = version.read_text()
    if contents.count("BUILD_METADATA=\n") != 1:
        raise ValueError("unexpected upstream build metadata")
    version.write_text(contents.replace("BUILD_METADATA=\n", f"BUILD_METADATA={fixes['build']}\n"))


def sources():
    data = json.loads((ROOT / "config" / "native-dependencies.json").read_text())
    fixes = backports(data)
    result = []
    for name, extension, host in (
        ("openssl", "tar.gz", "github.com"),
        ("postgresql", "tar.bz2", "ftp.postgresql.org"),
    ):
        source = Source(name, extension=extension, **data[name])
        url = urlsplit(source.url)
        if not (re.fullmatch(r"[0-9]+(?:\.[0-9]+)+", source.version)
                and re.fullmatch(r"[0-9a-f]{64}", source.sha256)
                and url.scheme == "https" and url.netloc == host
                and not url.query and not url.fragment
                and PurePosixPath(url.path).name == source.filename):
            raise ValueError(f"invalid source pin for {name}")
        result.append(source)
    argon2 = Source("phc-winner-argon2", extension="tar.gz", **data["argon2"])
    if not (re.fullmatch(r"[0-9]{8}", argon2.version)
            and re.fullmatch(r"[0-9a-f]{64}", argon2.sha256)
            and argon2.url == f"https://github.com/P-H-C/phc-winner-argon2/archive/{argon2.version}.tar.gz"):
        raise ValueError("invalid source pin for argon2")
    result.append(argon2)
    return result, fixes


def verify_archive(source, archive):
    with archive.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    if digest != source.sha256:
        raise ValueError(f"checksum mismatch for {source.filename}")
    print(f"Verified {source.filename}", flush=True)


def obtain_archive(source, stage, source_dir):
    archive = stage / source.filename
    if source_dir is None:
        subprocess.run(
            ["curl", "--disable", "--fail", "--silent", "--show-error", "--location",
             "--proto", "=https", "--proto-redir", "=https", "--retry", "2",
             "--connect-timeout", "20", "--max-time", "300", "--output", archive, source.url],
            check=True,
        )
    else:
        shutil.copyfile(source_dir / source.filename, archive)
    verify_archive(source, archive)
    return archive


def unpack(source, archive, stage):
    with tarfile.open(archive) as tar:
        members = tar.getmembers()
        for member in members:
            parts = PurePosixPath(member.name).parts
            if not parts or parts[0] != source.directory or ".." in parts:
                raise ValueError(f"unexpected archive path in {source.filename}")
        tar.extractall(stage, members=members, filter="data")
    return stage / source.directory


def run(directory, *args, env=None):
    subprocess.run(args, cwd=directory, check=True, env=env)


def build_openssl(source, prefix, image, jobs):
    # mkbuildinf.pl embeds the clock unless given a source timestamp.
    # Configure is extracted from the verified archive and is not patched.
    epoch = int((source / "Configure").stat().st_mtime)
    env = dict(os.environ, SOURCE_DATE_EPOCH=str(epoch), ZERO_AR_DATE="1")
    run(source, "perl", "Configure", f"--prefix={prefix}",
        f"--openssldir={prefix / 'ssl'}", "--libdir=lib",
        "shared", "no-deprecated", "no-engine", "no-legacy", env=env)
    run(source, "make", f"-j{jobs}", env=env)
    run(source, "make", "install_sw", f"DESTDIR={image}", env=env)


def add_libpq_runpath(pc, prefix):
    # Keep the binding and its consumers on the qualified libpq when a child
    # clears LD_LIBRARY_PATH. Use the final libdir, never the staging directory.
    if re.search(r"[:,\s$]", str(prefix)):
        raise ValueError("unsafe Linux libpq runtime search path")
    text = pc.read_text()
    libs = "Libs: -L${libdir} -lpq"
    fields = [line for line in text.splitlines() if line.startswith("Libs:")]
    if fields != [libs]:
        raise ValueError("unexpected libpq pkg-config linker flags")
    pc.write_text(text.replace(libs, libs + " -Wl,-rpath,${libdir}"))


def build_postgres(source, build, prefix, image, jobs):
    build.mkdir()
    run(build, source / "configure", f"--prefix={prefix}", f"--libdir={prefix / 'lib'}",
        "--without-readline", "--without-zlib", "--without-openssl")
    run(build, "make", f"-j{jobs}")
    run(build, "make", "install", f"DESTDIR={image}")
    if sys.platform == "linux":
        staged = image / prefix.relative_to(prefix.anchor)
        add_libpq_runpath(staged / "lib/pkgconfig/libpq.pc", prefix)


def build_argon2(source, staged, pin, jobs):
    # OPTTEST selects the reference C implementation. OPTTARGET also removes
    # the host-specific -march setting from upstream's unused compiler probe.
    install_prefix = "/argon2"
    options = ["CC=cc", "NO_THREADS=1", "OPTTARGET=generic", "OPTTEST=1",
               "LIBRARY_REL=lib", "BINARY_REL=bin", "INCLUDE_REL=include", "PKGCONFIG_REL=lib",
               f"ARGON2_VERSION={pin.version}", f"PREFIX={install_prefix}"]
    build_overrides = {
        "CFLAGS", "CPPFLAGS", "LDFLAGS", "GNUMAKEFLAGS", "MAKEFLAGS", "MAKEFILES",
        "MAKEOVERRIDES", "MFLAGS", "DESTDIR",
    }
    env = {key: value for key, value in os.environ.items() if key not in build_overrides}
    # Pass this through the environment so the pinned Makefile can still
    # append its C standard, reference implementation and threading flags.
    # Make turns $$ into $ for the shell. Keep the path out of Make syntax.
    env["CFLAGS"] = '-ffile-prefix-map="$$PWD"=.'
    env["ZERO_AR_DATE"] = "1"
    if sys.platform == "darwin":
        # Apple's linker otherwise records paths to temporary object files.
        env["LDFLAGS"] = "-Wl,-S"
    subprocess.run(["make", f"-j{jobs}", *options], cwd=source, env=env, check=True)
    # The pinned Makefile expands PREFIX/DESTDIR unquoted in shell recipes.
    # Keep both fixed and stage from the build's working directory.
    subprocess.run(["make", "install", "DESTDIR=../argon2-image", *options],
                   cwd=source, env=env, check=True)
    installed = source.parent / "argon2-image" / install_prefix.lstrip("/")
    metadata = installed / "lib" / "pkgconfig" / "libargon2.pc"
    contents = metadata.read_text()
    old_prefix = f"\nprefix={install_prefix}\n"
    if contents.count(old_prefix) != 1:
        raise ValueError("unexpected prefix field in staged Argon2 metadata")
    metadata.write_text(contents.replace(old_prefix, "\nprefix=${pcfiledir}/../..\n"))
    staged.parent.mkdir(parents=True, exist_ok=True)
    installed.rename(staged)


def verify_argon2_image(image, version):
    mac = sys.platform == "darwin"
    lib = image / "lib"
    shared = lib / ("libargon2.1.dylib" if mac else "libargon2.so.1")
    linker = lib / ("libargon2.dylib" if mac else "libargon2.so")
    if not (shared.is_file() and not shared.is_symlink() and linker.is_symlink()
            and linker.resolve() == shared and (image / "include" / "argon2.h").is_file()
            and (lib / "pkgconfig" / "libargon2.pc").is_file()):
        raise ValueError("staged Argon2 shared library and headers are incomplete")
    env = {key: value for key, value in os.environ.items() if not key.startswith("PKG_CONFIG_")}
    env["PKG_CONFIG_LIBDIR"] = str(lib / "pkgconfig")
    actual = subprocess.check_output(["pkg-config", "--modversion", "libargon2"], env=env, text=True)
    if actual.strip() != version:
        raise ValueError("staged Argon2 metadata does not match the source pin")
    symbols = subprocess.check_output(["nm", "-g", shared] if mac else ["nm", "-D", shared], text=True)
    if not re.search(r"\b_?argon2_ctx\b", symbols) or re.search(r"\b_?pthread_(create|join)\b", symbols):
        raise ValueError("staged Argon2 lacks the expected single-threaded ABI")


def verify_images(openssl, postgres, versions):
    mac = sys.platform == "darwin"
    crypto = openssl / "lib" / ("libcrypto.3.dylib" if mac else "libcrypto.so.3")
    pq = postgres / "lib" / ("libpq.5.dylib" if mac else "libpq.so.5")
    if not crypto.is_file() or not pq.is_file():
        raise ValueError("staged native shared libraries are incomplete")

    header = (openssl / "include" / "openssl" / "configuration.h").read_text()
    if not all(re.search(rf"^#\s*define\s+{flag}\b", header, re.MULTILINE)
               for flag in ("OPENSSL_NO_DEPRECATED", "OPENSSL_NO_ENGINE")):
        raise ValueError("staged OpenSSL headers lack the restricted configuration")
    if any((openssl / "lib" / "ossl-modules").glob("legacy.*")):
        raise ValueError("staged OpenSSL contains a legacy provider")
    symbols = subprocess.check_output(
        ["nm", "-g", crypto] if mac else ["nm", "-D", "--defined-only", crypto], text=True)
    if re.search(r"\b_?(?:RAND_(?:get_rand_method|set_rand_method|set_rand_engine|OpenSSL)|ENGINE_by_id)\b", symbols):
        raise ValueError("staged OpenSSL exports legacy random or engine APIs")
    linkages = subprocess.check_output(["otool", "-L", pq] if mac else ["ldd", pq], text=True)
    if re.search(r"\blib(?:ssl|crypto)[.\s]", linkages):
        raise ValueError("staged libpq links to conventional TLS")

    loader_var = "DYLD_LIBRARY_PATH" if mac else "LD_LIBRARY_PATH"
    openssl_env = dict(os.environ, **{loader_var: str(openssl / "lib")})
    actual_openssl = subprocess.check_output(
        [openssl / "bin" / "openssl", "version"], text=True, env=openssl_env)
    actual_postgres = subprocess.check_output([postgres / "bin" / "pg_config", "--version"], text=True)
    if not (actual_openssl.startswith(f"OpenSSL {versions[0]} ")
            and f"(Library: OpenSSL {versions[0]} " in actual_openssl
            and actual_postgres.strip() == f"PostgreSQL {versions[1]}"):
        raise ValueError("staged native versions do not match the source pins")
    for name in ("postgres", "initdb", "pg_ctl", "psql"):
        if not os.access(postgres / "bin" / name, os.X_OK):
            raise ValueError("staged PostgreSQL executables are incomplete")


def require_new_prefixes(prefixes):
    for prefix in prefixes:
        if os.path.lexists(prefix):
            raise ValueError(f"refusing to replace existing prefix {prefix}")


def activate(staged, prefixes):
    installed = []
    try:
        for image, prefix in zip(staged, prefixes, strict=True):
            image.rename(prefix)
            installed.append((prefix, image))
    except BaseException:
        for prefix, image in reversed(installed):
            prefix.rename(image)
        raise


@contextmanager
def native_stage(destination):
    # PGXS records absolute build paths in its installed Makefile.global.
    # Use the exclusive lock itself as a stable, private staging directory.
    # Never reuse or clean up a pre-existing lock, even after a crash.
    stage = destination / ".provision-native.lock"
    stage.mkdir(mode=0o700)
    try:
        yield stage
    finally:
        shutil.rmtree(stage)


def install(destination, source_dir, pins, jobs, argon2_only, fixes):
    if sys.platform not in ("darwin", "linux"):
        raise ValueError("native provisioning supports macOS and Linux")
    if destination.is_symlink():
        raise ValueError("refusing a symlink as the native destination")
    destination = destination.resolve()
    if not destination.is_relative_to(DEFAULT_DESTINATION):
        raise ValueError("destination is outside the workspace native root")
    destination.mkdir(parents=True, exist_ok=True)
    with native_stage(destination) as stage:
        names = ("argon2",) if argon2_only else ("openssl", "install", "argon2")
        prefixes = [destination / name for name in names]
        require_new_prefixes(prefixes)
        archives = [obtain_archive(pin, stage, source_dir) for pin in pins]
        staged_sources = [unpack(pin, archive, stage) for pin, archive in zip(pins, archives, strict=True)]
        image = stage / "image"
        staged = [image / prefix.relative_to(prefix.anchor) for prefix in prefixes]
        if not argon2_only:
            patch_openssl(staged_sources[0], source_dir, fixes)
            build_openssl(staged_sources[0], prefixes[0], image, jobs)
            build_postgres(staged_sources[1], stage / "postgres-build", prefixes[1], image, jobs)
            verify_images(*staged[:2], versions=[OPENSSL_BUILD, pins[1].version])
        build_argon2(staged_sources[-1], staged[-1], pins[-1], jobs)
        verify_argon2_image(staged[-1], pins[-1].version)
        require_new_prefixes(prefixes)
        activate(staged, prefixes)
        print(f"Installed verified native dependencies under {destination}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", type=Path, default=DEFAULT_DESTINATION,
                        help="parent of the new prefixes within this workspace's .postgres directory")
    parser.add_argument("--source-dir", type=Path,
                        help="use the pinned archive filenames from this directory without downloading")
    parser.add_argument("--check-sources", action="store_true",
                        help="verify local source archives without building or installing")
    parser.add_argument("--argon2-only", action="store_true",
                        help="select only Argon2 for an existing OpenSSL and PostgreSQL installation")
    parser.add_argument("--jobs", type=int, default=min(os.cpu_count() or 1, 8))
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    try:
        if not hasattr(hashlib, "file_digest") or not hasattr(tarfile, "data_filter"):
            raise ValueError("Python 3.12 or a Python 3.11 build with safe tar extraction is required")
        pins, fixes = sources()
        if args.argon2_only:
            pins = pins[-1:]
        if args.check_sources:
            source_dir = args.source_dir or DEFAULT_DESTINATION
            for pin in pins:
                verify_archive(pin, source_dir / pin.filename)
            if not args.argon2_only:
                for fix in fixes["patches"]:
                    patch_bytes(fix, source_dir)
        else:
            install(args.destination, args.source_dir, pins, args.jobs, args.argon2_only, fixes)
    except (OSError, ValueError, tarfile.TarError, subprocess.CalledProcessError) as error:
        print(f"Native provisioning failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
