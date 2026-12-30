"""Link the operator helper against the explicitly provisioned static TLS archives."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys

value = os.environ.get("FRAMEWORK_OPENSSL_PREFIX")
prefix = Path(value) if value else Path(os.environ["DUNE_SOURCEROOT"]) / ".postgres" / "openssl"
if not prefix.is_absolute():
    raise SystemExit("Configure an absolute qualified FRAMEWORK_OPENSSL_PREFIX")
base = next((prefix / lib for lib in ("lib", "lib64") if (prefix/lib/"libssl.a").is_file()), None)
if not base:
    raise SystemExit("Missing qualified static TLS archives")
relay = sys.argv[1:2] == ["--wal-relay"]
compiler = sys.argv[2:] if relay else sys.argv[1:]
args = [*compiler, "-std=c11", "-Wall", "-Wextra", "-Werror", "-DFWPQ_OPERATOR", "-I"+str(prefix/"include"),
        "profile.c", "mutual.c", "generation.c"]
libs = [base/"libssl.a", base/"libcrypto.a"]
if sys.platform.startswith("linux"):
    libs.extend(["-ldl", "-pthread"])

if relay:
    definitions = ["-DFWPQ_WAL_INSTALLED", "-DFWPQ_WAL_BOUND_BUNDLE",
                   "-DFWPQ_WAL_SUPERVISED", "-DFWPQ_WAL_STREAM"]
    target = Path("framework-pq-physical-relay")
    subprocess.run([*args, *definitions, "wal_relay.c", *libs, "-o", target], check=True)
    digest = hashlib.sha256(target.read_bytes()).hexdigest()
    Path("wal_relay_digest.ml").write_text('let sha256 = "' + digest + '"\n')
    raise SystemExit(0)

target = Path("framework-pq-transport-helper")
for source, executable in [("driver_helper.c", target), ("pack_generation.c", "framework-pq-pack-generation")]:
    subprocess.run([*args, source, *libs, "-o", executable], check=True)
digest = hashlib.sha256(target.read_bytes()).hexdigest()
Path("helper_digest.ml").write_text('let helper_sha256 = "' + digest + '"\n')
