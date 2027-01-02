"""Compile the same owner operations with valid and invalid caller types."""
from pathlib import Path
import subprocess
import sys
import tempfile


compiler, guide, *artifacts = sys.argv[1:]
directories = []
for artifact in artifacts:
    path = Path(artifact).resolve()
    if not path.is_file():
        raise SystemExit("missing owner contract interface")
    if path.parent not in directories:
        directories.append(path.parent)
flags = [compiler, "-color", "never", "-w", "+8+74", "-warn-error", "+8+74"]
for directory in directories:
    flags.extend(["-I", str(directory)])

section = Path(guide).read_text().split("## Larger protected forms\n", 1)[1].split("\n## ", 1)[0]
example = section.split("```ocaml\n", 1)[1].split("\n```", 1)[0]
header = example + """
module G = Account_service.Recipient
module Input = Account_service.Input
let declared : (string * string option) Input.protected_form option = form
let read ~pool (grant : G.read G.grant) = Owner_notes.list ~pool grant
let create ~pool (grant : G.change G.grant) body = Owner_notes.create ~pool grant body
let update ~pool (grant : G.change G.grant) key body = Owner_notes.update ~pool grant key body
let remove ~pool (grant : G.change G.grant) key = Owner_notes.remove ~pool grant key
"""

# Keep each rejection paired with the working call above. A missing dependency
# or an unrelated diagnostic must never count as a successful rejection.
cases = [
    ("raw_owner", "let f ~pool = Owner_notes.list ~pool 1L", "grant"),
    ("read_create", "let f ~pool (g : G.read G.grant) body = Owner_notes.create ~pool g body", "change"),
    ("read_update", "let f ~pool (g : G.read G.grant) k b = Owner_notes.update ~pool g k b", "change"),
    ("read_remove", "let f ~pool (g : G.read G.grant) k = Owner_notes.remove ~pool g k", "change"),
    ("raw_body", 'let f ~pool g = Owner_notes.create ~pool g "raw"', "Owner_notes.body"),
    ("raw_key", "let f ~pool g = Owner_notes.remove ~pool g (1L, 2L)", "Owner_notes.key"),
    ("raw_limits", 'let f schema = Input.declared_form ["body", 160] schema', "Extended.t"),
    ("unbound_schema", "let f (s : string Framework_core.Validation.t) : string Input.protected_form = s",
     "protected_form"),
]
with tempfile.TemporaryDirectory(prefix="owner-types-") as work:
    def compile_case(label, program):
        Path(work, label + ".ml").write_text(program)
        return subprocess.run([*flags, "-c", label + ".ml"], cwd=work, timeout=20,
                              capture_output=True, text=True)

    control = compile_case("allowed", header)
    if control.returncode:
        raise SystemExit("Owner contract positive controls failed: " + control.stderr)
    for label, expression, diagnostic in cases:
        result = compile_case(label, header + expression + "\n")
        if not result.returncode or diagnostic not in result.stderr.partition("Error:")[2]:
            raise SystemExit(f"Expected owner type rejection for {label}: {result.stderr}")
print(f"Verified owner contract controls and {len(cases)} compilation rejections.")
