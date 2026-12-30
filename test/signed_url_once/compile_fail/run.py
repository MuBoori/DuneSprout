"""Negative compilation and ordinary-code policy for the single-use owners."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

compiler, checker, *interfaces = sys.argv[1:]
checker = str(Path(checker).resolve())
here = Path(__file__).resolve().parent
includes = []
for interface in interfaces:
    includes.extend(["-I", str(Path(interface).resolve().parent)])


def compile_source(directory, name):
    shutil.copyfile(here / name, Path(directory) / name)
    return subprocess.run([compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74",
                           *includes, "-c", name], cwd=directory, capture_output=True, text=True, timeout=20)


def check(directory, name):
    artifact = str(Path(directory) / Path(name).with_suffix(".cmt"))
    # The reusable signed-URL facade is the reviewed root ordinary code names directly.
    return subprocess.run([checker, "--allow-root", "Framework_signed_url", artifact], capture_output=True, text=True, timeout=20)


with tempfile.TemporaryDirectory(prefix="fw-signed-once-compile-") as directory:
    # Privileged compile with the restricted library visible: still no constructor.
    forged = compile_source(directory, "forge_claim.ml")
    assert forged.returncode != 0, "forged claim compiled"
    # The fixture uses the implementation's real field names, qualified by the
    # restricted module; this diagnostic only arises because the interface keeps
    # the record abstract (an exposed record would compile).
    assert "Unbound record field Framework_signed_url_internal.claim_runtime" in forged.stderr, forged.stderr

    # Ordinary code type-checks against the owners but is rejected by policy.
    ordinary = compile_source(directory, "ordinary_store.ml")
    assert ordinary.returncode == 0, ordinary.stderr
    rejected = check(directory, "ordinary_store.ml")
    assert rejected.returncode != 0, "ordinary single-use owner access passed policy"
    assert "restricted-module" in rejected.stderr, rejected.stderr
    for symbol in ("Framework_signed_url_once.store", "Framework_signed_url_once.route_once",
                   "Framework_signed_url_once_internal.consume"):
        assert symbol in rejected.stderr, (symbol, rejected.stderr)

    # Positive control: the reusable public facade remains ordinary.
    public = compile_source(directory, "ordinary_public.ml")
    assert public.returncode == 0, public.stderr
    accepted = check(directory, "ordinary_public.ml")
    assert accepted.returncode == 0, accepted.stderr
print("Single-use claim forgery refused by the compiler; ordinary owner access refused by policy; public facade accepted.")
