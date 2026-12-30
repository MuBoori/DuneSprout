"""Ordinary code cannot name the custody checks: not unlinked, not exposed, not through an alias."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, core, custody, unix = [Path(arg).resolve() for arg in sys.argv[1:]]
VALUES = ["absolute", "trusted_directories", "private_directory", "operator_file", "executable_file", "opened",
          "read_operator_file", "sha256", "copy_verified"]
NAMED = [f"let exposed = Framework_custody.{value}" for value in VALUES] + [
    "module Files = Framework_custody\nlet exposed = Files.read_operator_file",
    "module Files = Framework_custody",
    "open Framework_custody\nlet exposed = absolute",
    "include Framework_custody",
    "let refused = function Framework_custody.Refused -> true | _ -> false",
]

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed):
        source.write_text(text + "\n")
        flag = "-I" if exposed else "-H"
        return subprocess.run(["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                               "-I", core.parent, flag, custody.parent, flag, unix.parent, "-c", source.name],
                              cwd=directory, capture_output=True, text=True)

    def check(*roots):
        return subprocess.run([checker, *roots, source.with_suffix(".cmt")], capture_output=True, text=True)

    # Positive control: the package's public facade stays usable.
    allowed = compile("let decode = Framework_core.Validation.string ~min_length:1 ~max_length:4", exposed=False)
    assert allowed.returncode == 0, allowed.stderr
    accepted = check()
    assert accepted.returncode == 0, accepted.stderr
    for text in NAMED:
        hidden = compile(text, exposed=False)
        assert hidden.returncode and "Unbound module Framework_custody" in hidden.stderr, (text, hidden.stderr)
        visible = compile(text, exposed=True)
        assert visible.returncode == 0, (text, visible.stderr)
        denied = check()
        assert denied.returncode and "restricted-module" in denied.stderr, (text, denied.stderr)
        assert "Framework_custody" in denied.stderr, (text, denied.stderr)
        approved = check("--allow-root", "Framework_custody")
        assert approved.returncode == 2 and approved.stderr.startswith("Usage:"), (text, approved.stderr)
print("Ordinary code cannot name the custody checks.")
