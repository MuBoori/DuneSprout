"""Cross-check the wrapper signature and canonical context with the qualified CLI."""
import os
from pathlib import Path
import re
import subprocess
import sys

directory = Path(sys.argv[1])
libcrypto = Path(Path("../lib/crypto/crypto_artifact.path").read_text().strip())
cli = libcrypto.parent.parent / "bin" / "openssl"
env = dict(os.environ, OPENSSL_CONF=os.devnull)
if sys.platform == "darwin":
    loader_search = "DYLD_LIBRARY_PATH"
    env["DYLD_PRINT_LIBRARIES"] = "1"
    env.pop("DYLD_PRINT_TO_FILE", None)
    loaded_image = re.compile(r"^dyld\[\d+\]: (?:<[^>]+> )?(/.*)$")
    ssl_name = "libssl.dylib"
elif sys.platform.startswith("linux"):
    loader_search = "LD_LIBRARY_PATH"
    env["LD_DEBUG"] = "libs"
    env.pop("LD_DEBUG_OUTPUT", None)
    loaded_image = re.compile(r"^\s*\d+:\s+calling init: (/.+)$")
    ssl_name = "libssl.so"
else:
    raise SystemExit("Unsupported platform for OpenSSL CLI loader verification")

env[loader_search] = str(libcrypto.parent)
expected = {libcrypto.resolve(strict=True), (libcrypto.parent / ssl_name).resolve(strict=True)}


def run(*args):
    result = subprocess.run([cli, *args], env=env, cwd=directory, capture_output=True)
    images = set()
    for line in os.fsdecode(result.stderr).splitlines():
        match = loaded_image.fullmatch(line.strip())
        if match:
            image = Path(match.group(1))
            if image.name.startswith(("libcrypto.", "libssl.")):
                images.add(image.resolve(strict=True))
    if images != expected:
        raise SystemExit(f"OpenSSL CLI library provenance mismatch: expected {sorted(expected)}, loaded {sorted(images)}")
    result.check_returncode()


run("version")
# Public ACVP fixture seed, never a deployment credential.
run("genpkey", "-algorithm", "ML-DSA-65", "-pkeyopt", "hexseed:" + (directory / "seed").read_text(), "-out", "key.pem")
run("pkey", "-in", "key.pem", "-pubout", "-out", "pub.pem")
opts = ["-rawin", "-in", "message", "-pkeyopt", "context-string:framework/sign/v1/session"]
run("pkeyutl", "-verify", "-pubin", "-inkey", "pub.pem", "-sigfile", "wrapper.sig", *opts)
run("pkeyutl", "-sign", "-inkey", "key.pem", "-out", "cli.sig", *opts)

run("genpkey", "-algorithm", "ML-KEM-768", "-pkeyopt", "hexseed:" + (directory / "kem_seed").read_text(), "-out", "kem.pem")
run("pkey", "-in", "kem.pem", "-pubout", "-out", "kem-public.pem")
run("pkeyutl", "-decap", "-inkey", "kem.pem", "-in", "wrapper.ct", "-out", "decap.secret")
run("pkeyutl", "-encap", "-pubin", "-inkey", "kem-public.pem", "-out", "cli.ct", "-secret", "encap.secret")
