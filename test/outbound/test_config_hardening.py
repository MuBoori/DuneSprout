"""The helper never loads an OpenSSL configuration (outbound-01 E6, review M-5; E7, re-review m-5).

`config_hardening.exe` is the shipped `client.c` with its `main` renamed. Under a
hostile `OPENSSL_CONF` (diagnostics on, plus an activated provider whose module
does not exist), the helper's own initialisation must succeed, its material()
must parse and verify a real ML-DSA-65 root and CRL (in its private library
context), and the default library context must still work: a real
parse-and-verify of the same CRL there succeeds. The control run loads the same
file first and must break the default context, both for `SSL_CTX_new` and for
that CRL check, so neither assertion is vacuous: removing
OPENSSL_INIT_NO_LOAD_CONFIG fails this test."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from build_c import resolve_prefix  # noqa: E402
import fixture  # noqa: E402

exe = Path(sys.argv[1]).resolve()
openssl = resolve_prefix(sys.argv[2] if len(sys.argv) > 2 else "")
HOSTILE = """config_diagnostics = 1
openssl_conf = init
[init]
providers = prov
[prov]
hostile = hostile_sect
[hostile_sect]
module = /nonexistent/framework-hostile-provider.so
activate = 1
"""

pki = fixture.Pki(openssl)
try:
    root = pki.root("root")
    crl = pki.crl("root", akid=True)
    with tempfile.TemporaryDirectory(prefix="fw-outbound-conf-") as directory:
        conf = Path(directory) / "hostile.cnf"
        conf.write_text(HOSTILE)
        env = {"PATH": os.defpath, "LC_ALL": "C"}
        results = {}
        for mode in ("helper", "control"):
            out = subprocess.run([exe, mode, conf, root, crl], capture_output=True, text=True, timeout=20, env=env)
            assert out.returncode == 0, (mode, out.returncode, out.stdout, out.stderr)
            results[mode] = out.stdout
finally:
    pki.close()
assert results["helper"] == "library=1 context=1 material=ok default_ctx=1 default_crl=1\n", results
# The control run breaks the default context; the helper's private context is unaffected.
assert results["control"] == "library=1 context=1 material=ok default_ctx=0 default_crl=0\n", results
print("hostile OPENSSL_CONF is never loaded")
# E9: a helper that cannot list its open descriptors cannot know that nothing
# was inherited, so every mode refuses before it does anything else.
for args in (["--self-check"], ["--check-material"],
             ["127.0.0.1", "443", fixture.HOST, "http/1.1", "500", "500", "1000", "1024", "1024"]):
    out = subprocess.run([exe, "no-descriptor-list", *args], input=b"", capture_output=True, timeout=20,
                         env=fixture.CLEAN_ENV)
    assert (out.returncode, out.stdout, out.stderr) == (1, b"REFUSED helper_failed\n", b""), (args[0], out)
print("a helper that cannot list its descriptors refuses to run")
