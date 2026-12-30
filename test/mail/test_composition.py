"""Independent MIME parser verifies only fixture data crosses composition."""
from email import policy
from email.parser import BytesParser
import subprocess
import sys

result = subprocess.run([sys.argv[1]], capture_output=True, timeout=5, check=True)
assert result.stderr == b""
wire = result.stdout
assert b"\n" not in wire.replace(b"\r\n", b"")
assert max(map(len, wire.split(b"\r\n"))) < 998
message = BytesParser(policy=policy.default).parsebytes(wire)
assert message.defects == []
assert message["Subject"] == " ".join(["Résumé λ"] * 12)
assert message["From"] == "sender@example.test"
assert message["To"] == "Owner@example.test, other@example.test"
assert message["Reply-To"] == "reply@example.test"
assert message["Date"].datetime.isoformat() == "2023-11-14T22:13:20+00:00"
assert "Bcc" not in message
assert message.get_content_type() == "multipart/mixed"
assert message.get_body(preferencelist=("plain",)).get_content() == "Ligne une\r\nLigne deux λ"
html = message.get_body(preferencelist=("html",)).get_content()
assert "&lt;safe &amp; λ&gt;" in html and "<safe" not in html and "<script" not in html
[attachment] = list(message.iter_attachments())
assert attachment.get_filename() == "evidence.bin"
assert attachment.get_content_type() == "application/octet-stream"
assert attachment.get_payload(decode=True) == b"binary\x00\xff"
print("Parsed bounded localized MIME, literal escaped HTML and an exact binary attachment.")
