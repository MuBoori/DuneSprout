"""Reconcile both durable outcomes of a rollback reported as commit_unknown."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import AUTH, NOTES, cli, psql, require_owned_environment

require_owned_environment()
demo, historical = sys.argv[1:]
cli("migrate", executable=historical)
rollback = [demo, "migrate:rollback", "--expect-version", AUTH, "--json"]


def assert_unknown(code, stdout, stderr, operation="migrate:rollback"):
    result = json.loads(stdout)
    assert code == 4 and not stderr and result["ok"] is False
    assert result["operation"] == operation and result["error"]["code"] == "commit_unknown"


def applied():
    return [row["version"] for row in cli("migrate:status", executable=demo) if row["state"] == "applied"]


def account_tables_present():
    return psql("MIGRATION", "SELECT to_regclass('public.fw_accounts') IS NOT NULL") == "t"


for extra, error_code in ((["--expect-version", "bad"], "unknown_rollback_target"),
                          (["--expect-version", AUTH, "--step", "2"], "invalid_steps")):
    result = subprocess.run([demo, "migrate:rollback", *extra, "--json"], text=True, capture_output=True, timeout=15)
    assert result.returncode == 2 and json.loads(result.stdout)["error"]["code"] == error_code
preview = cli("migrate:rollback", "--expect-version", AUTH, "--step", "1", "--pretend", executable=demo)
assert [step["version"] for step in preview] == [AUTH]

# Model a deployment that records account table retirement in a transactional
# audit table. Its missing parent is checked at COMMIT, after the DDL and ledger
# delete. Keep this test-owned audit dependency independent of migration history.
psql("ADMIN", """
    CREATE TABLE public.audit_releases (id integer PRIMARY KEY);
    CREATE TABLE public.audit_changes (
      release integer REFERENCES public.audit_releases(id) DEFERRABLE INITIALLY DEFERRED);
    GRANT INSERT ON public.audit_changes TO framework_migrator;
    CREATE FUNCTION public.audit_account_retirement() RETURNS event_trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT FROM pg_catalog.pg_event_trigger_dropped_objects()
                   WHERE schema_name='public' AND object_type='table' AND object_name='fw_accounts') THEN
          INSERT INTO public.audit_changes VALUES (1);
        END IF;
      END $$;
    CREATE EVENT TRIGGER fixture_account_retirement ON sql_drop
      WHEN TAG IN ('DROP TABLE') EXECUTE FUNCTION public.audit_account_retirement();
""")
rejected = subprocess.run(rollback, text=True, capture_output=True, timeout=15)
assert_unknown(rejected.returncode, rejected.stdout, rejected.stderr)
assert applied() == [NOTES, AUTH] and account_tables_present()
assert psql("ADMIN", "SELECT count(*) FROM public.audit_changes") == "0"
assert cli("migrate:rollback", "--step", "1", "--pretend", executable=demo)[0]["version"] == AUTH

# Authorize a fresh rollback after independently reconciling and satisfying the audit constraint.
psql("ADMIN", "INSERT INTO public.audit_releases VALUES (1)")
def lose_confirmation(command, operation, commit_number, observed):
    with owned_gate(commit_number=commit_number) as gate:
        gate.armed.set()
        uri = "postgresql:///?" + urlencode(dict(host=str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent/"ack"),
                                                user="framework_migrator", dbname="framework_test"))
        child = subprocess.Popen(command, env=dict(os.environ, FRAMEWORK_MIGRATION_DATABASE_URL=uri),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            assert gate.confirmed.wait(6), "migration confirmation did not reach the owned gate"
            observed()
            gate.release.set()
            stdout, stderr = child.communicate(timeout=10)
            assert_unknown(child.returncode, stdout, stderr, operation)
        finally:
            gate.release.set()
            if child.poll() is None:
                child.kill()
            child.communicate(timeout=5)
    assert gate.selected == 1 and gate.commits_seen == commit_number and not gate.errors


def observed_down():
    assert not account_tables_present()
    assert psql("MIGRATION", "SELECT version FROM framework_internal.framework_migrations") == NOTES


lose_confirmation(rollback, "migrate:rollback", 1, observed_down)
assert psql("ADMIN", "SELECT count(*) FROM public.audit_changes") == "1"
assert applied() == [NOTES] and not account_tables_present()
assert cli("migrate:rollback", "--step", "1", "--pretend", executable=demo)[0]["version"] == NOTES
for extra in ([], ["--pretend"]):
    refused = subprocess.run(rollback + extra, text=True, capture_output=True, timeout=15)
    assert refused.returncode == 4 and json.loads(refused.stdout)["error"]["code"] == "rollback_target_changed"
assert applied() == [NOTES]
cli("migrate", executable=historical)
with ThreadPoolExecutor(max_workers=2) as workers:
    results = list(workers.map(lambda _: subprocess.run(rollback, text=True, capture_output=True, timeout=15), range(2)))
assert sorted(r.returncode for r in results) == [0, 4]
for r in results:
    reply = json.loads(r.stdout)
    if r.returncode == 0:
        assert [step["version"] for step in reply["data"]] == [AUTH]
    else:
        assert reply["error"]["code"] == "rollback_target_changed"
assert applied() == [NOTES]
print("Verified both uncertain rollback outcomes, stale-target refusal and two concurrent guarded rollback commands.")

# The same deployment records account table creation with a different release.
pin = ["--expect-version", AUTH, "--expect-checksum", preview[0]["checksum"]]
psql("ADMIN", """
    CREATE FUNCTION public.audit_account_creation() RETURNS event_trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT FROM pg_catalog.pg_event_trigger_ddl_commands()
                   WHERE object_type='table' AND object_identity='public.fw_accounts') THEN
          INSERT INTO public.audit_changes VALUES (2);
        END IF;
      END $$;
    CREATE EVENT TRIGGER fixture_account_creation ON ddl_command_end
      WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION public.audit_account_creation();
""")
up_preview = cli("migrate", *pin, "--pretend", executable=demo)
assert [step["version"] for step in up_preview] == [AUTH]
refused = subprocess.run([demo, "migrate", *pin, "--json"], text=True, capture_output=True, timeout=15)
assert refused.returncode == 4 and not refused.stderr
assert json.loads(refused.stdout)["error"]["code"] == "commit_unknown"
assert applied() == [NOTES] and not account_tables_present()
assert cli("migrate", *pin, "--pretend", executable=demo) == up_preview
assert psql("ADMIN", "SELECT count(*) FROM public.audit_changes WHERE release=2") == "0"
psql("ADMIN", "INSERT INTO public.audit_releases VALUES (2)")
def observed_up():
    assert account_tables_present()
    assert psql("MIGRATION", "SELECT version FROM framework_internal.framework_migrations ORDER BY position").splitlines() == [NOTES, AUTH]


# Hold the acknowledgement for the transaction that commits the selected DDL
# and its history row together.
lose_confirmation([demo, "migrate", *pin, "--json"], "migrate", 1, observed_up)
assert psql("ADMIN", "SELECT count(*) FROM public.audit_changes WHERE release=2") == "1"
assert applied() == [NOTES, AUTH] and account_tables_present()
refused = subprocess.run([demo, "migrate", *pin, "--json"], text=True, capture_output=True, timeout=15)
assert refused.returncode == 4 and json.loads(refused.stdout)["error"]["code"] == "apply_target_changed"
assert applied() == [NOTES, AUTH]
print("Verified both durable outcomes of an uncertain pinned apply; stale execution never advanced the next migration.")
