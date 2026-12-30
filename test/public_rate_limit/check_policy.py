"""Check that even an explicitly linked ordinary module cannot acquire a limiter pool."""
from pathlib import Path
import subprocess
import sys
import tempfile

policy, interface = (Path(arg).resolve() for arg in sys.argv[1:])
with tempfile.TemporaryDirectory(prefix="fw-public-rate-policy-") as folder:
    source = Path(folder) / "ordinary.ml"
    source.write_text("module Limiter = Framework_rate_limit\nlet acquire = Limiter.with_postgres\n")
    subprocess.run(["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-I", interface.parent,
                    "-c", source.name], cwd=folder, check=True, timeout=10)
    refused = subprocess.run([policy, source.with_suffix(".cmt")], cwd=folder,
                             capture_output=True, text=True, timeout=10)
    assert refused.returncode == 1 and "restricted-module" in refused.stderr
