"""Compare the buffered listener's parser with the checkout's streaming parser."""
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
BASELINE = "f58ade187e9d3ec8620e6a7d8912b7ad5192d414"
SOURCE = "lib/core/multipart.ml"

with tempfile.TemporaryDirectory(prefix="framework-multipart-benchmark-") as scratch:
    work = Path(scratch)
    baseline = subprocess.check_output(["git", "show", f"{BASELINE}:{SOURCE}"], cwd=ROOT)
    (work / "baseline.ml").write_bytes(baseline)
    shutil.copyfile(ROOT / SOURCE, work / "streaming.ml")
    shutil.copyfile(HERE / "compare.ml", work / "compare.ml")
    subprocess.run(["ocamlopt", "baseline.ml", "streaming.ml", "compare.ml", "-o", "compare"],
                   cwd=work, check=True)
    subprocess.run([work / "compare"], cwd=work, check=True)
