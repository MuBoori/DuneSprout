"""Compile public mail and reject non-public roles in both compiler gates."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, facade, view, *restricted = [Path(arg).resolve() for arg in sys.argv[1:]]
# The mail facade is the reviewed root ordinary code names directly
# (Framework_view is a built-in approved facade).
ROOTS = ["--allow-root", "Framework_mail"]
public = '''
module M = Framework_mail
module V = Framework_view.View
let compose recipient =
  let mailbox = Option.get (M.mailbox recipient) in
  M.compose ~from:mailbox ~to_:[mailbox] ~date:(Option.get (M.date ~unix_seconds:1700000000L))
    ~subject:(Option.get (M.subject "Typed")) ~text:"public"
    ~html:(M.html ~title:"Typed" [V.p [V.text "<escaped>"]]) ()
let dispatch = M.send
'''

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed=False, diagnostic=None):
        source.write_text(text)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                "-I", facade.parent, "-I", view.parent]
        for path in restricted:
            args += ["-I" if exposed else "-H", path.parent]
        result = subprocess.run([*args, "-c", source.name], cwd=directory, capture_output=True, text=True)
        if diagnostic:
            assert result.returncode and diagnostic in result.stderr, result.stderr
        else:
            assert result.returncode == 0, result.stderr

    compile(public)
    subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], check=True)
    compile("let forged : Framework_mail.message = \"raw headers\"", diagnostic="message")
    for module, value in [("Mail_capability", "issue"), ("Mail_capability", "wire"),
                          ("Mail_testing", "with_capture"), ("Mail_testing", "expect_subject"),
                          ("Mail_testing", "expect_recipient"), ("Mail_testing", "expect_link_path"),
                          ("Mail_bootstrap", "with_sendmail")]:
        source_text = f"module Owner = {module}\nlet exposed = Owner.{value}"
        compile(source_text, diagnostic=f"Unbound module {module}")
        compile(public + "\n" + source_text, exposed=True)
        denied = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr and module in denied.stderr, denied.stderr
print("Public MIME composition is allowed. Hidden and compiler-policy gates reject all mail owners.")
