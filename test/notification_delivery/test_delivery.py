"""Worker fencing, retained notification evidence and historical report listeners."""
import json
import os
from contextlib import contextmanager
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
fixture, migrate, demo, queue_grants, event_grants, notice_grants = sys.argv[1:]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(statement):
    return psql("MIGRATION", statement)


def uri(role, host=socket):
    return "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user=role))


def command(action):
    role = "framework_maintenance" if action in ("prune", "legacy") else "framework_worker"
    return [fixture, action], dict(os.environ, FRAMEWORK_TEST_NOTICE_WORK_URI=uri(role))


def run(action):
    args, env = command(action)
    return subprocess.check_output(args, env=env, text=True, timeout=12).strip()


@contextmanager
def paused_worker(action, ready):
    args, env = command(action)
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0] and child.stdout.readline().strip() == ready
            yield child
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def report(operation):
    return json.loads(subprocess.check_output(
        [demo, operation, "--event-id", "c"*24, "--mode", "summary", "--json"],
        env=dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri("framework_producer")),
        text=True, timeout=12))["data"]


subprocess.check_call([migrate], stdout=subprocess.DEVNULL)
for role in ("framework_producer", "framework_worker", "framework_maintenance", "framework_notice_app"):
    psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for path in (queue_grants, event_grants, notice_grants):
    sql(Path(path).read_text())
for role in ("framework_worker", "framework_maintenance"):
    for column in ("recipient_id", "public_id", "request_id"):
        assert sql(f"SELECT has_column_privilege('{role}','fw_notice_inbox','{column}','SELECT')") == "f"
account = int(sql("""INSERT INTO fw_accounts(email_key,verifier,active,generation,credential_revision,lock_slot)
                     VALUES('notice@example.test','test-only',true,1,1,0) RETURNING id"""))
key = "event:" + "a"*24 + "00"


def seed():
    sql("""DELETE FROM fw_event_receipts; DELETE FROM demo_report_index; DELETE FROM demo_report_audit;
           DELETE FROM fw_notice_inbox; DELETE FROM demo_report_requests; DELETE FROM fw_event_deliveries;
           DELETE FROM fw_event_occurrences; DELETE FROM fw_jobs;
           UPDATE fw_job_gate SET physical=1,floor_ms=0; UPDATE fw_event_gate SET retained=1""")
    occurrence = int(sql("""INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
                            VALUES(repeat('a',24),'demo.account_notice_requested',1,'summary_ready',1,1) RETURNING id"""))
    job = int(sql(f"""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
                     VALUES('{key}','demo.deliver_inbox_notice',1,'summary_ready',true,0,0,0,0,0,0) RETURNING id"""))
    delivery = int(sql(f"""INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,
                      job_name,job_version,op_key,original_job_id)
                      VALUES({occurrence},0,0,'demo.deliver_inbox_notice',1,'demo.deliver_inbox_notice',1,
                             '{key}',{job}) RETURNING id"""))
    sql(f"""INSERT INTO fw_notice_inbox(recipient_id,occurrence_id,delivery_id,request_id,public_id,content)
            VALUES({account},{occurrence},{delivery},repeat('d',32),repeat('A',43),'summary_ready')""")
    return occurrence, job, delivery


def effects():
    return sql("""SELECT count(delivered_ms),count(read_ms),(SELECT count(*) FROM fw_event_receipts)
                  FROM fw_notice_inbox""")


def proof():
    return sql("""SELECT n.id,n.recipient_id,n.occurrence_id,n.delivery_id,n.public_id,n.request_id,
                         n.content,n.delivered_ms,n.read_ms,r.id
                  FROM fw_notice_inbox n JOIN fw_event_receipts r ON r.delivery_id=n.delivery_id""")


def expire(job):
    sql(f"UPDATE fw_jobs SET floor_ms=999,next_ms=1000 WHERE id={job}")


def due():
    sql("UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE NOT active")


# A mixed registry can run both report effects while the notice's first owner
# has committed its receipt but has not settled its lease.
occurrence, job, delivery = seed()
with paused_worker("hold", "effect"):
    assert effects() == "1|0|1"
    sql("UPDATE fw_notice_inbox SET read_ms=delivered_ms WHERE delivered_ms IS NOT NULL")
    prior = proof()
    assert report("event:publish")["status"] == "committed"
    assert run("index") == run("audit") == "done"
expire(job)
assert run("work") == "done" and proof() == prior
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE id={job}") == "2|2"
assert all(row["receipt_present"] for row in report("event:status")["deliveries"])
due()
assert run("legacy") == "0 blocked"
sql("REVOKE DELETE ON fw_jobs FROM framework_maintenance")
assert run("prune") == "0 unavailable"
assert sql("SELECT count(pruned_job_id) FROM fw_event_deliveries") == "0"
sql("GRANT DELETE ON fw_jobs TO framework_maintenance")
assert run("prune") == "3 empty" and proof() == prior and effects() == "1|1|3"
assert sql("SELECT physical FROM fw_job_gate") == "0"
assert sql("SELECT bool_and(pruned_job_id=original_job_id) FROM fw_event_deliveries") == "t"
assert all(row["phase"] == "pruned" and row["receipt_present"] for row in report("event:status")["deliveries"])

# A revoked insert occurs after the attempted delivery update. Both changes
# roll back. Recovery uses the next valid lease.
occurrence, job, delivery = seed()
sql("REVOKE INSERT(delivery_id) ON fw_event_receipts FROM framework_worker")
assert run("work") == "unavailable" and effects() == "0|0|0"
sql("GRANT INSERT(delivery_id) ON fw_event_receipts TO framework_worker")
expire(job)
assert run("work") == "done" and effects() == "1|0|1"

# Drop the reply to the effect COMMIT itself, after the claim has already
# been acknowledged. Reconciliation sees the original pair before redelivery.
occurrence, job, delivery = seed()
with owned_gate() as gate:
    args, env = command("wait")
    env["FRAMEWORK_TEST_NOTICE_WORK_URI"] = uri("framework_worker", Path(socket).parent / "ack")
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env) as worker:
        try:
            assert select.select([worker.stdout], [], [], 8)[0] and worker.stdout.readline().strip() == "claimed"
            gate.armed.set()
            worker.stdin.write("resume\n")
            worker.stdin.flush()
            assert gate.confirmed.wait(timeout=6)
            assert effects() == "1|0|1"
            snapshot = proof()
        finally:
            gate.release.set()
        out, _ = worker.communicate(timeout=8)
        assert worker.returncode == 0 and out.strip() == "unknown"
assert gate.selected == 1 and not gate.errors
expire(job)
assert run("work") == "done" and proof() == snapshot

# A stale owner cannot perform or settle after a newer generation has won.
occurrence, job, delivery = seed()
with paused_worker("wait", "claimed") as stale:
    expire(job)
    assert run("work") == "done"
    snapshot = proof()
    out, _ = stale.communicate("resume\n", timeout=8)
    assert stale.returncode == 0 and out.strip() == "lost" and proof() == snapshot

# Hold the inbox row until the original lease expires. The worker acquired
# the job lock first, then waited on the immutable association before effect.
occurrence, job, delivery = seed()
with paused_worker("wait", "claimed") as worker:
    pg = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    with subprocess.Popen(pg, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
        locker.stdin.write("BEGIN; SELECT pg_backend_pid() FROM fw_notice_inbox FOR UPDATE;\n")
        locker.stdin.flush()
        locker_pid = int(locker.stdout.readline())
        sql(f"""UPDATE fw_jobs SET floor_ms=t.now,next_ms=t.now+2200 FROM
                (SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS now) t WHERE id={job}""")
        worker.stdin.write("resume\n")
        worker.stdin.flush()
        try:
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                if psql("ADMIN", f"""SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_worker'
                                    AND {locker_pid}=ANY(pg_blocking_pids(pid)))""") == "t":
                    break
                time.sleep(.02)
            else:
                raise AssertionError("worker did not wait on the target inbox row")
            while sql(f"SELECT floor(extract(epoch FROM clock_timestamp())*1000)>=next_ms FROM fw_jobs WHERE id={job}") != "t":
                if time.monotonic() > deadline:
                    raise AssertionError("lease deadline did not elapse")
                time.sleep(.04)
        finally:
            locker.communicate("ROLLBACK;\n", timeout=5)
        out, _ = worker.communicate(timeout=8)
        assert worker.returncode == 0 and out.strip() == "lost" and effects() == "0|0|0"
assert run("work") == "done" and effects() == "1|0|1"

occurrence, job, delivery = seed()
changes = [
    ("UPDATE fw_event_occurrences SET event_name='demo.report_requested'",
     "UPDATE fw_event_occurrences SET event_name='demo.account_notice_requested'"),
    ("UPDATE fw_event_occurrences SET plan_count=2", "UPDATE fw_event_occurrences SET plan_count=1"),
    ("UPDATE fw_event_occurrences SET event_key=repeat('b',24)",
     "UPDATE fw_event_occurrences SET event_key=repeat('a',24)"),
    ("UPDATE fw_event_deliveries SET op_key=repeat('c',32)", f"UPDATE fw_event_deliveries SET op_key='{key}'"),
    ("UPDATE fw_event_deliveries SET pruned_job_id=original_job_id", "UPDATE fw_event_deliveries SET pruned_job_id=NULL"),
    ("UPDATE fw_event_deliveries SET ordinal=3", "UPDATE fw_event_deliveries SET ordinal=0"),
    ("UPDATE fw_event_deliveries SET original_job_id=original_job_id+1000",
     f"UPDATE fw_event_deliveries SET original_job_id={job}"),
    ("UPDATE fw_event_deliveries SET listener_version=2", "UPDATE fw_event_deliveries SET listener_version=1"),
    ("UPDATE fw_notice_inbox SET content='announcement_available'", "UPDATE fw_notice_inbox SET content='summary_ready'"),
    ("UPDATE fw_jobs SET payload='announcement_available'", "UPDATE fw_jobs SET payload='summary_ready'"),
    ("UPDATE fw_notice_inbox SET read_ms=1", "UPDATE fw_notice_inbox SET read_ms=NULL"),
    ("UPDATE fw_notice_inbox SET delivered_ms=2", "UPDATE fw_notice_inbox SET delivered_ms=NULL"),
    ("INSERT INTO fw_event_receipts(delivery_id) SELECT id FROM fw_event_deliveries", "DELETE FROM fw_event_receipts"),
    ("INSERT INTO demo_report_requests(occurrence_id) SELECT id FROM fw_event_occurrences", "DELETE FROM demo_report_requests"),
]
for change, restore in changes:
    snapshot = "SELECT count(delivered_ms),count(read_ms),(SELECT count(*) FROM fw_event_receipts) FROM fw_notice_inbox"
    before = sql(change + "; " + snapshot)
    assert run("work") == "mismatch" and effects() == before, change
    sql(restore + "; UPDATE fw_jobs SET state=0,active=true,attempt=0,next_ms=0,floor_ms=0,reason=0")

# A legacy report projection referencing this notice delivery cannot supply its
# evidence. The report's request belongs to a different, valid occurrence.
occurrence, job, delivery = seed()
report("event:publish")
sql(f"INSERT INTO demo_report_index(delivery_id,report_id) SELECT {delivery},id FROM demo_report_requests")
assert run("work") == "mismatch" and effects() == "0|0|0"

occurrence, job, delivery = seed()
assert run("work") == "done"
sql("DELETE FROM fw_event_receipts")
due()
assert run("prune") == "0 repair" and sql("SELECT physical FROM fw_job_gate") == "1"
assert sql("SELECT count(pruned_job_id) FROM fw_event_deliveries") == "0"
print("Notification lease fencing, crash redelivery, atomic inbox/receipt, retained read state and report v1 verified")
