"""Check active-account enrollment, expiration and separate role on owned PostgreSQL."""
import os
from pathlib import Path
import select
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog
from account_commit_gate import owned_gate

catalog.require_owned_environment()
fixture = Path(sys.argv[1]).resolve()
applied = subprocess.run([fixture, "migrate"], capture_output=True, text=True, timeout=25, check=True)
assert applied.stdout == "Applied registration fixture migration.\n" and not applied.stderr
catalog.psql("ADMIN", "CREATE ROLE framework_account_registration LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_account_registration")
catalog.psql("MIGRATION", Path(sys.argv[2]).read_text())
assert catalog.psql("ADMIN", """SELECT
    has_column_privilege('framework_account_registration','fw_accounts','verifier','INSERT'),
    has_column_privilege('framework_account_registration','fw_accounts','verifier','SELECT'),
    has_column_privilege('framework_account_registration','fw_accounts','verifier','UPDATE'),
    has_table_privilege('framework_account_registration','fw_accounts','DELETE'),
    has_table_privilege('framework_account','fw_registration_pending','SELECT')""") == "t|f|f|f|f"
env = dict(os.environ, OCAMLRUNPARAM="b", FRAMEWORK_TEST_REGISTRATION_URI="postgresql:///?" + urlencode(
    dict(host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_account_registration")))
env["FRAMEWORK_TEST_REGISTRATION_ACK_URI"] = "postgresql:///?" + urlencode(
    dict(host=str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"), dbname="framework_test",
         user="framework_account_registration"))
def fixture_diagnostic(stage, process, stdout_chars, stderr_chars):
    return (f"owned registration fixture failed at {stage}: exit={process.returncode}, "
            f"stdout_chars={stdout_chars}, stderr_chars={stderr_chars}")


with subprocess.Popen([fixture, "exercise"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as run:
    try:
        assert select.select([run.stdout], [], [], 20)[0], "missing registration expiry barrier"
        first_line = run.stdout.readline()
        if first_line != "EXPIRE_READY\n":
            out, err = run.communicate(timeout=5)
            raise AssertionError(fixture_diagnostic("expiry barrier", run, len(first_line) + len(out), len(err)))
        assert catalog.psql("MIGRATION", "SELECT count(*),min(generation),bool_and(active) FROM fw_accounts") == "1|1|t"
        assert catalog.psql("MIGRATION", """SELECT count(*) FROM fw_verified_emails v
            JOIN fw_accounts a ON a.id=v.account_id WHERE a.email_key=v.email_key""") == "1"
        assert catalog.psql("MIGRATION", "SELECT count(*),min(length(verification_digest)),"
            "bool_and(length(mail_ciphertext)>43) FROM fw_registration_pending") == "1|43|t"
        catalog.psql("MIGRATION", "UPDATE fw_registration_pending "
            "SET issued_ms=issued_ms-901000, expires_ms=expires_ms-901000")
        run.stdin.write("\n")
        run.stdin.flush()
        assert run.stdout.readline() == "Concurrent registration and single-use verification passed.\n"
        assert run.stdout.readline() == "COMMIT_READY\n"
        with owned_gate() as gate:
            gate.armed.set()
            run.stdin.write("\n")
            run.stdin.flush()
            try:
                assert gate.confirmed.wait(timeout=6), "missing committed registration witness"
                assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_verified_emails") == "2"
                assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_registration_pending") == "0"
            finally:
                gate.release.set()
        assert gate.selected == 1 and not gate.errors
        out, err = run.communicate(timeout=12)
        assert (run.returncode == 0 and not err and
                out == "Unknown acknowledgement did not produce a second enrollment.\n"), (
            fixture_diagnostic("commit acknowledgement loss", run, len(out), len(err)))
    finally:
        if run.poll() is None:
            run.kill()
            run.wait(timeout=5)
assert catalog.psql("MIGRATION", "SELECT physical FROM fw_registration_gate") == "0"
assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_accounts") == "2"
print("Compiled registration schema, dedicated login, duplicate isolation, expiry and verified activation passed.")
