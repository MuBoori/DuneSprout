"""Exercise interop under a conflicting search path and a mismatched selected image."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from crypto_cli_images import openssl_images

inputs = Path(sys.argv[1]).resolve()
harness = Path(__file__).with_name("test_crypto_pq_cli.py").resolve()
artifact = Path("../lib/crypto/crypto_artifact.path")
crypto = Path(artifact.read_text().strip())
darwin = sys.platform == "darwin"
ssl = (crypto.parent / ("libssl.dylib" if darwin else "libssl.so")).resolve()
cli = crypto.parent.parent / "bin" / "openssl"

with tempfile.TemporaryDirectory(prefix="framework-cli-libraries-") as directory:
    root = Path(directory)
    other = root / "other"
    other.mkdir()
    for library in (crypto, ssl):
        shutil.copy2(library, other / library.name)
    # Replay Darwin's shared-cache trace on either CI host. The system pair
    # cannot supply either required library or hide another loaded copy.
    def trace(*paths):
        return "\n".join(f"dyld[42]: <UUID> {path}" for path in paths)

    cached = ("/usr/lib/libcrypto.46.dylib", "/usr/lib/libssl.48.dylib")
    selected = {crypto.resolve(strict=True), ssl}
    assert openssl_images(trace(crypto, ssl, *cached), "darwin") == selected
    assert openssl_images(trace(*cached), "darwin") == set()
    for system_image in cached:
        extra = other / Path(system_image).name
        extra.touch()
        assert openssl_images(trace(crypto, ssl, *cached, extra), "darwin") == selected | {extra.resolve()}

    env = dict(os.environ)
    env["DYLD_LIBRARY_PATH" if darwin else "LD_LIBRARY_PATH"] = str(other)
    command = [sys.executable, harness, inputs]
    # Despite identical copies earlier in the ambient search path the harness
    # must run all interoperability operations using the selected original pair.
    subprocess.run(command, env=env, check=True)

    # Reproduce stale discovery metadata. The executable and libssl are usable
    # but the selected crypto artifact has a different loader name. The loader
    # must satisfy its real dependency with a different, compatible image.
    prefix = root / "stale-prefix"
    (prefix / "bin").mkdir(parents=True)
    (prefix / "bin" / "openssl").symlink_to(cli)
    libraries = prefix / "lib"
    libraries.mkdir()
    # The versioned dependencies resolve successfully to compatible images, so
    # rejection specifically depends on observing their actual locations.
    (libraries / crypto.name).symlink_to(crypto)
    for name in {ssl.name, "libssl.dylib" if darwin else "libssl.so"}:
        (libraries / name).symlink_to(ssl)
    claimed = libraries / "other-crypto-image"
    shutil.copy2(crypto, claimed)
    cwd = root / "build" / "test"
    cwd.mkdir(parents=True)
    metadata = cwd / artifact
    metadata.parent.mkdir(parents=True)
    metadata.write_text(str(claimed))
    mismatch = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True)
    if mismatch.returncode == 0 or "OpenSSL CLI library provenance mismatch" not in mismatch.stderr:
        raise SystemExit(f"Expected rejection of the mismatched CLI image, got exit {mismatch.returncode}: {mismatch.stderr}")
print("Verified qualified CLI selection and rejection of a mismatched crypto image.")
