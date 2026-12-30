"""Compile both the ordinary author and the explicitly linked bootstrap boundary."""
from pathlib import Path
import subprocess
import sys
import tempfile


checker, facade, owner, cmdliner, yojson, eio = [Path(arg).resolve() for arg in sys.argv[1:]]
# The console facade is the reviewed root ordinary commands name directly.
ROOTS = ["--allow-root", "Framework_console"]
with tempfile.TemporaryDirectory(prefix="fw-console-policy-") as tmp:
    cwd = Path(tmp)
    source = cwd / "ordinary.ml"
    annotation = source.with_suffix(".cmt")

    def compile_source(body, *paths):
        source.write_text(body)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for path in (cmdliner, yojson, eio, *paths):
            args += ["-I", str(path.parent)]
        return subprocess.run([*args, "-c", source.name], cwd=cwd, capture_output=True, text=True,
                              timeout=15)

    assert compile_source("let bound = Framework_console.input_limit 32", facade).returncode == 0
    positive = subprocess.run([checker, *ROOTS, annotation], cwd=cwd, capture_output=True, text=True, timeout=15)
    assert positive.returncode == 0, positive.stderr
    body = "module Owner = Framework_console_eio\nlet _grace = Owner.grace"
    missing = compile_source(body, facade)
    assert missing.returncode != 0 and "Unbound module Framework_console_eio" in missing.stderr
    assert compile_source(body, facade, owner).returncode == 0
    restricted = subprocess.run([checker, *ROOTS, annotation], capture_output=True, text=True, timeout=15)
    assert restricted.returncode != 0 and "restricted-module" in restricted.stderr
