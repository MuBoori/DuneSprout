"""Withhold the owned provisioning COMMIT acknowledgement and observe fresh state."""
from pathlib import Path
import os
import secrets
import subprocess
import sys
from urllib.parse import urlencode

from account_commit_gate import owned_gate
import test_account_catalog as catalog

catalog.require_owned_environment()
mode, executable, source = sys.argv[1:4]
executable = Path(executable).resolve()
if mode == "generated":
    migration = [executable, "migrate", "--json"]
    provision = [executable, "account:setup"]
    subprocess.run(migration, capture_output=True, check=True, timeout=25)
    catalog.psql("MIGRATION", Path(source).read_text())
elif mode == "fixture":
    catalog.CLI = str(Path(source).resolve())
    catalog.cli("migrate")
    catalog.install_accounts()
    provision = [executable]
else:
    raise AssertionError("expected an owned provisioning entry point")

email = "unconfirmed-setup@example.test"
password = secrets.token_urlsafe(32).encode()
setup = os.environ["FRAMEWORK_TEST_SETUP_URI"]
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
proxy = "postgresql:///?" + urlencode(
    dict(host=str(socket.parent / "ack"), dbname="framework_test", user="framework_account_setup"))
diagnostic = (b"Account setup outcome unknown. Use a fresh authorized connection to inspect current account "
              b"state before deciding whether to provision again.\n")


def invoke(target, *, address=email, supplied=password):
    return subprocess.run([*provision,address], input=supplied, capture_output=True, timeout=18,
                          env=dict(os.environ, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=target))


def sequence():
    return catalog.psql("MIGRATION", "SELECT last_value,is_called FROM fw_accounts_id_seq")


def state():
    return catalog.psql("MIGRATION", """
        SELECT count(*),count(*) FILTER (WHERE active AND generation=1 AND credential_revision=1)
        FROM public.fw_accounts WHERE email_key='unconfirmed-setup@example.test'
    """)


assert state() == "0|0" and sequence() == "1|f"
with owned_gate() as gate:
    gate.armed.set()
    child = subprocess.Popen([*provision, email], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=dict(os.environ, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=proxy))
    try:
        child.stdin.write(password)
        child.stdin.close()
        child.stdin = None
        try:
            assert gate.confirmed.wait(timeout=10) and child.poll() is None, "expected the real provisioning COMMIT"
            assert state() == "1|1" and sequence() == "1|t", "fresh inspection must see one committed insertion"
        finally:
            gate.release.set()
        stdout, stderr = child.communicate(timeout=12)
        assert not stdout and password not in stderr and email.encode() not in stderr
        assert (child.returncode, stderr) == (4, diagnostic), "missing fixed provisioning uncertainty outcome"
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=5)
assert gate.selected == 1 and not gate.errors and state() == "1|1" and sequence() == "1|t"

# A separate explicit caller decision still gets the existing duplicate outcome.
duplicate = invoke(setup, supplied=secrets.token_urlsafe(32).encode())
assert (duplicate.returncode, duplicate.stdout, duplicate.stderr) == (4, b"", b"Account already exists\n")
assert state() == "1|1" and sequence() == "2|t"
separate = invoke(setup, address="confirmed-setup@example.test")
assert (separate.returncode, separate.stdout, separate.stderr) == (0, b"Provisioned account\n", b"")
print("Provisioning lost one real COMMIT acknowledgement, emitted a fixed diagnostic and left one durable account.")

# A deferred integrity check lets the insert return its new ID, then refuses
# COMMIT. The operator has to inspect the database for this outcome as well.
catalog.psql("MIGRATION", """
    CREATE TABLE fixture_permitted_account (id bigint PRIMARY KEY);
    INSERT INTO fixture_permitted_account SELECT id FROM fw_accounts;
    ALTER TABLE fw_accounts ADD CONSTRAINT fixture_permitted_account_fk
      FOREIGN KEY (id) REFERENCES fixture_permitted_account(id) DEFERRABLE INITIALLY DEFERRED;
""")
assert sequence() == "3|t"
refused = invoke(setup, address="uncommitted-setup@example.test")
assert (refused.returncode, refused.stdout, refused.stderr) == (4, b"", diagnostic)
assert catalog.psql("MIGRATION", """
    SELECT count(*), count(*) FILTER (WHERE email_key='uncommitted-setup@example.test')
    FROM fw_accounts
""") == "2|0"
assert sequence() == "4|t", "the refused commit must not rerun the insert"
print("A refused provisioning COMMIT produced the same diagnostic, no new account and one attempted insertion.")
