"""Verify the published MIME parts using an independent parser."""
from email import policy
from email.parser import BytesParser
import subprocess
import sys

for mode, subject, greeting in [
    ("exact", "Bilan 7", "Salut"),
    ("parent", "Rapport 7", "Bonjour"),
    ("common-fallback", "Report 7", "Hello"),
    ("unsupported", "Report 7", "Hello"),
]:
    result = subprocess.run([sys.argv[1], mode], capture_output=True, timeout=5, check=True)
    assert not result.stderr
    message = BytesParser(policy=policy.default).parsebytes(result.stdout)
    assert not message.defects and "Bcc" not in message
    assert message["Subject"] == subject
    assert message.get_content_type() == "multipart/alternative"
    plain = message.get_body(preferencelist=("plain",)).get_content()
    html = message.get_body(preferencelist=("html",)).get_content()
    assert plain == f"{greeting} <private & λ>."
    assert f"<title>{subject}</title>" in html
    assert f"<p>{greeting} &lt;private &amp; λ&gt;.</p>" in html
    assert "<private" not in html
print("Localized subject, plain and escaped HTML MIME use the same selected translation.")
