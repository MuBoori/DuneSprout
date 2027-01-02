import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch


def reject(script, *args, reason):
    result = subprocess.run(
        [sys.executable, script, *args], capture_output=True, text=True, timeout=10,
    )
    if result.returncode != 1 or reason not in result.stderr:
        raise SystemExit(f"Expected provisioning rejection for {reason}: {result.stderr}")


with tempfile.TemporaryDirectory(prefix="framework-provision-native-") as directory:
    base = Path(directory)
    workspace = base / "workspace"
    scripts_dir = workspace / "scripts"
    config_dir = workspace / "config"
    native_dir = workspace / ".postgres"
    outside = base / "outside"
    for path in (scripts_dir, config_dir, native_dir, outside):
        path.mkdir(parents=True, exist_ok=True)

    script = scripts_dir / "provision_native.py"
    shutil.copyfile(sys.argv[1], script)
    manifest = config_dir / "native-dependencies.json"
    shutil.copyfile(sys.argv[2], manifest)
    pins = json.loads(manifest.read_text())
    version = pins["openssl"]["version"]
    # The release alone must never be accepted as the patched build.
    fixes = pins.pop("openssl_backports")
    manifest.write_text(json.dumps(pins))
    reject(script, "--check-sources", reason="OpenSSL backports")
    pins["openssl_backports"] = fixes
    original = fixes["patches"].copy()
    fixes["patches"].pop()
    manifest.write_text(json.dumps(pins))
    reject(script, "--check-sources", reason="OpenSSL backports")
    fixes["patches"] = original
    manifest.write_text(json.dumps(pins))
    helper = runpy.run_path(str(script))
    # Exercise Linux metadata on both hosts, without building a native image.
    prefix = workspace / ".postgres" / "install"
    pc = base / "libpq.pc"
    libs = "Libs: -L${libdir} -lpq\n"
    private = "Libs.private: -lpgcommon -lpgport -lm\n"
    pc.write_text(libs + private)
    helper["add_libpq_runpath"](pc, prefix)
    assert pc.read_text() == "Libs: -L${libdir} -lpq -Wl,-rpath,${libdir}\n" + private
    for contents, target in [(private, prefix), (libs * 2, prefix),
                             (libs, prefix / "x:y"), (libs, prefix / "x,y")]:
        pc.write_text(contents)
        try:
            helper["add_libpq_runpath"](pc, target)
        except ValueError:
            assert pc.read_text() == contents
        else:
            raise SystemExit("unsafe or ambiguous libpq RUNPATH accepted")

    for fix in original:
        (native_dir / (fix["commit"] + ".patch")).write_bytes(b"corrupt patch")
        try:
            helper["patch_bytes"](fix, native_dir)
        except ValueError as exc:
            if "checksum mismatch" not in str(exc):
                raise
        else:
            raise SystemExit("corrupt OpenSSL patch accepted")
    (native_dir / f"openssl-{version}.tar.gz").write_bytes(b"corrupt archive")
    reject(script, "--check-sources", reason="checksum mismatch")

    archive = native_dir / "phc-winner-argon2-20190702.tar.gz"
    archive.write_bytes(b"corrupt archive")
    # PostgreSQL installs the absolute configure and build directories in PGXS.
    # Exercise two attempts without building anything or fetching an archive.
    install = helper["install"]
    stages = []
    def observe(pin, stage, source_dir):
        assert stage.is_dir() and stage.stat().st_mode & 0o077 == 0
        stages.append(stage)
        (stage / "probe").touch(exist_ok=False)
        raise InterruptedError("stop before download")

    with patch.dict(install.__globals__, obtain_archive=observe):
        for _ in range(2):
            try:
                install(native_dir, None, [object()], 1, False, fixes)
            except InterruptedError:
                assert not stages[-1].exists()
            else:
                raise AssertionError("injected interruption went missing")
        assert stages[0] == stages[1], "random staging leaks into installed PGXS metadata"
        lock = native_dir / ".provision-native.lock"
        lock.symlink_to(outside, target_is_directory=True)
        try:
            install(native_dir, None, [object()], 1, False, fixes)
        except FileExistsError:
            assert lock.is_symlink() and len(stages) == 2
        else:
            raise AssertionError("existing staging lock was reused")
        lock.unlink()
    for name in ("openssl", "install"):
        (native_dir / name).mkdir()
        (native_dir / name / "sentinel").write_text(name)
    reject(
        script, "--argon2-only", "--source-dir", native_dir,
        reason=f"checksum mismatch for {archive.name}",
    )
    if (native_dir / "argon2").exists() or any(
        (native_dir / name / "sentinel").read_text() != name for name in ("openssl", "install")
    ):
        raise SystemExit("Argon2-only provisioning disturbed existing prefixes.")
    (native_dir / "argon2").symlink_to(outside, target_is_directory=True)
    reject(
        script, "--argon2-only", "--source-dir", native_dir,
        reason="refusing to replace existing prefix",
    )

    redirected = native_dir / "redirect"
    redirected.symlink_to(outside, target_is_directory=True)
    reject(
        script, "--destination", redirected / "nested", "--source-dir", native_dir,
        reason="outside the workspace native root",
    )
    if any(outside.iterdir()):
        raise SystemExit("Provisioning wrote outside the authorized native root.")

    # Match the pinned Makefile's relative install variables without requiring
    # a downloaded archive for this focused installer regression.
    state = base / "stage"
    source = state / "source with spaces"
    staged = state / "image" / "argon2"
    source.mkdir(parents=True)
    (source / "Makefile").write_text("""
CFLAGS += -std=c89 -DARGON2_NO_THREADS
all:
	printf '%s\\n' $(CFLAGS) $(LDFLAGS) "$(ZERO_AR_DATE)" > build-flags
	printf '%s\\n' "$(BINARY_REL)" "$(INCLUDE_REL)" "$(PKGCONFIG_REL)" > layout
install:
	mkdir -p $(DESTDIR)$(PREFIX)/lib
	mkdir -p $(DESTDIR)$(PREFIX)/$(BINARY_REL) $(DESTDIR)$(PREFIX)/$(INCLUDE_REL)
	mkdir -p $(DESTDIR)$(PREFIX)/$(PKGCONFIG_REL)/pkgconfig
	cp layout $(DESTDIR)$(PREFIX)/$(BINARY_REL)/layout
	touch $(DESTDIR)$(PREFIX)/$(INCLUDE_REL)/argon2.h
	printf '\\nprefix=%s\\n' "$(PREFIX)" > $(DESTDIR)$(PREFIX)/$(PKGCONFIG_REL)/pkgconfig/libargon2.pc
""")
    sentinel = outside / "sentinel"
    sentinel.write_text("owned marker")
    build = runpy.run_path(str(script))["build_argon2"]
    overrides = {
        "CFLAGS": "-march=native", "ZERO_AR_DATE": "0", "LDFLAGS": "-unexpected",
        "BINARY_REL": "../../../outside/bin",
        "INCLUDE_REL": "../../../outside/include",
        "PKGCONFIG_REL": "../../../outside/lib",
    }
    try:
        with patch.dict(os.environ, overrides):
            build(source, staged, SimpleNamespace(version="20190702"), 1)
    finally:
        if list(outside.iterdir()) != [sentinel] or sentinel.read_text() != "owned marker":
            raise SystemExit("Inherited Make layout escaped Argon2 staging into the disposable sentinel directory.")
    if (staged / "bin" / "layout").read_text().splitlines() != ["bin", "include", "lib"]:
        raise SystemExit("Argon2 Make build did not pin the install layout.")
    if not (staged / "include" / "argon2.h").is_file():
        raise SystemExit("Argon2 header was not staged under its fixed include directory.")
    flags = [f"-ffile-prefix-map={source.resolve()}=.", "-std=c89", "-DARGON2_NO_THREADS"]
    if sys.platform == "darwin":
        flags.append("-Wl,-S")
    if (source / "build-flags").read_text().splitlines() != [*flags, "1"]:
        raise SystemExit("Argon2 build did not normalize paths while preserving upstream C flags.")

    # The pinned archive gives Configure a fixed modification time.
    configure = source / "Configure"
    configure.touch()
    os.utime(configure, (1700000000, 1700000000))
    with patch.dict(os.environ, SOURCE_DATE_EPOCH="9", ZERO_AR_DATE="0"), patch.object(subprocess, "run") as commands:
        runpy.run_path(str(script))["build_openssl"](source, base / "openssl", state / "image", 1)
        assert len(commands.call_args_list) == 3
        for call in commands.call_args_list:
            assert call.kwargs["env"]["SOURCE_DATE_EPOCH"] == "1700000000"
            assert call.kwargs["env"]["ZERO_AR_DATE"] == "1"
        assert os.environ["SOURCE_DATE_EPOCH"] == "9"
        assert os.environ["ZERO_AR_DATE"] == "0"

print("Verified isolated native build timestamps and Argon2 paths.")
print("Verified native provisioning rejects corrupt archives, existing prefixes and symlink ancestors.")
print("Verified Argon2 build and install use the fixed staging layout despite inherited overrides.")
