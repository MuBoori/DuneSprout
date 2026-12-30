from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
includes = [flag for file in sys.argv[2:] for flag in ("-I", str(Path(file).resolve().parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"
    for code in ["let run = Queue_dispatch.run",
                 "module D = Queue_dispatch\nlet signals = D.with_signals"]:
        source.write_text(code)
        subprocess.run(["ocamlc", "-bin-annot", "-c", *includes, str(source)], check=True)
        result = subprocess.run([checker, str(source.with_suffix(".cmt"))], capture_output=True, text=True)
        assert result.returncode and "restricted-module" in result.stderr, code
print("Ordinary modules cannot run the dispatcher or install its signal handlers")
