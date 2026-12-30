"""Check typed ordinary code against the privileged worker interface and actual CMIs."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
includes = [flag for path in sys.argv[2:] for flag in ("-I", str(Path(path).resolve().parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"
    for usage in ["let claim = Queue_worker.claim_one", "module Worker = Queue_worker\nlet settle = Worker.settle",
                  "module Repo = Queue_worker__Worker_repository", "let record = Demo_work_effect.prepare",
                  "let worker = Demo_work_registry.worker"]:
        source.write_text(usage)
        subprocess.run(["ocamlc", "-bin-annot", "-c", *includes, str(source)], check=True)
        result = subprocess.run([checker, str(source.with_suffix(".cmt"))], capture_output=True, text=True)
        assert result.returncode and "restricted-module" in result.stderr, usage
    for source_text in ["let lease : Queue_worker.lease = ()",
                        "let receipt : int Queue_bootstrap.context = ()"]:
        source.write_text(source_text)
        result = subprocess.run(["ocamlc", "-c", *includes, str(source)], capture_output=True, text=True)
        assert result.returncode and "type" in result.stderr
print("Worker, receipt authority and opaque lease checks passed")
