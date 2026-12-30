"""Verify retry eligibility on the owned PostgreSQL server and its actual COMMIT wire."""
from contextlib import contextmanager
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())
psql("MIGRATION", """
    CREATE TABLE retry_rows (id bigint PRIMARY KEY, amount bigint NOT NULL);
    CREATE TABLE retry_marks (mark bigint PRIMARY KEY);
    CREATE TABLE retry_deferred (singleton bigint UNIQUE DEFERRABLE INITIALLY DEFERRED);
    GRANT SELECT, UPDATE ON retry_rows TO framework_app;
    GRANT SELECT, INSERT ON retry_marks TO framework_app;
""")
psql("ADMIN", "ALTER ROLE framework_app SET deadlock_timeout='100ms'")

def line(proc):
    assert select.select([proc.stdout], [], [], 8)[0], "timed out waiting for fixture"
    return proc.stdout.readline().strip()

@contextmanager
def running(scenario, attempts=3, ack=False):
    psql("MIGRATION", """TRUNCATE retry_rows, retry_marks;
         INSERT INTO retry_rows VALUES (1,0),(2,0)""")
    uri = os.environ["FRAMEWORK_TEST_APP_URI"]
    if ack:
        uri = "postgresql:///?" + urlencode(dict(host=str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent/"ack"),
              dbname="framework_test", user="framework_app"))
    proc = subprocess.Popen([fixture, scenario, str(attempts)], env=dict(os.environ, FRAMEWORK_RETRY_TEST_URI=uri),
                            text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        yield proc
        assert proc.wait(timeout=5) == 0, proc.stderr.read()
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.communicate(timeout=3)

def go(proc):
    proc.stdin.write("go\n")
    proc.stdin.flush()

def attempt(proc, n):
    assert line(proc) == f"attempt {n}"

def expect(proc, outcome):
    actual = line(proc)
    assert actual == outcome, (actual, outcome)

def marks(*numbers):
    assert psql("MIGRATION", "SELECT mark FROM retry_marks ORDER BY mark").splitlines() == list(map(str, numbers))

def race_update():
    psql("MIGRATION", "UPDATE retry_rows SET amount=amount+10 WHERE id=1")

for scenario, outcome in (("constraint", "conflict"), ("caller", "conflict"), ("raise", "raised"),
                          ("cancel", "cancelled"), ("nested", "ok"), ("expired", "ok")):
    with running(scenario) as child:
        attempt(child, 1)
        go(child)
        expect(child, outcome+" calls=1")
    marks(*([1] if scenario in ("nested", "expired") else []))

for scenario, outcome in (("ordinary", "nested"), ("work", "nested"), ("full", "busy")):
    with running(scenario) as child:
        expect(child, outcome+" calls=0")
    marks()

# A real 40001 returned by a different session carries no evidence for this attempt.
with running("foreign") as child:
    attempt(child, 1)
    go(child)
    expect(child, "foreign snapshot")
    race_update()
    go(child)
    expect(child, "conflict calls=1")
marks()

# Existing commit error classification is conservative for a deferred unique constraint.
psql("MIGRATION", """CREATE FUNCTION defer_unique() RETURNS trigger LANGUAGE plpgsql AS $$
                    BEGIN INSERT INTO retry_deferred VALUES(1),(1); RETURN NEW; END $$;
                    CREATE CONSTRAINT TRIGGER deferred_conflict AFTER INSERT ON retry_marks
                    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION defer_unique();
                    GRANT INSERT ON retry_deferred TO framework_app""")
with running("deferred") as child:
    attempt(child, 1)
    go(child)
    expect(child, "commit_unknown calls=1")
marks()
psql("MIGRATION", "DROP TRIGGER deferred_conflict ON retry_marks")

for bound in (0, 4):
    with running("update", bound) as child:
        expect(child, "invalid_config calls=0")
    marks()

for scenario, outcome in (("swallowed", "rollback_only"), ("translated", "timeout")):
    with running(scenario) as child:
        attempt(child, 1)
        race_update()
        go(child)
        expect(child, outcome+" calls=1")
    marks()

for times in (2, 3):
    with running("update") as child:
        for n in range(1, 4):
            attempt(child, n)
            if n <= times:
                race_update()
            go(child)
        expect(child, ("serialization 3" if times == 3 else "ok")+" calls=3")
    marks(*([] if times == 3 else [3]))
    assert int(psql("MIGRATION", "SELECT amount FROM retry_rows WHERE id=1")) == 10*times+(times < 3)

for limit in (1, 2):
    with running("commit", limit) as child:
        attempt(child, 1)
        psql("MIGRATION", """BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT amount FROM retry_rows ORDER BY id;
            UPDATE retry_rows SET amount=10 WHERE id=2; COMMIT""")
        go(child)
        if limit == 2:
            attempt(child, 2)
            go(child)
        expect(child, ("ok calls=2" if limit == 2 else "serialization 1 calls=1"))
    marks(*([2] if limit == 2 else []))

@contextmanager
def admin_peer():
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_ADMIN_URI"]], text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as peer:
        try:
            yield peer
        finally:
            if peer.poll() is None:
                peer.kill()

# A one-way wait ends in SQLSTATE 55P03 with no retry.
with running("timeout") as child, admin_peer() as peer:
    attempt(child, 1)
    peer.stdin.write("BEGIN; UPDATE retry_rows SET amount=10 WHERE id=1;\n"+r"\echo locked"+"\n")
    peer.stdin.flush()
    assert line(peer) == "locked"
    go(child)
    expect(child, "timeout calls=1")
    peer.stdin.write("ROLLBACK;\n")
    peer.stdin.close()
    assert peer.wait(timeout=5) == 0
marks()

# The retrying session is the deadlock detector. Its peer's timeout is deliberately longer.
for limit in (1, 2):
    with running("deadlock", limit) as child:
        with admin_peer() as peer:
            peer.stdin.write("SET deadlock_timeout='10s'; BEGIN; UPDATE retry_rows SET amount=10 WHERE id=2;\n"
                             +r"\echo ready"+"\n")
            peer.stdin.flush()
            assert line(peer) == "ready"
            attempt(child, 1)
            peer.stdin.write("UPDATE retry_rows SET amount=10 WHERE id=1; COMMIT;\n")
            peer.stdin.close()
            expires = time.monotonic()+4
            while psql("ADMIN", """SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE
                wait_event_type='Lock' AND query LIKE 'UPDATE retry_rows SET amount=10%')""") != "t":
                assert time.monotonic() < expires, "peer did not wait for first row"
            go(child)
            assert peer.wait(timeout=6) == 0, peer.stderr.read()
        if limit == 2:
            attempt(child, 2)
            go(child)
        expect(child, ("ok calls=2" if limit == 2 else "deadlock 1 calls=1"))
    marks(*([2] if limit == 2 else []))

with running("ack") as child:
    attempt(child, 1)
    assert psql("ADMIN", """SELECT pg_terminate_backend(pid) FROM pg_stat_activity
         WHERE usename='framework_app' AND state='idle in transaction'""") == "t"
    go(child)
    expect(child, "commit_unknown calls=1")
marks()

with owned_gate() as gate, running("ack", ack=True) as child:
    attempt(child, 1)
    gate.armed.set()
    go(child)
    assert gate.confirmed.wait(timeout=4)
    marks(1)
    gate.release.set()
    expect(child, "commit_unknown calls=1")
    assert gate.selected == 1 and not gate.errors
marks(1)
print("Verified exact statement and COMMIT serialization, two-row deadlocks, bounded fresh attempts, lock timeouts, "
      "constraint and caller errors, cancellation and both durable outcomes of unknown COMMIT.")
