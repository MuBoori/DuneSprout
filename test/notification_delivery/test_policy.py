"""Compile ordinary attempts to access the reviewed notice worker boundary."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker = Path(sys.argv[1]).resolve()
includes = [flag for file in sys.argv[2:] for flag in ("-I", str(Path(file).resolve().parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"
    for text in ["let registrations = Notice_effects.registrations",
                 "module Alias = Notice_effects\nlet prune = Alias.resolve",
                 "module Internal = Notice_effects__Notice_evidence"]:
        source.write_text(text)
        subprocess.run(["ocamlc", "-bin-annot", "-c", *includes, str(source)], check=True)
        result = subprocess.run([checker, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert result.returncode and "restricted-module" in result.stderr, text
