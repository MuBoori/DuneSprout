"""Single-use consumption whose COMMIT outcome is unknown to the application.

The owned gate withholds the server's COMMIT acknowledgement and then drops the
connection. The application must report the outcome as unknown (503 over HTTP),
never run the handler, never retry, and never re-admit the link: whatever the
database actually committed is authoritative.
"""
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402
from account_commit_gate import owned_gate  # noqa: E402
from wire_support import listener, request  # noqa: E402

catalog.require_owned_environment()
store_fixture, wire_fixture = (Path(p).resolve() for p in sys.argv[1:3])
grants = Path(sys.argv[3]).read_text()
assert subprocess.run([store_fixture, "migrate", "seeded"], capture_output=True, text=True, timeout=30,
                      check=True).stdout == "migrated\n"
catalog.psql("ADMIN", "CREATE ROLE framework_signed_url LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_signed_url")
catalog.psql("MIGRATION", grants)
statements.enable("framework_signed_url")
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
base = dict(dbname="framework_test", user="framework_signed_url")
direct_uri = "postgresql:///?" + urlencode(dict(base, host=str(socket_dir)))
ack_uri = "postgresql:///?" + urlencode(dict(base, host=str(socket_dir.parent / "ack")))
env = dict(os.environ, OCAMLRUNPARAM="b", FRAMEWORK_TEST_SIGNED_URI=direct_uri,
           FRAMEWORK_TEST_SIGNED_ACK_URI=ack_uri)


def consume(digest, mode="consume"):
    result = subprocess.run([store_fixture, mode, "3", digest, "60"], env=env, capture_output=True,
                            text=True, timeout=30)
    assert result.returncode == 0, (mode, result.returncode, result.stdout, result.stderr)
    return result.stdout.strip()


def rows(digest):
    return catalog.psql("ADMIN", f"SELECT count(*) FROM fw_signed_url_consumed WHERE digest = repeat('{digest}',43)")


def occupied(slot):
    return catalog.psql("ADMIN", f"SELECT occupied FROM fw_signed_url_gate WHERE slot = {slot}")


def attempts(texts):
    """Consumption INSERT and COMMIT statements the runtime role sent in a window."""
    inserts, commits, _ = statements.attempts(texts)
    return inserts, commits


def withheld(gate, run, observe):
    """Run [run] while the gate withholds the first COMMIT acknowledgement; observe, then drop it."""
    gate.armed.set()
    with ThreadPoolExecutor(1) as pool:
        pending = pool.submit(run)
        try:
            if not gate.confirmed.wait(timeout=8):
                finished = pending.exception(timeout=0) if pending.done() else "still running"
                raise AssertionError(f"missing owned COMMIT witness: {finished}")
            observe()
        finally:
            gate.release.set()
        return pending.result(timeout=20)


# 1. Committed, acknowledgement lost: the application sees Commit_unknown once,
#    with exactly one consumption INSERT and one COMMIT, and the row persists.
L = "L"
before = occupied(3)
seen = {}
with owned_gate() as gate:
    outcome, texts = statements.texts(lambda: withheld(
        gate, lambda: consume(L * 43, "consume-proxy"),
        lambda: seen.update(rows=rows(L), occupied=occupied(3))))
assert gate.selected == 1 and gate.commits_seen == 1 and not gate.errors, (gate.selected, gate.errors)
assert outcome == "error:commit_unknown", outcome
assert attempts(texts) == (1, 1), attempts(texts)
# While the acknowledgement was held the database had already committed the row.
assert seen == dict(rows="1", occupied=str(int(before) + 1)), seen
assert rows(L) == "1" and occupied(3) == str(int(before) + 1)
# A fresh connection sees the row; the same digest is not re-admitted.
assert consume(L * 43) == "replayed"
assert rows(L) == "1" and occupied(3) == str(int(before) + 1)

# 2. Control: COMMIT itself fails on the server (a deferred check rejects the
#    row at commit time). Nothing is held by the gate, the transaction rolled
#    back, the application still reports Commit_unknown without retrying, and the
#    link remains admissible exactly once afterwards.
M = "M"
catalog.psql("ADMIN", """CREATE FUNCTION fixture_refuse_commit() RETURNS trigger LANGUAGE plpgsql AS
  $$BEGIN RAISE EXCEPTION 'fixture refuses commit'; END$$;
  CREATE CONSTRAINT TRIGGER fixture_refuse_commit AFTER INSERT ON fw_signed_url_consumed
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.digest = repeat('M',43))
  EXECUTE FUNCTION fixture_refuse_commit()""")
try:
    before = occupied(3)
    with owned_gate() as gate:
        gate.armed.set()
        outcome, texts = statements.texts(lambda: consume(M * 43, "consume-proxy"))
    assert gate.selected == 0 and gate.commits_seen == 0 and not gate.errors, (gate.selected, gate.errors)
    assert outcome == "error:commit_unknown", outcome
    assert attempts(texts) == (1, 1), attempts(texts)
    assert rows(M) == "0" and occupied(3) == before
finally:
    catalog.psql("ADMIN", "DROP TRIGGER fixture_refuse_commit ON fw_signed_url_consumed; "
                          "DROP FUNCTION fixture_refuse_commit()")
assert consume(M * 43) == "admitted"
assert consume(M * 43) == "replayed"
assert rows(M) == "1" and occupied(3) == str(int(before) + 1)

# 3. Over the real listener: the request whose consumption acknowledgement is
#    lost gets 503 and the handler does not run. The next presentation of the
#    same link, on a new connection, is refused as a replay, not re-admitted.
log_path = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) / "commit-unknown-wire.log"
os.environ["FRAMEWORK_TEST_SIGNED_URI"] = ack_uri
try:
    seen = {}
    with owned_gate(connections=2) as gate:
        with listener(wire_fixture, log_path) as (port, links):
            assert occupied(1) == "0"
            response, texts = statements.texts(lambda: withheld(
                gate, lambda: request(port, links["first"]),
                lambda: seen.update(rows=catalog.psql("ADMIN", "SELECT count(*) FROM fw_signed_url_consumed "
                                                               "WHERE slot = 1"), occupied=occupied(1))))
            code, _, body = response
            assert code == 503 and body == b"Service unavailable", (code, body)
            assert b"consumed" not in body
            assert attempts(texts) == (1, 1), attempts(texts)
            assert seen == dict(rows="1", occupied="1"), seen
            replay, texts = statements.texts(lambda: request(port, links["first"]))
            assert replay[0] == 403 and replay[2] != b"consumed", replay[0]
            assert attempts(texts)[0] == 0, texts
finally:
    os.environ["FRAMEWORK_TEST_SIGNED_URI"] = direct_uri
# The held acknowledgement and the replay's forwarded sweep/floor COMMIT.
assert gate.selected == 1 and gate.commits_seen == 2 and not gate.errors, (gate.selected, gate.errors)
assert catalog.psql("ADMIN", "SELECT count(*) FROM fw_signed_url_consumed WHERE slot = 1") == "1"
assert occupied(1) == "1"
records = log_path.read_bytes()
assert b"sig=" not in records and b"jti=" not in records

print("Single-use commit ambiguity: lost acknowledgement persisted once without admission or retry (503, then 403);"
      " commit-time rollback control left the link admissible once.")
