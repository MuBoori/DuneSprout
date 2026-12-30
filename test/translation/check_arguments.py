"""Type-check the public catalog API independently of the native fixture."""
from pathlib import Path
import subprocess
import sys
import tempfile


compiler = sys.argv[1]
interface = Path(sys.argv[2]).resolve()
source = """module T = Framework_core.Translation
let message = Option.get (T.message ~key:"notes.total" T.(Integer ("count", End)))
let render catalog locale = T.render catalog ~locale message (%s, ())
"""
with tempfile.TemporaryDirectory(prefix="framework-translation-types-") as directory:
    program = Path(directory) / "arguments.ml"

    def compile_argument(argument):
        program.write_text(source % argument)
        return subprocess.run([compiler, "-I", str(interface.parent), "-c", "arguments.ml"],
                              cwd=directory, capture_output=True, text=True, timeout=15)

    positive = compile_argument("3")
    assert positive.returncode == 0, positive.stderr
    negative = compile_argument('"three"')
    assert negative.returncode != 0
    assert ("arguments.ml" in negative.stderr and "type string" in negative.stderr
            and "int" in negative.stderr), negative.stderr

    source = """module T = Framework_core.Translation
let message = Option.get (T.cardinal ~key:"notes.total" ~count:"total" T.End)
let render catalog locale = T.render_cardinal catalog ~locale message ~count:%s ()
"""
    positive = compile_argument("3")
    assert positive.returncode == 0, positive.stderr
    negative = compile_argument("3.0")
    assert negative.returncode != 0
    assert ("arguments.ml" in negative.stderr and "type float" in negative.stderr
            and "int" in negative.stderr), negative.stderr

    source = """module T = Framework_core.Translation
let message = Option.get (T.message ~key:"notes.due" T.(Date ("due", End)))
let render catalog locale = T.render catalog ~locale message (%s, ())
"""
    positive = compile_argument("Option.get (T.date ~year:2024 ~month:2 ~day:29)")
    assert positive.returncode == 0, positive.stderr
    for invalid in ['"2024-02-29"', '(2024, 2, 29)', '0']:
        refused = compile_argument(invalid)
        assert refused.returncode != 0 and "T.date" in refused.stderr, refused.stderr
