"""After-confirmation notifications run against an owned PostgreSQL primary."""
from pathlib import Path
import os
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
args = sys.argv[1:]
bytecode = args[:1] == ["--bytecode"]
fixture = (["ocamlrun"] if bytecode else []) + [str(Path(args[-1]).resolve())]
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])


def sql(statement):
    return subprocess.check_output([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                                    "-h", str(socket), "-U", "framework_admin", "-d", "framework_test"],
                                   text=True, input=statement, timeout=8).strip()


def env(host):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user="framework_app"))
    return dict(os.environ, FRAMEWORK_TEST_CONFIRM_URI=uri)


def call(*args):
    return subprocess.check_output([*fixture, *args], text=True, env=env(socket), timeout=15).strip()


sql("CREATE TABLE after_commit_fixture(id bigint UNIQUE DEFERRABLE INITIALLY DEFERRED); "
    "GRANT SELECT,INSERT ON after_commit_fixture TO framework_app")
assert call("qualify") == "qualified"
assert sql("SELECT string_agg(id::text,',' ORDER BY id) FROM after_commit_fixture") == "1,2,20,21,22"
# A duplicate fails during COMMIT. The server discards the losing transaction.
assert call("unknown", "1") == "unknown"
assert sql("SELECT count(*) FROM after_commit_fixture WHERE id=1") == "1"

# PostgreSQL committed the write. Suppress its acknowledgement and observe the
# business row independently before letting the caller report uncertainty.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([*fixture, "unknown", "91"], env=env(socket.parent / "ack"),
                          stdout=subprocess.PIPE, text=True) as writer:
        try:
            assert gate.confirmed.wait(timeout=5)
            assert sql("SELECT count(*) FROM after_commit_fixture WHERE id=91") == "1"
        finally:
            gate.release.set()
        out, _ = writer.communicate(timeout=8)
        assert writer.returncode == 0 and out.strip() == "unknown"
assert gate.selected == 1 and not gate.errors
print("Confirmed-only typed notifications, pool release, rollback, cancellation and real lost COMMIT verified")
