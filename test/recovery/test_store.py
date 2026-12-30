"""Exercise the reset store with a separate login on owned PostgreSQL."""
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
grants = Path(sys.argv[2]).read_text()
migrated = subprocess.run([fixture, "migrate"], capture_output=True, text=True, timeout=25, check=True)
assert migrated.stdout == "Applied recovery fixture migration.\n" and not migrated.stderr
catalog.install_accounts()
catalog.psql("ADMIN", "CREATE ROLE framework_account_recovery LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_account_recovery")
catalog.psql("MIGRATION", grants)
assert catalog.psql("ADMIN", """SELECT
  has_column_privilege('framework_account','fw_accounts','verifier','UPDATE'),
  has_column_privilege('framework_account_recovery','fw_accounts','verifier','SELECT'),
  has_column_privilege('framework_account_recovery','fw_accounts','verifier','UPDATE'),
  has_column_privilege('framework_account_recovery','fw_accounts','email_key','UPDATE'),
  has_table_privilege('framework_account','fw_recovery_tokens','SELECT')""") == "f|f|t|f|f"
uri = "postgresql:///?" + urlencode(dict(
    host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_account_recovery"))
env = dict(os.environ, FRAMEWORK_TEST_RECOVERY_URI=uri, OCAMLRUNPARAM="b")
parent = str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack")
env["FRAMEWORK_TEST_RECOVERY_ACK_URI"] = "postgresql:///?" + urlencode(
    dict(host=parent, dbname="framework_test", user="framework_account_recovery"))
def confirm_without_ack(run, observe):
    # The gate's accept timer starts only after the fixture hashes passwords
    # and declares it will open the proxy connection.
    with owned_gate() as gate:
        gate.armed.set()
        run.stdin.write("\n")
        run.stdin.flush()
        try:
            assert gate.confirmed.wait(timeout=6), "missing owned COMMIT witness"
            observe()
        finally:
            gate.release.set()
    assert gate.selected == 1 and not gate.errors


def observed_redemption():
    assert catalog.psql("MIGRATION", "SELECT generation,credential_revision FROM fw_accounts") == "3|3"
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_recovery_tokens") == "0"


def observed_claim():
    assert catalog.psql("MIGRATION", "SELECT count(*),min(mail_attempts),bool_and(mail_ciphertext IS NULL)"
        " FROM fw_recovery_tokens") == "1|1|t"


with subprocess.Popen([fixture, "exercise"], env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1) as run:
    try:
        assert select.select([run.stdout], [], [], 20)[0], "missing expiration barrier"
        marker = run.stdout.readline()
        if marker != "EXPIRY_READY\n":
            _, failure = run.communicate(timeout=5)
            raise AssertionError(f"recovery process stopped before expiration\n{failure}")
        assert catalog.psql("MIGRATION", "SELECT generation,credential_revision FROM fw_accounts") == "2|2"
        assert catalog.psql("MIGRATION", "SELECT count(*),min(length(reset_digest)) FROM fw_recovery_tokens") == "1|43"
        catalog.psql("MIGRATION", "UPDATE fw_recovery_tokens SET issued_ms=issued_ms-901000, expires_ms=expires_ms-901000")
        run.stdin.write("\n")
        run.stdin.flush()
        assert run.stdout.readline() == "Concurrent single use, rollback, replacement, and expiry verified.\n"
        assert run.stdout.readline() == "COMMIT_READY\n"
        confirm_without_ack(run, observed_redemption)
        out, err = run.communicate(timeout=10)
        assert run.returncode == 0 and not err, "owned recovery fixture failed after expiration"
        assert out == "Lost redemption acknowledgement remained unknown.\n"
    finally:
        if run.poll() is None:
            run.kill()
            run.wait(timeout=5)
assert catalog.psql("MIGRATION", "SELECT generation,credential_revision FROM fw_accounts") == "3|3"
with subprocess.Popen([fixture, "delivery"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True, bufsize=1) as run:
    try:
        assert select.select([run.stdout], [], [], 20)[0], "missing encrypted outbox barrier"
        assert run.stdout.readline() == "SEALED_READY\n"
        assert catalog.psql("MIGRATION", "SELECT count(*),min(mail_attempts),"
            "bool_and(length(mail_ciphertext)>43 AND mail_ciphertext <> reset_digest) "
            "FROM fw_recovery_tokens") == "1|0|t"
        run.stdin.write("\n")
        run.stdin.flush()
        assert run.stdout.readline() == "TAMPER_READY\n"
        catalog.psql("MIGRATION", "UPDATE fw_recovery_tokens SET mail_ciphertext="
            "left(mail_ciphertext,20)||CASE WHEN substr(mail_ciphertext,21,1)='A' THEN 'B' ELSE 'A' END||substr(mail_ciphertext,22)")
        out, err = run.communicate("\n", timeout=10)
        assert run.returncode == 0 and not err, "owned encrypted delivery fixture failed"
        assert out == "Encrypted outbox retry, capture, redemption and tamper rejection verified.\n"
    finally:
        if run.poll() is None:
            run.kill()
            run.wait(timeout=5)
assert catalog.psql("MIGRATION", "SELECT generation,credential_revision FROM fw_accounts") == "4|4"
with subprocess.Popen([fixture, "claim-unknown"], env=env, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1) as run:
    try:
        assert select.select([run.stdout], [], [], 20)[0], "missing encrypted claim barrier"
        assert run.stdout.readline() == "CLAIM_READY\n"
        confirm_without_ack(run, observed_claim)
        out, err = run.communicate(timeout=10)
        assert run.returncode == 0 and not err, "owned encrypted claim fixture failed"
        assert out == "Lost outbox claim acknowledgement did not release mail.\n"
    finally:
        if run.poll() is None:
            run.kill()
            run.wait(timeout=5)
print("Recovery role, purpose-bound token storage, atomic replacement, single-use races and expiry passed.")
print("Committed encrypted outbox lifecycle and scoped MIME delivery passed.")
