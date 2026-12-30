"""Check that adding the optional test dependency cannot grant ordinary code I/O."""
from pathlib import Path
import subprocess
import sys
import tempfile


checker, core, http, console, wire, log, eio, yojson = [Path(arg).resolve() for arg in sys.argv[1:]]
with tempfile.TemporaryDirectory(prefix="fw-testing-policy-") as directory:
    cwd = Path(directory)
    ordinary = cwd / "ordinary.ml"

    def compile_case(source, *visible):
        ordinary.write_text(source)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for cmi in (core, eio, yojson, *visible):
            args += ["-I", str(cmi.parent)]
        return subprocess.run([*args, "-c", ordinary.name], cwd=cwd, capture_output=True, text=True,
                              timeout=12)

    for module, member in (("Framework_test_http", "get"),
                           ("Framework_test_console", "run"),
                           ("Framework_test_wire", "canonical_nat"),
                           ("Framework_test_log", "with_capture")):
        body = f"module Test = {module}\nlet hidden = Test.{member}"
        hidden = compile_case(body)
        assert hidden.returncode != 0 and f"Unbound module {module}" in hidden.stderr
        explicit = compile_case(body, http, console, wire, log)
        assert explicit.returncode == 0, explicit.stderr
        checked = subprocess.run([checker, ordinary.with_suffix(".cmt")], cwd=cwd,
                                 capture_output=True, text=True, timeout=12)
        assert checked.returncode != 0 and "restricted-module" in checked.stderr, module
