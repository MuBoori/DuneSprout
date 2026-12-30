"""Check the public recipient types and the reviewed issuance boundary."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, facade, owner = [Path(arg).resolve() for arg in sys.argv[1:]]
# The notifications facade is the reviewed root ordinary code names directly.
ROOTS = ["--allow-root", "Framework_notifications"]
with tempfile.TemporaryDirectory() as folder:
    source = Path(folder) / "ordinary.ml"

    def compile(text, exposed=False, diagnostic=None):
        source.write_text(text)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                "-I", facade.parent, "-I" if exposed else "-H", owner.parent, "-c", source.name]
        result = subprocess.run(args, cwd=folder, capture_output=True, text=True)
        if diagnostic:
            assert result.returncode and diagnostic in result.stderr, result.stderr
        else:
            assert result.returncode == 0, result.stderr

    compile("let lookup r id = Framework_notifications.get r id")
    subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], check=True)
    for source_text, diagnostic in [
        ("let fake : Framework_notifications.inbox = 1", "inbox"),
        ("let mark (r:Framework_notifications.inbox) = Framework_notifications.mark_read r", "marker"),
        ("let publish (r:Framework_notifications.marker) = Framework_notifications.publish r", "sender"),
        ("let owner = Notice_capability.with_sender", "Unbound module Notice_capability"),
        ("let pool = Framework_db.Postgres.with_pool", "Unbound module Framework_db"),
    ]:
        compile(source_text, diagnostic=diagnostic)
    compile("module M = Notice_capability\nlet mint = M.with_sender", exposed=True)
    result = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
    assert result.returncode and "restricted-module" in result.stderr, "Notification issuance visible to ordinary code"
print("Notification recipient, marker and sender authority checked using real compiler artifacts")
