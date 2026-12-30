import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


executable = Path(sys.argv[1]).resolve()
for artifact in sys.argv[2:]:
    qualified = Path(os.fsdecode(Path(artifact).read_bytes()))
    with tempfile.TemporaryDirectory(prefix="framework-alternate-crypto-") as directory:
        # An exact copy supplies the same symbols, version and checksum from an
        # image outside the qualified canonical location.
        shutil.copy2(qualified, Path(directory) / qualified.name)
        env = dict(os.environ)
        loader_path = "DYLD_LIBRARY_PATH" if sys.platform == "darwin" else "LD_LIBRARY_PATH"
        other_paths = env.get(loader_path)
        env[loader_path] = directory if not other_paths else f"{directory}:{other_paths}"
        result = subprocess.run(
            [executable, "test", "token contract", "0"],
            cwd=directory, env=env, capture_output=True, text=True, timeout=10,
        )
        if result.returncode != 1 or "provider_unavailable" not in result.stdout + result.stderr:
            raise SystemExit(f"The same-version {qualified.name} substitution did not fail the startup gate.")
    print(f"Verified rejection of a same-version {qualified.name} image at an alternate path.")
