"""Run each native allocator/signal fault in a clean test executable process."""
from pathlib import Path
import subprocess
import sys

executable = Path(sys.argv[1]).resolve()
for name in (
    "late-hooks", "openssl-context", "wrapper-context", "openssl-seed", "openssl-rng",
    "wrapper-secret", "rng-zero", "rng-negative", "rng-drain", "before-release", "before-acquire",
):
    subprocess.run([executable, name], check=True, timeout=15)
    print(f"PASS {name}", flush=True)
