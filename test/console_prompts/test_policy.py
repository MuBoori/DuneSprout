"""Check typed prompt values and the separation between callers and terminal adapters."""
from pathlib import Path
import subprocess
import sys
import tempfile


checker, console, terminal, cmdliner, yojson = [Path(arg).resolve() for arg in sys.argv[1:]]
# The console facade is the reviewed root ordinary commands name directly.
ROOTS = ["--allow-root", "Framework_console"]
with tempfile.TemporaryDirectory(prefix="fw-prompts-policy-") as raw:
    cwd = Path(raw)
    source = cwd / "ordinary.ml"
    annotation = source.with_suffix(".cmt")

    def compile_case(body, *dependencies):
        source.write_text(body)
        flags = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for cmi in (console, cmdliner, yojson, *dependencies):
            flags += ["-I", str(cmi.parent)]
        return subprocess.run([*flags, "-c", source.name], cwd=cwd, capture_output=True, text=True,
                              timeout=15)

    def scan():
        return subprocess.run([checker, *ROOTS, annotation], cwd=cwd, capture_output=True, text=True, timeout=15)

    positive = compile_case("let select ctx label options = Framework_console.Prompt.select ctx label options")
    assert positive.returncode == 0, positive.stderr
    checked = scan()
    assert checked.returncode == 0, checked.stderr
    wrong_type = compile_case("let select ctx label (choices : string Framework_console.Prompt.choices) : "
                              "(bool, _) result = Framework_console.Prompt.select ctx label choices")
    assert wrong_type.returncode != 0 and "bool" in wrong_type.stderr
    external = "module T = Framework_console_terminal\nlet bind = T.attach"
    hidden = compile_case(external)
    assert hidden.returncode != 0 and "Unbound module Framework_console_terminal" in hidden.stderr
    for body in (external,
                 "module A = Framework_console.Prompt_adapter\nlet bind = A.attach",
                 "let _input = Stdlib.read_line"):
        built = compile_case(body, terminal)
        assert built.returncode == 0, built.stderr
        checked = scan()
        assert checked.returncode != 0 and "restricted-" in checked.stderr
