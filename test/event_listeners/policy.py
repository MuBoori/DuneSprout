"""Ordinary code cannot obtain event repository tables or inspect scoped database work."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
includes = [flag for file in sys.argv[2:] for flag in ("-I", str(Path(file).resolve().parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"
    for code in ["module D = Demo_event_tables.Delivery", "let observe = Demo_event_evidence.observe_effect",
                 "let register = Demo_report_effects.registrations",
                 "module R = Demo_report_effects\nlet retain = R.resolve",
                 "module E = Demo_report_effects__Delivery_evidence"]:
        source.write_text(code)
        subprocess.run(["ocamlc", "-bin-annot", "-c", *includes, str(source)], check=True)
        result = subprocess.run([checker, str(source.with_suffix(".cmt"))], text=True, capture_output=True)
        assert result.returncode and "restricted-module" in result.stderr, code
