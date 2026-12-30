"""Exercise durable cache delivery with independent workers and an fsync-enabled cluster."""
from contextlib import contextmanager
import os
from pathlib import Path
import select
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())


def run(action, *args):
    return subprocess.check_output([fixture, action, *map(str, args)], text=True, timeout=30).strip()


@contextmanager
def process(action, *args, expect_ready=None):
    with subprocess.Popen([fixture, action, *map(str, args)], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            if expect_ready is not None:
                assert select.select([child.stdout], [], [], 10)[0], action
                assert child.stdout.readline().strip() == expect_ready
            yield child
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def finish(child, signal=None):
    out, err = child.communicate(signal, timeout=15)
    assert child.returncode == 0, (out, err)
    return out.strip()


def sql(statement):
    return psql("MIGRATION", statement)


def current():
    return sql("SELECT state FROM durable_domain")


def cached(namespace):
    return sql(f"SELECT payload FROM fw_cache_entries WHERE address='{namespace}:t:title'")


def pending():
    return run("status")


assert psql("ADMIN", "SHOW fsync") == "on"
assert psql("APP", "SHOW synchronous_commit") == "on"
assert psql("ACCOUNT", "SHOW synchronous_commit") == "on"
run("up")
legacy = sql("SELECT checksum FROM framework_internal.framework_migrations ORDER BY version")
assert legacy == "d9ac13ddbca8e5c3b1b78bbfd96343d22b988d30b24a811ccb4fdaa026f62ebb"

sql("""INSERT INTO fw_cache_invalidations(address) VALUES ('alice:t:title');
       UPDATE fw_cache_outbox_gate SET pending=1""")
run("blocked-upgrade")
assert sql("SELECT pending FROM fw_cache_outbox_gate") == "1"
assert sql("SELECT count(*) FROM fw_cache_invalidations") == "1"
assert sql("SELECT checksum FROM framework_internal.framework_migrations ORDER BY version") == legacy
# The fixture owns this legacy record. Production upgrades must drain it with the former worker.
sql("DELETE FROM fw_cache_invalidations; UPDATE fw_cache_outbox_gate SET pending=0")
run("isolate")
assert sql("SELECT checksum FROM framework_internal.framework_migrations ORDER BY version").splitlines()[0] == legacy
run("enroll-alice")
run("enroll-bob")
sql("""GRANT SELECT,UPDATE ON durable_domain TO framework_app,framework_account_setup;
GRANT SELECT (gate,producer_scope_v2) ON fw_cache_outbox_gate TO framework_app,framework_account_setup;
GRANT INSERT(address) ON fw_cache_invalidations TO framework_app,framework_account_setup;
GRANT SELECT ON fw_cache_outbox_gate TO framework_account;
GRANT UPDATE(lock_slot) ON fw_cache_outbox_gate TO framework_account;
GRANT SELECT,DELETE ON fw_cache_invalidations TO framework_account;
GRANT SELECT ON fw_cache_gate TO framework_account;
GRANT UPDATE(entries,bytes,owner_serial,floor_ms) ON fw_cache_gate TO framework_account;
GRANT SELECT,INSERT,UPDATE,DELETE ON fw_cache_entries TO framework_account""")
psql("APP", "SELECT address FROM fw_cache_invalidations", error="42501")
psql("APP", "DELETE FROM fw_cache_entries", error="42501")
psql("ACCOUNT", "UPDATE durable_domain SET state=42", error="42501")

# Broad legacy grants still cannot bypass the producer trigger or mutate the ledger.
sql("""GRANT UPDATE(pending) ON fw_cache_outbox_gate TO framework_app;
       GRANT INSERT ON fw_cache_invalidations TO framework_app""")
psql("APP", "UPDATE fw_cache_outbox_gate SET pending=100", error="42501")
psql("APP", "INSERT INTO fw_cache_invalidations(address,producer_oid) VALUES ('alice:t:title',1)", error="42501")
psql("APP", "INSERT INTO fw_cache_invalidations(address) VALUES ('bob:t:title')", error="42501")
psql("SETUP", "INSERT INTO fw_cache_invalidations(address) VALUES ('alice:t:title')", error="42501")
psql("ADMIN", "GRANT framework_account_setup TO framework_app")
psql("APP", "SET ROLE framework_account_setup; INSERT INTO fw_cache_invalidations(address) VALUES ('bob:t:title')", error="42501")
psql("ADMIN", "REVOKE framework_account_setup FROM framework_app")
psql("APP", "INSERT INTO fw_cache_invalidations(address) VALUES ('alice:l:forged')", error="42501")
psql("APP", "INSERT INTO fw_cache_invalidations(address) VALUES (E'alice:t:tail\\n')", error="42501")
assert pending() == "0"
sql("REVOKE UPDATE(pending) ON fw_cache_outbox_gate FROM framework_app; REVOKE INSERT ON fw_cache_invalidations FROM framework_app; GRANT INSERT(address) ON fw_cache_invalidations TO framework_app")

run("seed")
run("reject-cross", 101)
run("reject-bob", 102)
assert (current(), pending()) == ("0", "0")
with process("produce-paused", 1, expect_ready="staged"):
    assert (current(), pending(), cached("alice")) == ("0", "0", "old")
assert (current(), pending(), cached("alice")) == ("0", "0", "old")
run("produce-rollback", 2)
run("overflow", 3)
assert (current(), pending(), cached("alice")) == ("0", "0", "old")

# Kill the producer after commit, before any cache worker has run.
with process("produce", 4, expect_ready="committed"):
    assert (current(), pending(), cached("alice")) == ("4", "1", "old")
    actor = psql("ADMIN", "SELECT oid FROM pg_roles WHERE rolname='framework_app'")
    assert sql("SELECT producer_oid FROM fw_cache_invalidations") == actor
assert (current(), pending(), cached("alice")) == ("4", "1", "old")
sql("GRANT UPDATE(producer_oid), TRUNCATE ON fw_cache_invalidations TO framework_app")
psql("APP", "UPDATE fw_cache_invalidations SET producer_oid=1", error="42501")
psql("APP", "TRUNCATE fw_cache_invalidations", error="42501")
sql("REVOKE UPDATE(producer_oid), TRUNCATE ON fw_cache_invalidations FROM framework_app")
assert pending() == "1"

# The worker must neither acknowledge without invalidation nor invalidate without acknowledging.
sql("REVOKE DELETE ON fw_cache_invalidations FROM framework_account")
run("denied")
assert (pending(), cached("alice"), cached("bob")) == ("1", "old", "other")
sql("GRANT DELETE ON fw_cache_invalidations TO framework_account")
sql("REVOKE DELETE ON fw_cache_entries FROM framework_account")
run("denied")
assert (pending(), cached("alice"), cached("bob")) == ("1", "old", "other")
sql("GRANT DELETE ON fw_cache_entries TO framework_account")

# Park a worker at acknowledgment after its cache delete. A worker process
# crash before COMMIT must leave the original cache entry and durable row.
admin_command = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                 os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
with subprocess.Popen(admin_command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as hold:
    try:
        hold.stdin.write("BEGIN; SELECT id FROM fw_cache_invalidations FOR UPDATE;\n")
        hold.stdin.flush()
        assert select.select([hold.stdout], [], [], 5)[0]
        assert int(hold.stdout.readline()) > 0
        with process("deliver") as stalled:
            waiting = """SELECT EXISTS (SELECT FROM pg_stat_activity
                WHERE usename='framework_account' AND wait_event_type='Lock'
                  AND query LIKE '%fw_cache_invalidations%')"""
            deadline = time.monotonic() + 4
            while psql("ADMIN", waiting) != "t" and time.monotonic() < deadline:
                time.sleep(0.04)
            assert psql("ADMIN", waiting) == "t", "delivery never reached its locked acknowledgment"
            assert stalled.poll() is None and cached("alice") == "old"
        finish(hold, "ROLLBACK;\n")
    finally:
        if hold.poll() is None:
            hold.kill()
            hold.wait(timeout=5)
assert (pending(), cached("alice"), cached("bob")) == ("1", "old", "other")

with process("deliver") as first, process("deliver") as second:
    assert sorted([finish(first), finish(second)]) == ["0", "1"]
assert (pending(), cached("alice"), cached("bob")) == ("0", "", "other")
run("refill")
assert run("deliver") == "0" and cached("alice") == "fresh"

run("clear")
with process("held-fill", expect_ready="computing") as stale:
    with process("produce", 5, expect_ready="committed"):
        assert (current(), pending()) == ("5", "1")
    assert run("deliver") == "1"
    run("refill")
    finish(stale, "publish\n")
assert cached("alice") == "fresh" and cached("bob") == "other" and pending() == "0"
# A committed Bob record targets Bob only. Revocation denies future Alice
# writes without discarding already committed work.
with process("produce-bob", 7, expect_ready="committed"):
    assert (current(),pending(),cached("bob")) == ("7","1","other")
    actor = psql("ADMIN", "SELECT oid FROM pg_roles WHERE rolname='framework_account_setup'")
    assert sql("SELECT producer_oid FROM fw_cache_invalidations") == actor
assert run("deliver") == "1"
assert (cached("alice"),cached("bob")) == ("fresh","")
with process("produce", 8, expect_ready="committed"):
    assert pending() == "1"
run("revoke-alice")
run("reject", 103)
assert (current(),pending()) == ("8","1")
assert run("deliver") == "1" and cached("alice") == ""

run("enroll-alice")
with process("reject-paused", 104, expect_ready="staged") as staged:
    sql("REVOKE INSERT(address) ON fw_cache_invalidations FROM framework_app")
    finish(staged, "commit\n")
assert (current(),pending()) == ("8","0")
sql("GRANT INSERT(address) ON fw_cache_invalidations TO framework_app")

old_oid = psql("ADMIN", "SELECT oid FROM pg_roles WHERE rolname='framework_app'")
psql("ADMIN", """ALTER ROLE framework_app RENAME TO durable_original_app;
    CREATE ROLE framework_app LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_app""")
sql("""GRANT USAGE ON SCHEMA public TO framework_app;
    GRANT SELECT,UPDATE ON durable_domain TO framework_app;
    GRANT SELECT (gate,producer_scope_v2) ON fw_cache_outbox_gate TO framework_app;
    GRANT INSERT(address) ON fw_cache_invalidations TO framework_app""")
assert psql("ADMIN", "SELECT oid FROM pg_roles WHERE rolname='framework_app'") != old_oid
assert sql("SELECT login_oid FROM fw_cache_dispatch.producers WHERE login_name='framework_app'") == old_oid
run("reject", 105)
assert pending() == "0"
run("revoke-alice")
run("enroll-alice")
with process("produce", 9, expect_ready="committed"):
    assert current() == "9" and pending() == "1"
assert run("deliver") == "1"

run("up-tags")
run("tagged-seed")
with process("produce", 10, expect_ready="committed"):
    assert current() == "10" and pending() == "1"
run("denied")
assert pending() == "1"
assert run("tagged-deliver") == "1"
assert sql("SELECT address || ':' || tagged_payload FROM fw_cache_entries") == "bob:t:title:keep"

run("saturate")
assert pending() == "256"
run("full", 6)
assert pending() == "256" and current() == "10"
print("Durable fsync outbox verified application crash boundaries, worker outage and atomic retry, concurrent claims, stale fill fencing, immutable scoped producers, source-role replacement, guarded upgrades and hard capacity.")
