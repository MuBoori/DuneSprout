"""Check the compiled notification schema and its effective PostgreSQL privileges."""
import base64
import hashlib
import os
import time
import select
from pathlib import Path
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment, install_accounts

require_owned_environment()
migrate, grants = sys.argv[1:3]
checksum = subprocess.check_output([migrate], text=True, timeout=20).strip()
assert re.fullmatch("[a-f0-9]{64}", checksum)
assert subprocess.check_output([migrate], text=True, timeout=20).strip() == checksum


def sql(role, statement, error=None):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-v", "VERBOSITY=sqlstate", "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-U", role,
                             "-d", "framework_test"], input=statement, text=True, capture_output=True, timeout=10)
    if error:
        assert result.returncode and error in result.stderr, (role, error, result.stderr)
    else:
        assert result.returncode == 0, (role, result.stderr)
    return result.stdout.strip()


admin, owner = "framework_admin", "framework_migrator"
app, worker, maintenance = "framework_notice_app", "framework_worker", "framework_maintenance"
for role in (app, worker, maintenance):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(owner, Path(grants).read_text())
sql(owner, """INSERT INTO fw_accounts(email_key,verifier,active,generation,credential_revision,lock_slot)
 SELECT 'fixture'||i||'@example.test','test-only',true,1,1,0 FROM generate_series(1,2) i;
 INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
 SELECT lpad(i::text,24,'0'),'demo.account_notice_requested',1,'summary_ready',1,1 FROM generate_series(1,5) i;
 INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,op_key,original_job_id)
 SELECT id,0,0,'demo.deliver_inbox_notice',1,'demo.deliver_inbox_notice',1,'event:'||event_key||'00',id+20000 FROM fw_event_occurrences;""")


def insert(recipient, occurrence, delivery, request, public):
    return ("INSERT INTO fw_notice_inbox(recipient_id,occurrence_id,delivery_id,request_id,public_id,content) "
            f"VALUES ({recipient},{occurrence},{delivery},'{request}','{public}','summary_ready')")


req = "1" * 32
first, second = "A" * 43, "B" * 42 + "A"
sql(app, insert(1, 1, 1, req, first))
sql(app, insert(2, 2, 2, req, second))
sql(app, insert(1, 3, 3, req, "C"*42+"A"), "23505")
sql(app, insert(1, 3, 3, "2"*32, first), "23505")
sql(app, insert(1, 1, 3, "2"*32, "C"*42+"A"), "23505")
sql(app, insert(1, 3, 1, "2"*32, "C"*42+"A"), "23505")
sql(app, insert(99, 3, 3, "2"*32, "C"*42+"A"), "23503")
sql(app, insert(1, 99, 3, "2"*32, "C"*42+"A"), "23503")
sql(app, insert(1, 3, 99, "2"*32, "C"*42+"A"), "23503")
sql(app, insert(1, 3, 3, "2"*32, "C"*44), "23514")
assert sql(app, "SELECT delivered_ms IS NULL AND read_ms IS NULL FROM fw_notice_inbox ORDER BY id") == "t\nt"
sql(worker, "UPDATE fw_notice_inbox SET delivered_ms=5 WHERE id=1")
sql(app, "UPDATE fw_notice_inbox SET read_ms=6 WHERE id=1")
sql(app, "UPDATE fw_notice_inbox SET read_ms=-1 WHERE id=1", "23514")
sql(worker, "UPDATE fw_notice_inbox SET delivered_ms=253402300800000 WHERE id=1", "23514")
for role in (app, worker, maintenance):
    sql(role, "UPDATE fw_notice_inbox SET recipient_id=2 WHERE id=1", "42501")
    sql(role, "DELETE FROM fw_notice_inbox", "42501")
for role in (app, maintenance):
    sql(role, "UPDATE fw_notice_inbox SET delivered_ms=7 WHERE id=1", "42501")
for role in (worker, maintenance):
    sql(role, "UPDATE fw_notice_inbox SET read_ms=9 WHERE id=1", "42501")
    sql(role, "SELECT recipient_id,public_id,request_id FROM fw_notice_inbox", "42501")
for role in (app, worker, maintenance):
    sql(role, "SELECT email_key,verifier FROM fw_accounts", "42501")
assert sql(maintenance, "SELECT delivered_ms,read_ms FROM fw_notice_inbox WHERE id=1") == "5|6"
print("Notification migration, owner-scoped uniqueness, foreign keys, nullable timestamps and role grants verified")

fixture = sys.argv[3]
database = "postgresql:///?" + urlencode({"host": os.environ["FRAMEWORK_TEST_SOCKET"], "dbname": "framework_test", "user": app})


def run(*args):
    return subprocess.check_output([fixture, *map(str, args)], env=dict(os.environ, FW_TEST_NOTICE_URI=database),
                                   text=True, timeout=10).strip()


third, fourth, fifth = [c*42+"A" for c in "CDE"]
for delivery, public in [(3, third), (4, fourth), (5, fifth)]:
    sql(app, insert(1, delivery, delivery, str(delivery)*32, public))
sql(owner, "INSERT INTO fw_event_receipts(delivery_id) VALUES(1),(2),(3),(4)")
sql(worker, "UPDATE fw_notice_inbox SET delivered_ms=5 WHERE delivery_id IN (2,3,4)")
assert run("get", 1, first) == "summary_ready/read"
assert run("get", 1, second) == run("get", 1, fifth) == "absent"
assert run("mark", 1, second) == run("mark", 1, fifth) == "ok"
assert run("get", 2, second) == "summary_ready/unread"
assert run("list", 1, "unread", "-", 1) == fourth+"|"+fourth
assert run("list", 1, "unread", fourth, 1) == third+"|end"
assert run("list", 1, "all", second, 16) == run("list", 1, "all", fifth, 16) == "|end"
assert run("list", 1, "read", "-", 16) == first+"|end"
assert run("list", 1, "all", "-", 17) == "indeterminate"
with ThreadPoolExecutor(2) as clients:
    assert list(clients.map(lambda _: run("mark", 1, third), range(2))) == ["ok", "ok"]
before = sql(app, f"SELECT read_ms FROM fw_notice_inbox WHERE public_id='{third}'")
assert int(before) >= 5 and run("mark", 1, third) == "ok"
assert sql(app, f"SELECT read_ms FROM fw_notice_inbox WHERE public_id='{third}'") == before
assert run("list", 1, "read", "-", 16) == third+","+first+"|end"
sql(owner, "DELETE FROM fw_event_receipts WHERE delivery_id=4")
assert run("get", 1, fourth) == run("list", 1, "all", "-", 16) == "indeterminate"
assert run("get", 2, fourth) == "absent"
print("Recipient-scoped lookup, unread/read pages, foreign IDs and cursors, concurrent marks and missing receipt verified")

sql(owner, "INSERT INTO fw_event_receipts(delivery_id) VALUES (4)")
# A valid receipt belongs to this delivery but its occurrence no longer matches the notice.
sql(owner, "UPDATE fw_event_deliveries SET occurrence_id=5, slot=1, ordinal=1 WHERE id=4")
assert run("get", 1, fourth) == "indeterminate"
sql(owner, "UPDATE fw_event_deliveries SET occurrence_id=4, slot=0, ordinal=0 WHERE id=4")
sql(owner, "UPDATE fw_event_occurrences SET payload='announcement_available' WHERE id=4")
assert run("get", 1, fourth) == "indeterminate"

install_accounts()
# These tokens exist only in this disposable cluster and child process environment.
def session(account_id):
    values = [os.urandom(32), os.urandom(32)]
    def wire(raw):
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")
    def digest(brand, raw):
        purpose = ("framework.accounts."+brand+".v1").encode()
        return wire(hashlib.sha256(b"framework/token/v1/"+bytes([len(purpose)])+purpose+raw).digest())
    now = "(extract(epoch from clock_timestamp())*1000)::bigint"
    sql(owner, f"""INSERT INTO fw_sessions(session_digest,csrf_digest,account_id,generation,revision,opened_ms,
        observed_ms,idle_end_ms,absolute_end_ms) SELECT '{digest("session",values[0])}','{digest("csrf",values[1])}',
        {account_id},1,1,t,t,t+900000,t+28800000 FROM (SELECT {now} AS t) AS clock;
        UPDATE fw_session_gate SET physical=(SELECT count(*) FROM fw_sessions)""")
    return dict(os.environ, FW_TEST_NOTICE_URI=database, FW_FIXTURE_SESSION=wire(values[0]), FW_FIXTURE_CSRF=wire(values[1]))


alice, bob = session(1), session(2)
recipient = sys.argv[4]
def auth(env, action, public, *fields):
    completed = subprocess.run([recipient, action, public, *fields], env=env, capture_output=True, text=True, timeout=20)
    assert completed.returncode == 0 and not completed.stderr, (completed.returncode, completed.stderr)
    return completed.stdout.strip()


# Establish an empty, independently owned target. The fixture sends only a
# callback sentinel and never copies account/session tables or bearer values.
other_db = "recipient_empty"
sql(admin, f"CREATE DATABASE {other_db} OWNER {owner}")
sql(admin, f"REVOKE ALL ON DATABASE {other_db} FROM PUBLIC; GRANT CONNECT ON DATABASE {other_db} TO {app}")
wrong_target = "postgresql:///?" + urlencode(dict(
    host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname=other_db, user=app))
def target_sessions():
    return sql(admin, f"SELECT sessions FROM pg_stat_database WHERE datname='{other_db}'")
before_target = target_sessions()
for mode in ("target-read", "target-post-read", "target-change"):
    assert auth(alice, mode, first) == "303 callback", "matching recipient target did not reach the callback"
    assert auth(dict(alice, FW_TEST_NOTICE_URI=wrong_target), mode, first) == "403 no-authority", (
        "recipient grant admitted a mismatched database target")
assert target_sessions() == before_target == "0"
print("Reader, validated POST reader and change grants refused an empty second database before checkout or callback.")

# Restore the previous fixture's intentional evidence damage.
sql(owner, "UPDATE fw_event_occurrences SET payload='summary_ready' WHERE id=4")
assert auth(alice, "escape", first) == "303 read"
assert auth(alice, "get", second) == "303 absent"
assert auth(bob, "get", second) == "303 unread"
assert auth(alice, "mark", second) == "303 ok"
assert auth(bob, "get", second) == "303 unread"
assert auth(bob, "mark", second) == "303 ok"
for operation in ["foreign-origin", "bad-csrf", "get-change"]:
    assert auth(alice, operation, fourth) == "403 no-authority"
assert auth(alice, "unverified", fourth) == "303 closed"
assert auth(alice, "get", fourth) == "303 unread"


def parked(action, while_parked):
    with subprocess.Popen([recipient, action, fourth], env=alice, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout], [], [], 6)[0], "recipient fixture did not reach authorization barrier"
            assert child.stdout.readline() == "READY\n"
            while_parked()
            out, err = child.communicate("CONTINUE\n", timeout=8)
            assert (child.returncode, err, out.strip()) == (0, "", "303 denied"), (child.returncode, err, out)
        finally:
            if child.poll() is None:
                child.kill()


parked("park", lambda: sql(owner, "UPDATE fw_accounts SET active=false WHERE id=1"))
assert sql(owner, "SELECT read_ms IS NULL FROM fw_notice_inbox WHERE delivery_id=4") == "t"
sql(owner, "UPDATE fw_accounts SET active=true WHERE id=1")
parked("park", lambda: sql(owner, "UPDATE fw_accounts SET generation=2 WHERE id=1"))
sql(owner, "UPDATE fw_accounts SET generation=1 WHERE id=1")
for mutation in ("UPDATE fw_accounts SET generation=2", "UPDATE fw_sessions SET revision=2",
                 "UPDATE fw_sessions SET account_id=2", "UPDATE fw_sessions SET idle_end_ms=1",
                 "DELETE FROM fw_sessions", "UPDATE fw_session_gate SET physical=0"):
    sql(app, mutation, "42501")
# Two independently authenticated recipients can reuse a request key. All
# public IDs are issued by the crypto runtime, distinct from private event keys.
def publication(env, action, key, content="summary_ready"):
    return auth(env, action, first, key, content).removeprefix("303 ")


key = "e"*32
assert publication(alice, "publication", key) == "absent"
with ThreadPoolExecutor(2) as clients:
    ids = list(clients.map(lambda _: publication(alice, "publish", key), range(2)))
assert len(set(ids)) == 1 and re.fullmatch(r"[A-Za-z0-9_-]{43}", ids[0]), ids
assert publication(alice, "publication", key) == ids[0]
assert publication(alice, "publish", key, "announcement_available") == "conflict"
assert publication(bob, "publication", key) == "absent"
bob_id = publication(bob, "publish", key, "announcement_available")
assert re.fullmatch(r"[A-Za-z0-9_-]{43}", bob_id) and bob_id != ids[0]
assert auth(alice, "get", ids[0]) == "303 absent"
assert auth(alice, "mark", ids[0]) == "303 ok"
assert sql(owner, f"SELECT count(*) FROM fw_notice_inbox WHERE request_id='{key}'") == "2"
assert sql(owner, "SELECT count(*) FROM fw_jobs WHERE job_name='demo.deliver_inbox_notice'") == "2"
assert sql(owner, "SELECT physical FROM fw_job_gate") == sql(owner, "SELECT retained FROM fw_event_gate") == "2"
assert sql(owner, f"SELECT count(DISTINCT o.event_key) FROM fw_event_occurrences o JOIN fw_notice_inbox i "
    f"ON i.occurrence_id=o.id WHERE i.request_id='{key}' AND o.event_key ~ '^[a-f0-9]{{24}}$'") == "2"
# A matching receipt without a confirmed projection must fail observation before
# reporting either the accepted ID or a conflict.
own = f"(SELECT delivery_id FROM fw_notice_inbox WHERE recipient_id=1 AND request_id='{key}')"
sql(owner, f"INSERT INTO fw_event_receipts(delivery_id) VALUES ({own})")
assert publication(alice, "publication", key) == publication(alice, "publish", key, "announcement_available") == "indeterminate"
sql(owner, f"DELETE FROM fw_event_receipts WHERE delivery_id={own}")
# The notice app has one connection, distinct from the account preflight pool.
# Block batch admission after its owner lookup committed, then withhold the
# acknowledgement of the actual insert transaction.
key_lost = "f"*32
def proxied(user):
    return "postgresql:///?" + urlencode({"host": str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"),
                                         "dbname": "framework_test", "user": user})
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h",
        os.environ["FRAMEWORK_TEST_SOCKET"], "-U", owner, "-d", "framework_test"]
with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
    blocker.stdin.write("BEGIN; SELECT pg_backend_pid() FROM fw_job_gate FOR UPDATE;\n")
    blocker.stdin.flush()
    pid = int(blocker.stdout.readline())
    with owned_gate(connections=2) as gate, ThreadPoolExecutor(1) as client:
        send = client.submit(publication, dict(bob, FW_TEST_NOTICE_URI=proxied(app), FW_TEST_ACCOUNT_PROXY_URI=proxied("framework_account")), "publish", key_lost)
        try:
            deadline = time.monotonic()+4
            while sql(admin, f"SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename='{app}' "
                       f"AND {pid}=ANY(pg_blocking_pids(pid)))") != "t":
                assert time.monotonic()<deadline and not send.done(), "publisher did not reach admission"
                time.sleep(.01)
            gate.armed.set()
            blocker.stdin.write("ROLLBACK;\n")
            blocker.stdin.flush()
            assert gate.confirmed.wait(timeout=4)
            recovered = publication(bob, "publication", key_lost)
            assert re.fullmatch(r"[A-Za-z0-9_-]{43}", recovered)
        finally:
            gate.release.set()
        assert send.result() == "commit_unknown"
        assert gate.selected == 1 and not gate.errors
    blocker.communicate(timeout=4)
assert publication(bob, "publish", key_lost) == recovered
# Fill this owner's retained capacity up to its last free slot. Pending intents
# count, and the winner and existing duplicate remain observable when full.
owned = int(sql(owner, "SELECT count(*) FROM fw_notice_inbox WHERE recipient_id=1"))
sql(owner, f"""WITH occurrences AS (
    INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
    SELECT 'ff'||lpad(to_hex(i),22,'0'),'demo.account_notice_requested',1,'summary_ready',1,1
    FROM generate_series(1,{63-owned}) i RETURNING id,event_key
  ), deliveries AS (
    INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,op_key,original_job_id)
    SELECT id,0,0,'demo.deliver_inbox_notice',1,'demo.deliver_inbox_notice',1,'event:'||event_key||'00',id+10000
    FROM occurrences RETURNING id,occurrence_id)
  INSERT INTO fw_notice_inbox(recipient_id,occurrence_id,delivery_id,request_id,public_id,content)
  SELECT 1,occurrence_id,id,lpad(to_hex(id),32,'0'),lpad(to_hex(id),42,'0')||'A','summary_ready' FROM deliveries""")
with ThreadPoolExecutor(2) as clients:
    competing = list(clients.map(lambda c: publication(alice, "publish", c*32), "bc"))
assert competing.count("full") == 1 and sum(bool(re.fullmatch(r"[A-Za-z0-9_-]{43}", p)) for p in competing) == 1, competing
assert sql(owner, "SELECT count(*) FROM fw_notice_inbox WHERE recipient_id=1") == "64"
assert publication(alice, "publish", key) == ids[0]
print("Atomic typed publication, owner-scoped duplicates, conflicts, retained capacity, receipt consistency and concurrent winner verified")

sql(owner, """UPDATE fw_sessions SET idle_end_ms=t+3000,absolute_end_ms=t+3000 FROM
    (SELECT (extract(epoch from clock_timestamp())*1000)::bigint t) clock WHERE account_id=1""")
# The callback records an own read but intentionally parks before returning.
# Let database time pass the absolute bound before the final check.
def await_expiry():
    deadline = time.monotonic()+5
    while sql(owner, "SELECT absolute_end_ms <= extract(epoch from clock_timestamp())*1000 FROM fw_sessions WHERE account_id=1") != "t":
        assert time.monotonic() < deadline
        time.sleep(.03)


parked("late", await_expiry)
assert sql(owner, "SELECT read_ms IS NULL FROM fw_notice_inbox WHERE delivery_id=4") == "t"
assert auth(alice, "get", fourth) == "403 no-authority"
print("Account-bound inbox, CSRF-only mark, foreign owner, scope closure, role isolation and expiry rollback verified")
