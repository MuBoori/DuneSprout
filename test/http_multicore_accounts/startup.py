"""Exercise the linked demo argument parser and reject unsupported starts before effects."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_wire as wire


def check(cli, observed):
    base = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_")}
    help_output = subprocess.check_output([cli, "serve", "--help=plain"], env=base)
    assert b"--http-domains" in help_output, "demo is missing its serving-domain option"
    with tempfile.TemporaryDirectory() as private:
        events = Path(private) / "events"
        events.touch()
        for count, notice, expected in [(0, False, b"Invalid limits"), (5, False, b"Invalid limits"),
                                        (2, True, b"Invalid account configuration")]:
            env = dict(base, FRAMEWORK_ENV="test", FRAMEWORK_TEST_START_EVENTS=str(events))
            if notice:
                env["FRAMEWORK_NOTICE_DATABASE_URL"] = "unused"
            result = subprocess.run([observed, "serve", "--accounts", "--port=0",
                                     f"--http-domains={count}"], env=env, capture_output=True, timeout=5)
            assert (result.returncode, result.stdout, result.stderr) == (2, b"", expected + b"\n")
            assert events.read_bytes() == b"", "invalid start entered an account or listener boundary"
        for role in ("framework_account_recent", "framework_account_rehash"):
            events.write_bytes(b"")
            uri = "postgresql:///?" + urlencode({"host": str(Path(private).resolve()),
                                                 "user": role, "dbname": "unused"})
            env = dict(base, FRAMEWORK_ENV="test", FRAMEWORK_TEST_START_EVENTS=str(events),
                       FRAMEWORK_ACCOUNTS_DATABASE_URL=uri)
            wire.refused(["--accounts", "--http-domains=2"], env, 2, "Invalid account configuration", observed)
            assert events.read_text().splitlines() == ["config.read"], "reserved login reached a worker or resource"
    for count in (1, 2, 3, 4):
        with wire.server("--port=0", f"--http-domains={count}", env=dict(base, FRAMEWORK_ENV="test"), exe=cli) as port:
            assert wire.request(port, "GET", "/health")[0] == 200
    print("PASS demo CLI, all four serving counts, three pre-effect refusals and both reserved primary logins")


if __name__ == "__main__":
    check(*(str(Path(arg).resolve()) for arg in sys.argv[1:]))
