"""Qualify concurrent DDL and fresh reconciliation on an owned durable database."""
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from discovery_schema import DiscoverySchema
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture, demo, schema = map(lambda path: Path(path).resolve(), sys.argv[1:])
contract = DiscoverySchema(json.loads(schema.read_text()))



def run(*args, code=0, settings=None):
    result = subprocess.run([fixture, *args], capture_output=True, text=True, timeout=25,
                            env=dict(os.environ, **(settings or {})))
    assert result.returncode == code, (result.stdout, result.stderr)
    return result.stdout.strip().split()


def command(*args, code=0, settings=None):
    result = subprocess.run([demo, *args, "--json"], capture_output=True, text=True, timeout=25,
                            env=dict(os.environ, **(settings or {})))
    assert result.returncode == code, (result.stdout, result.stderr)
    payload = json.loads(result.stdout)
    if args[0].startswith("migrate:index"):
        assert contract.accepts(payload), payload
    return payload


def gate_settings():
    host = str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack")
    uri = "postgresql:///?" + urlencode(dict(host=host, user="framework_migrator", dbname="framework_test"))
    return dict(FRAMEWORK_TEST_MIGRATION_URI=uri)


def index_oid():
    return psql("MIGRATION", """SELECT COALESCE(pg_catalog.to_regclass('public.online_records_value')::oid,0)""")


def lose_ack(response, commit_number, observed, *, name="online_records_value", settings=None):
    connections = 1 if response == "COMMIT" and commit_number == 1 else 2
    with owned_gate(response=response, commit_number=commit_number, connections=connections) as gate:
        gate.armed.set()
        with subprocess.Popen([fixture, "apply"],
                              env=dict(os.environ, FRAMEWORK_TEST_INDEX_NAME=name, **gate_settings(), **(settings or {})),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
            try:
                assert gate.confirmed.wait(6), "did not receive expected acknowledgement"
                observed()
                gate.release.set()
                stdout, stderr = child.communicate(timeout=8)
                assert child.returncode == 4 and stdout.strip() == "commit_unknown", (stdout, stderr)
            finally:
                gate.release.set()
                if child.poll() is None:
                    child.kill()
    assert gate.selected == 1 and not gate.errors


psql("MIGRATION", """CREATE TABLE online_records(id bigint PRIMARY KEY, value bigint);
    GRANT SELECT,INSERT ON online_records TO framework_app;
    INSERT INTO online_records SELECT n, n FROM pg_catalog.generate_series(1,30000) n;""")
# Input errors take precedence over opening even a valid, underprivileged connection.
unprivileged = dict(FRAMEWORK_TEST_MIGRATION_URI=os.environ["FRAMEWORK_TEST_APP_URI"])
assert run("clear", "invalid", settings=unprivileged, code=4) == ["invalid_index_attempt"]
assert run("adopt", "00000000-0000-0000-0000-000000000000", "4294967296",
           settings=unprivileged, code=4) == ["invalid_index_recovery"]
assert run("status") == ["ready", "0", "-"]
assert psql("MIGRATION", "SELECT to_regclass('framework_internal.framework_online_indexes') IS NULL") == "t"
assert run("apply", code=4, settings=dict(FRAMEWORK_TEST_MIGRATION_URI=os.environ["FRAMEWORK_TEST_APP_URI"])) == [
    "index_target_unavailable"]
psql("MIGRATION", "CREATE TABLE different_records(value bigint); CREATE INDEX online_records_value ON different_records(value)")
assert run("status")[0] == "occupied"
assert run("apply", code=4) == ["index_needs_review"]
psql("MIGRATION", "DROP INDEX online_records_value; CREATE INDEX online_records_value ON online_records(value)")
assert run("status")[0] == "occupied"
assert run("apply", code=4) == ["index_needs_review"]
psql("MIGRATION", "DROP INDEX online_records_value")

# Replace the table after the intent commits but before the new guard can acquire it.
# Even with the original acknowledgement delivered, the runner must never dispatch its DDL.
with owned_gate(connections=2, forward_confirmation=True) as gate:
    gate.armed.set()
    with subprocess.Popen([fixture, "apply"], env=dict(os.environ, **gate_settings()),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        try:
            assert gate.confirmed.wait(6)
            psql("MIGRATION", """ALTER TABLE online_records RENAME TO original_online_target;
                CREATE TABLE online_records(value bigint);""")
            gate.release.set()
            stdout, stderr = child.communicate(timeout=8)
            assert child.returncode == 4 and stdout.strip() == "index_needs_review", (stdout, stderr)
        finally:
            gate.release.set()
            if child.poll() is None:
                child.kill()
assert gate.selected == 1 and not gate.errors and index_oid() == "0"
assert run("status")[0] == "changed"
psql("MIGRATION", """DROP TABLE online_records;
    ALTER TABLE original_online_target RENAME TO online_records;""")
state, _, attempt = run("status")
assert state == "unresolved"
assert run("clear", attempt) == ["ready", "0", "-"]

# Losing the intent commit never dispatches the concurrent DDL.
def intent_only():
    assert index_oid() == "0"
    assert psql("MIGRATION", "SELECT count(*) FROM framework_internal.framework_online_indexes WHERE installed=0") == "1"


lose_ack("COMMIT", 1, intent_only)
state, _, first = run("status")
assert state == "unresolved"
psql("MIGRATION", "ALTER TABLE framework_internal.framework_online_indexes SET UNLOGGED")
assert run("status", code=4) == ["unsafe_migration_ledger"]
psql("MIGRATION", "ALTER TABLE framework_internal.framework_online_indexes SET LOGGED")
psql("MIGRATION", "CREATE RULE ignore_clear AS ON DELETE TO framework_internal.framework_online_indexes DO INSTEAD NOTHING")
assert run("clear", first, code=4) == ["unsafe_migration_ledger"]
psql("MIGRATION", "DROP RULE ignore_clear ON framework_internal.framework_online_indexes")
psql("MIGRATION", """CREATE TABLE online_reference (
  plan varchar(63) REFERENCES framework_internal.framework_online_indexes(name))""")
assert run("status", code=4) == ["unsafe_migration_ledger"]
assert run("clear", first, code=4) == ["unsafe_migration_ledger"]
psql("MIGRATION", "DROP TABLE online_reference")
assert run("apply", code=4) == ["index_needs_review"]
assert run("clear", "00000000-0000-0000-0000-000000000000", code=4) == ["index_attempt_changed"]
def replace_attempt_during(*args, statement, assignment="attempt=pg_catalog.gen_random_uuid()"):
    client = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAt", "-v", "ON_ERROR_STOP=1",
              os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with subprocess.Popen(client, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as replacing:
        replacing.stdin.write(f"""BEGIN; UPDATE framework_internal.framework_online_indexes
          SET {assignment} WHERE name='online_records_value'; SELECT 'held';\n""")
        replacing.stdin.flush()
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(replacing.stdout, selectors.EVENT_READ)
                assert ready.select(timeout=5) and replacing.stdout.readline().strip() == "held"
            with subprocess.Popen([fixture, *args], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as child:
                try:
                    deadline = time.monotonic() + 5
                    while psql("ADMIN", f"""SELECT EXISTS (SELECT FROM pg_stat_activity
                        WHERE application_name='framework_migration' AND wait_event_type='Lock'
                        AND query LIKE '%{statement}%')""") != "t":
                        assert child.poll() is None and time.monotonic() < deadline
                        time.sleep(0.02)
                    replacing.stdin.write("COMMIT;\n\\q\n")
                    replacing.stdin.flush()
                    assert replacing.wait(timeout=5) == 0
                    stdout, stderr = child.communicate(timeout=6)
                    assert child.returncode == 4 and stdout.strip() == "index_attempt_changed", (stdout, stderr)
                finally:
                    if child.poll() is None:
                        child.kill()
        finally:
            if replacing.poll() is None:
                replacing.kill()


def verify_plan_drift(*args, statement):
    for column, value in (("checksum", "repeat('0',64)"), ("target", "target+1")):
        original = psql("MIGRATION", f"""SELECT {column} FROM framework_internal.framework_online_indexes
            WHERE name='online_records_value'""")
        replace_attempt_during(*args, statement=statement, assignment=f"{column}={value}")
        assert run("status")[0] == "changed"
        assert psql("MIGRATION", """SELECT installed FROM framework_internal.framework_online_indexes
            WHERE name='online_records_value'""") == "0"
        psql("MIGRATION", f"""UPDATE framework_internal.framework_online_indexes
            SET {column}='{original}' WHERE name='online_records_value'""")


verify_plan_drift("clear", first, statement="DELETE FROM framework_internal.framework_online_indexes")
replace_attempt_during("clear", first, statement="DELETE FROM framework_internal.framework_online_indexes")
still_unresolved, _, refreshed = run("status")
assert still_unresolved == "unresolved" and refreshed != first
first = refreshed
assert run("clear", first) == ["ready", "0", "-"]


def waiting_for_writer():
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        pid = psql("ADMIN", """SELECT pid FROM pg_stat_progress_create_index
            WHERE relid='online_records'::regclass AND phase LIKE '%waiting for writers%'""")
        if pid:
            return int(pid)
        time.sleep(0.025)
    raise AssertionError("concurrent index did not reach a live writer")


def await_migrator():
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        blocked = psql("ADMIN", """SELECT EXISTS (SELECT FROM pg_stat_activity WHERE application_name='framework_migration'
          AND query='SELECT pg_catalog.pg_try_advisory_lock(18522069, 1)'
          AND state='idle' AND backend_xmin IS NULL)""")
        if blocked == "t":
            return
        time.sleep(0.025)
    raise AssertionError("ordinary migrator did not poll the shared migration lock without a snapshot")


def exercise_writer(*, cancel, name="online_records_value", guard_failure=False):
    args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAt", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_APP_URI"]]
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as writer:
        def sql(statement):
            writer.stdin.write(statement + "\n")
            writer.stdin.flush()
        try:
            writer_id = 40004 if guard_failure else 40000 if cancel else 40001
            sql(f"BEGIN; INSERT INTO online_records VALUES ({writer_id},81); SELECT 'writer-held';")
            with selectors.DefaultSelector() as ready:
                ready.register(writer.stdout, selectors.EVENT_READ)
                assert ready.select(timeout=5) and writer.stdout.readline().strip() == "writer-held"
            with subprocess.Popen([fixture, "apply"], stdout=subprocess.PIPE,
                                  env=dict(os.environ, FRAMEWORK_TEST_INDEX_NAME=name),
                                  stderr=subprocess.PIPE, text=True) as child:
                try:
                    pid = waiting_for_writer()
                    assert psql("ADMIN", f"""SELECT EXISTS (SELECT FROM pg_locks l
                        JOIN pg_stat_activity a USING (pid)
                        WHERE l.relation='online_records'::regclass AND l.mode='AccessShareLock'
                          AND l.granted AND a.pid<>{pid} AND a.backend_xmin IS NULL
                          AND a.application_name='framework_index_guard')""") == "t"
                    psql("MIGRATION", """SET lock_timeout='100ms';
                        ALTER TABLE online_records RENAME TO forbidden_replacement""", "55P03")
                    live_id = 40005 if guard_failure else 40002 if cancel else 40003
                    psql("APP", f"SET lock_timeout='1s'; INSERT INTO online_records VALUES ({live_id},82)")
                    if guard_failure:
                        guard_pid = int(psql("ADMIN", f"""SELECT a.pid FROM pg_locks l
                            JOIN pg_stat_activity a USING (pid)
                            WHERE l.relation='online_records'::regclass AND l.mode='AccessShareLock'
                              AND l.granted AND a.pid<>{pid}
                              AND a.application_name='framework_index_guard'"""))
                        assert psql("ADMIN", f"SELECT pg_terminate_backend({guard_pid})") == "t"
                        stdout, stderr = child.communicate(timeout=6)
                        assert child.returncode == 4 and stdout.strip() == "commit_unknown", (stdout, stderr)
                        deadline = time.monotonic() + 5
                        while psql("ADMIN", f"SELECT EXISTS (SELECT FROM pg_stat_progress_create_index WHERE pid={pid})") == "t":
                            assert time.monotonic() < deadline, "builder survived guard loss"
                            time.sleep(0.05)
                        return
                    if cancel:
                        assert psql("ADMIN", f"SELECT pg_cancel_backend({pid})") == "t"
                        sql("COMMIT;\n\\q")
                        assert writer.wait(timeout=5) == 0
                        stdout, stderr = child.communicate(timeout=12)
                        assert child.returncode == 4 and stdout.strip() == "commit_unknown", (stdout, stderr)
                    else:
                        with subprocess.Popen([demo, "migrate:status", "--json"],
                                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as contender:
                            try:
                                await_migrator()
                                sql("COMMIT;\n\\q")
                                assert writer.wait(timeout=5) == 0
                                stdout, stderr = child.communicate(timeout=12)
                                assert child.returncode == 0 and stdout.split()[0] == "applied", (stdout, stderr)
                                result, errors = contender.communicate(timeout=5)
                                assert contender.returncode == 0 and json.loads(result)["ok"], (contender.returncode, result, errors)
                            finally:
                                if contender.poll() is None:
                                    contender.kill()
                finally:
                    if child.poll() is None:
                        child.kill()
        finally:
            if writer.poll() is None:
                writer.kill()


exercise_writer(cancel=True)
invalid, invalid_oid, second = run("status")
assert invalid == "invalid" and invalid_oid != "0" and second != first
assert run("clear", second, code=4) == ["index_needs_review"]
assert run("adopt", second, invalid_oid, code=4) == ["index_attempt_changed"]
assert run("apply", code=4) == ["index_needs_review"]
psql("MIGRATION", "DROP INDEX CONCURRENTLY online_records_value")
assert run("clear", second) == ["ready", "0", "-"]


def durable_index_unconfirmed():
    assert index_oid() != "0"
    assert psql("MIGRATION", """SELECT indisvalid AND indisready AND indislive
        FROM pg_index WHERE indexrelid='online_records_value'::regclass""") == "t"
    assert psql("MIGRATION", "SELECT count(*) FROM framework_internal.framework_online_indexes WHERE installed=0") == "1"


lose_ack("CREATE INDEX", 1, durable_index_unconfirmed)
observed, good_oid, third = run("status")
assert observed == "observed" and good_oid == index_oid() and third != second
assert run("adopt", third, str(int(good_oid) + 1), code=4) == ["index_attempt_changed"]
assert run("apply", code=4) == ["index_needs_review"]
psql("MIGRATION", "CREATE RULE ignore_confirm AS ON UPDATE TO framework_internal.framework_online_indexes DO INSTEAD NOTHING")
assert run("adopt", third, good_oid, code=4) == ["unsafe_migration_ledger"]
psql("MIGRATION", "DROP RULE ignore_confirm ON framework_internal.framework_online_indexes")
verify_plan_drift("adopt", third, good_oid, statement="UPDATE framework_internal.framework_online_indexes")
replace_attempt_during("adopt", third, good_oid, statement="UPDATE framework_internal.framework_online_indexes")
still_observed, _, refreshed = run("status")
assert still_observed == "observed" and refreshed != third
third = refreshed
assert run("adopt", third, good_oid) == ["applied", good_oid, third]
assert run("status") == ["applied", good_oid, third]
psql("MIGRATION", """ALTER INDEX online_records_value RENAME TO online_original;
    CREATE INDEX online_records_value ON online_records(value)""")
assert run("status")[0] == "changed"
assert run("apply", code=4) == ["index_needs_review"]

exercise_writer(cancel=False, name="online_records_second")
assert psql("MIGRATION", """SELECT count(*) FROM online_records WHERE id IN (40001,40003)""") == "2"
assert run("status", settings=dict(FRAMEWORK_TEST_INDEX_NAME="online_records_second"))[0] == "applied"

def final_receipt():
    assert psql("MIGRATION", """SELECT installed = 'online_records_confirmed'::regclass::oid::bigint
        FROM framework_internal.framework_online_indexes WHERE name='online_records_confirmed'""") == "t"


lose_ack("COMMIT", 2, final_receipt, name="online_records_confirmed")
confirmed = dict(FRAMEWORK_TEST_INDEX_NAME="online_records_confirmed")
assert run("status", settings=confirmed)[0] == "applied"
assert run("apply", code=4, settings=confirmed) == ["index_needs_review"]

unique = dict(FRAMEWORK_TEST_INDEX_NAME="online_records_unique", FRAMEWORK_TEST_INDEX_UNIQUE="1")
assert run("apply", code=4, settings=unique) == ["commit_unknown"]
assert run("status", settings=unique)[0] == "invalid"
assert run("apply", code=4, settings=unique) == ["index_needs_review"]

exercise_writer(cancel=False, name="online_guard_loss", guard_failure=True)
assert run("status", settings=dict(FRAMEWORK_TEST_INDEX_NAME="online_guard_loss"))[0] in ("invalid", "unresolved")

catalog_name = "online_records_catalog"
catalog_plan = dict(FRAMEWORK_TEST_INDEX_UNIQUE="1", FRAMEWORK_TEST_INDEX_COLUMN="id")
catalog_settings = dict(FRAMEWORK_TEST_INDEX_NAME=catalog_name, **catalog_plan)
lose_ack("CREATE INDEX", 1, lambda: None, name=catalog_name, settings=catalog_plan)
observed, oid, attempt = run("status", settings=catalog_settings)
assert observed == "observed"
psql("MIGRATION", "ALTER TABLE online_records REPLICA IDENTITY USING INDEX online_records_catalog")
assert run("status", settings=catalog_settings)[0] == "occupied"
assert run("adopt", attempt, oid, code=4, settings=catalog_settings) == ["index_attempt_changed"]
psql("MIGRATION", "ALTER TABLE online_records REPLICA IDENTITY DEFAULT")

psql("MIGRATION", "ALTER INDEX online_records_catalog SET (fillfactor=90)")
assert run("status", settings=catalog_settings)[0] == "occupied"
psql("MIGRATION", "ALTER INDEX online_records_catalog RESET (fillfactor)")
assert run("status", settings=catalog_settings) == ["observed", oid, attempt]

tablespace = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "online-tablespace"
tablespace.mkdir(mode=0o700)
psql("ADMIN", f"CREATE TABLESPACE online_review LOCATION '{tablespace}'")
psql("ADMIN", "GRANT CREATE ON TABLESPACE online_review TO framework_migrator")
psql("MIGRATION", "ALTER INDEX online_records_catalog SET TABLESPACE online_review")
assert run("status", settings=catalog_settings)[0] == "occupied"
psql("MIGRATION", "ALTER INDEX online_records_catalog SET TABLESPACE pg_default")
assert run("status", settings=catalog_settings) == ["observed", oid, attempt]

if int(psql("MIGRATION", "SHOW server_version_num")) >= 180000:
    psql("MIGRATION", """ALTER INDEX online_records_catalog RENAME TO online_catalog_original;
       ALTER TABLE online_records ADD COLUMN group_key int4range, ADD COLUMN valid int4range;
       ALTER TABLE online_records ADD CONSTRAINT online_records_catalog UNIQUE (group_key, valid WITHOUT OVERLAPS)""")
    assert run("status", settings=catalog_settings)[0] == "occupied"
    assert run("adopt", attempt, oid, code=4, settings=catalog_settings) == ["index_attempt_changed"]
    psql("MIGRATION", """ALTER TABLE online_records DROP CONSTRAINT online_records_catalog;
       ALTER INDEX online_catalog_original RENAME TO online_records_catalog""")
assert run("adopt", attempt, oid, settings=catalog_settings)[0] == "applied"

# The normal CLI resolves a checked compiled plan, the existing migration credential and its production guard.
command("migrate", settings=dict(FRAMEWORK_ENV="test"))
[offline] = command("migrate:index-plans", settings=dict(FRAMEWORK_MIGRATION_DATABASE_URL="unusable"))["data"]
plan = command("migrate:index", "notes_online_body", "--pretend")["data"]
assert plan["state"] == "ready" and "CREATE INDEX CONCURRENTLY" in plan["sql"]
assert offline == {key: plan[key] for key in ("name", "sql", "checksum")}
assert command("migrate:index", "notes_online_body", code=2)["error"]["code"] == "index_checksum_required"
assert command("migrate:index", "notes_online_body", "--expect-checksum", plan["checksum"],
               code=3, settings=dict(FRAMEWORK_ENV="production"))["error"]["code"] == "production_guard"
# A forced production build needs an operator migration grant (test/grant/test_production.py)
# and the operator audit (test/audit/test_cli.py); without a grant it is refused before any
# effect. The reviewed build then runs in test.
assert command("migrate:index", "notes_online_body", "--expect-checksum", plan["checksum"], "--force",
               code=3, settings=dict(FRAMEWORK_ENV="production"))["error"]["code"] == "grant_required"
assert command("migrate:index-status", "notes_online_body")["data"]["state"] == "ready"
assert command("migrate:index", "notes_online_body", "--expect-checksum", plan["checksum"],
               settings=dict(FRAMEWORK_ENV="test"))["data"]["state"] == "applied"
assert command("migrate:index-status", "notes_online_body")["data"]["state"] == "applied"
print("Verified concurrent writes, guard and target loss, invalid and substituted indexes, bounded journal recovery and CLI guards.")
