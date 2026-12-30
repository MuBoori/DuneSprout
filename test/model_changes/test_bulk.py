"""ACID behavior of registered public relationship changes on the owned cluster."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
import os
import subprocess
import sys
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment
from account_commit_gate import owned_gate

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())
invalid = "Database value does not match its declared type or bound"
conflict = "Database constraint conflict"
missing = "Database row not found"


def app(action, ids, old="-", new="ok", *, source=1, env=None):
    args = [fixture, action, str(source), ids, old, new]
    return subprocess.run(args, env=env, check=True, capture_output=True, text=True, timeout=18).stdout.strip()


def states():
    return psql("APP", "SELECT COALESCE(value,'-') FROM bulk_documents ORDER BY id").splitlines()


def blocked(query):
    deadline = time.monotonic() + 5
    while psql("ADMIN", f"SELECT EXISTS(SELECT FROM pg_stat_activity WHERE query LIKE '{query}' "
                        "AND cardinality(pg_blocking_pids(pid))>0)") != "t":
        assert time.monotonic() < deadline, query
        time.sleep(0.02)


@contextmanager
def holding(statement):
    args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with subprocess.Popen(args, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            proc.stdin.write("BEGIN;" + statement + ";SELECT 'held';\n")
            proc.stdin.flush()
            assert proc.stdout.readline().strip() == "held"
            yield proc
        finally:
            proc.stdin.write("COMMIT;\n")
            proc.stdin.close()
            assert proc.wait(timeout=8) == 0


psql("MIGRATION", subprocess.check_output([fixture, "schema"], text=True))
psql("MIGRATION", """INSERT INTO bulk_folders(label) VALUES (10),(20);
INSERT INTO bulk_documents(folder_id) VALUES(1),(1),(2);
INSERT INTO bulk_entries(folder_id,document_id) VALUES(1,1),(1,2),(2,3);
GRANT SELECT ON bulk_folders,bulk_documents,bulk_entries TO framework_app;
GRANT UPDATE(value) ON bulk_documents TO framework_app""")
for table in ["bulk_folders", "bulk_entries"]:
    assert psql("APP", f"SELECT id FROM {table} WHERE id=1 FOR SHARE") == "1"
    psql("APP", f"UPDATE {table} SET write_lock=1", "23514")
    psql("APP", f"UPDATE {table} SET write_lock=NULL", "23502")
    assert psql("APP", f"SELECT bool_and(write_lock=0) FROM {table}") == "t"
psql("APP", "UPDATE bulk_folders SET label=0", "42501")
psql("APP", "UPDATE bulk_entries SET folder_id=1", "42501")
psql("APP", "UPDATE bulk_documents SET folder_id=1", "42501")
assert app("different-pool", "") == invalid
assert app("direct", "1,2", "-", "z"*25) == invalid and states() == ["-", "-", "-"]
assert app("derived", "") == "changed 2"
assert app("pivot", "2,1") == "already 2"
assert app("direct", "1,2", "ok", "-") == "changed 2"
for ids, result in [("", invalid), ("1,1", invalid), (",".join(map(str,range(1,34))), invalid),
                    ("1,3", missing), ("1,4", missing)]:
    assert app("pivot", ids) == result
assert app("direct", "1", "x", "-", source=3) == missing
assert app("direct", "2") == "changed 1"
assert app("pivot", "1,2") == conflict and states() == ["-", "ok", "-"]
assert app("direct", "2", "ok", "-") == "changed 1"

for clause in ["RETURN NULL", "NEW.value='altered'; RETURN NEW"]:
    psql("MIGRATION", f"""CREATE FUNCTION bulk_intervene() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN IF NEW.id=2 THEN {clause}; END IF; RETURN NEW; END $$;
    CREATE TRIGGER bulk_intervene BEFORE UPDATE ON bulk_documents FOR EACH ROW EXECUTE FUNCTION bulk_intervene()""")
    assert app("direct", "2,1") == conflict and states() == ["-", "-", "-"]
    psql("MIGRATION", "DROP TRIGGER bulk_intervene ON bulk_documents; DROP FUNCTION bulk_intervene()")

with ThreadPoolExecutor(2) as workers:
    same = [workers.submit(app, "pivot", ids) for ids in ["1,2", "2,1"]]
    assert sorted(run.result() for run in same) == ["already 2", "changed 2"]
    different = [workers.submit(app, "direct", "1,2", "ok", new) for new in ["a", "b"]]
    assert sorted(run.result() for run in different) == [conflict, "changed 2"]
    vals = states()
    assert vals[0] == vals[1] and vals[0] in ("a", "b")
    with holding("DELETE FROM bulk_entries WHERE id=1"):
        change = workers.submit(app, "pivot", "1,2", vals[0], "lost")
        blocked("%LIMIT 33 FOR SHARE OF s,j FOR UPDATE OF t%")
    assert change.result() == missing and states() == vals
    psql("MIGRATION", "INSERT INTO bulk_entries(folder_id,document_id) VALUES(1,1)")
    psql("MIGRATION", """CREATE FUNCTION bulk_park() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN PERFORM pg_advisory_xact_lock(837344); RETURN NEW; END $$;
      CREATE TRIGGER bulk_park BEFORE UPDATE ON bulk_documents FOR EACH ROW EXECUTE FUNCTION bulk_park()""")
    with holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(837344); END $$"):
        change = workers.submit(app, "pivot", "1,2", vals[0], "held")
        blocked("%UPDATE %bulk_documents% t SET %")
        detach = workers.submit(psql, "MIGRATION", "DELETE FROM bulk_entries WHERE document_id=1")
        blocked("DELETE FROM bulk_entries WHERE document_id=1%")
    assert change.result() == "changed 2" and detach.result() == ""
    psql("MIGRATION", "DROP TRIGGER bulk_park ON bulk_documents; DROP FUNCTION bulk_park()")

with owned_gate() as gate, ThreadPoolExecutor(1) as workers:
    uri = urlsplit(os.environ["FRAMEWORK_TEST_APP_URI"])
    q = dict(parse_qsl(uri.query))
    q["host"] = str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack")
    proxy = urlunsplit((uri.scheme, uri.netloc, uri.path, urlencode(q), uri.fragment))
    gate.armed.set()
    pending = workers.submit(app, "direct", "1,2", "held", "final",
                             env=dict(os.environ, FRAMEWORK_TEST_APP_URI=proxy))
    assert gate.confirmed.wait(5), (gate.errors, pending.done() and pending.result())
    assert states() == ["final", "final", "-"]
    gate.release.set()
    assert pending.result().startswith("Commit outcome is unknown") and gate.selected == 1
assert app("direct", "1,2", "held", "final") == "already 2"
psql("MIGRATION", """ALTER TABLE bulk_entries DROP CONSTRAINT bulk_membership;
    INSERT INTO bulk_entries(folder_id,document_id) VALUES(1,2)""")
assert app("pivot", "1,2", "final", "wrong") == invalid
assert states() == ["final", "final", "-"]
print("Inert-column grants, nullable compare-and-set, pool identity, all-or-nothing changes, concurrent repeats, "
      "both pivot detach orders and independently observed commit-unknown passed")
