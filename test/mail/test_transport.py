"""Verify direct executable argv, bounded diagnostics and no inherited credentials."""
from email import policy
from email.parser import BytesParser
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

driver, fixture = map(lambda arg: Path(arg).resolve(), sys.argv[1:3])
with tempfile.TemporaryDirectory(prefix="owned-mail-") as directory:
    root = Path(directory)
    baseline = {k: v for k, v in os.environ.items() if k != "FRAMEWORK_ENV"}
    baseline["FIXTURE_PRIVATE_ENV"] = "must-not-reach-child"

    def run(name, mode, expected, *options):
        case = root / (name + "-" + str(mode) + "-" + expected)
        case.mkdir()
        executable = case / name
        if name != "missing":
            shutil.copyfile(fixture, executable)
            executable.chmod(0o700)
        env = dict(baseline)
        if mode is not None:
            env["FRAMEWORK_ENV"] = mode
        # Only the stall case measures the transport's timeout. Allow a child
        # that completes delivery its full configured budget under host load.
        delivery_timeout = 1 if name == "stall" else 5
        attempt = subprocess.run([driver, executable, case, str(delivery_timeout), *options], env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, timeout=delivery_timeout + 5, check=True)
        assert attempt.stdout == expected.encode() + b"\n", attempt.stdout
        assert attempt.stderr == b""
        return case

    for mode in (None, "production", "other"):
        disabled = run("capture mail", mode, "disabled")
        assert sorted(p.name for p in disabled.iterdir()) == ["capture mail"]
    case = run("capture mail", "test", "accepted")
    message = BytesParser(policy=policy.default).parsebytes((case / "captured.eml").read_bytes())
    assert message["From"] == "sender@example.test" and message["To"] == "capture@example.test"
    assert message["Subject"] == "Fixture café"
    assert message.get_body().get_content() == "x" * 65000
    [attachment] = list(message.iter_attachments())
    assert attachment.get_payload(decode=True) == b"\0" * 130000

    run("refuse", "development", "unknown")
    run("missing", "test", "unavailable")
    run("delayed", "test", "accepted")
    run("exact", "test", "accepted")
    run("overflow", "test", "unknown")
    run("flood", "test", "unknown")
    for case in (run("stall", "test", "unknown"), run("stall", "test", "cancelled", "cancel")):
        child = int((case / "child.pid").read_text())
        try:
            os.kill(child, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("direct child still live after timeout or cancellation")
print("Fixed no-shell sendmail argv, closed scope, sanitized environment, exact MIME, bounded diagnostics and child reap verified.")
