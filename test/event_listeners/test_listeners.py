"""Listener-specific durable evidence, corruption refusal, recovery and retention."""
from pathlib import Path
import os
import select
import subprocess
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import cli, psql, require_owned_environment

fixture, observer, demo, queue_grants, event_grants = sys.argv[1:]
require_owned_environment()
cli("migrate", executable=demo)
psql("ADMIN", """CREATE ROLE framework_worker LOGIN; CREATE ROLE framework_producer LOGIN;
    CREATE ROLE framework_maintenance LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_worker,framework_producer,framework_maintenance""")
sql = lambda statement: psql("MIGRATION", statement)
sql(Path(queue_grants).read_text())
sql(Path(event_grants).read_text())
event = "a" * 24


def run(*args):
    result = subprocess.run([fixture, *args], capture_output=True, text=True, timeout=8)
    assert result.returncode == 0 and not result.stderr, (args, result.returncode)
    return result.stdout.strip()


def observation(delivery):
    return subprocess.check_output([observer, str(delivery)], text=True, timeout=8).strip()


def reset():
    sql("""TRUNCATE fw_notice_inbox,fw_jobs,fw_event_occurrences,demo_report_requests,fw_event_deliveries,
        fw_event_receipts,demo_report_index,demo_report_audit;
        UPDATE fw_job_gate SET physical=2,floor_ms=0; UPDATE fw_event_gate SET retained=1;""")
    occurrence = int(sql(f"""INSERT INTO fw_event_occurrences(event_key,event_name,event_version,
        payload,plan_version,plan_count) VALUES ('{event}','demo.report_requested',1,'summary',1,2) RETURNING id"""))
    report = int(sql(f"INSERT INTO demo_report_requests(occurrence_id) VALUES ({occurrence}) RETURNING id"))
    jobs, deliveries = [], []
    for slot, name in enumerate(["demo.index_report", "demo.audit_report"]):
        key = f"event:{event}{slot:02x}"
        job = int(sql(f"""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,
            attempt,next_ms,floor_ms,reason,lock_slot)
            VALUES ('{key}','{name}',1,'summary',true,0,0,0,0,0,0) RETURNING id"""))
        delivery = int(sql(f"""INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,
          listener_version,job_name,job_version,op_key,original_job_id)
          VALUES ({occurrence},{slot},{slot},'{name}',1,'{name}',1,'{key}',{job}) RETURNING id"""))
        jobs.append(job)
        deliveries.append(delivery)
    return occurrence, report, jobs, deliveries


def count(table):
    return int(sql(f"SELECT count(*) FROM {table}"))


def counts():
    return tuple(count(name) for name in ["demo_report_index", "demo_report_audit", "fw_event_receipts"])


def expire(job):
    sql(f"UPDATE fw_jobs SET next_ms=1000,floor_ms=999 WHERE id={job}")


def due():
    sql("UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE NOT active")


def links(table):
    return sql(f"SELECT delivery_id,report_id FROM {table} ORDER BY delivery_id")


def state(job):
    return sql(f"SELECT state,attempt,reason FROM fw_jobs WHERE id={job}")


# Crash between confirmed effect and settlement, recover under a new generation
# and confirm that neither the original projection nor its receipt was replaced.
occ, report, jobs, dl = reset()
with subprocess.Popen([fixture, "hold", "index"], stdout=subprocess.PIPE) as original:
    try:
        assert select.select([original.stdout], [], [], 8)[0]
        assert original.stdout.readline() == b"EFFECT\n"
        assert counts() == (1, 0, 1) and state(jobs[0]) == "1|1|0"
        original_ids = sql(f"""SELECT i.id,r.id FROM demo_report_index i JOIN fw_event_receipts r
                           ON r.delivery_id=i.delivery_id WHERE i.delivery_id={dl[0]}""")
        assert run("work", "audit") == "DONE" and counts() == (1, 1, 2)
    finally:
        original.kill()
        original.wait(timeout=3)
expire(jobs[0])
assert run("work", "index") == "DONE" and state(jobs[0]) == "2|2|0"
assert sql(f"""SELECT i.id,r.id FROM demo_report_index i JOIN fw_event_receipts r
             ON r.delivery_id=i.delivery_id WHERE i.delivery_id={dl[0]}""") == original_ids
assert links("demo_report_index") == f"{dl[0]}|{report}" and links("demo_report_audit") == f"{dl[1]}|{report}"
due()
assert run("blocked") == "0 BLOCKED" and count("fw_jobs") == 2
assert run("prune") == "2 LIMIT" and run("prune") == "0 EMPTY"
assert sql("SELECT bool_and(pruned_job_id=original_job_id) FROM fw_event_deliveries") == "t"
assert counts() == (1, 1, 2) and count("fw_jobs") == 0 and count("fw_event_occurrences") == 1
assert sql("SELECT physical FROM fw_job_gate") == "0" and sql("SELECT retained FROM fw_event_gate") == "1"
assert observation(dl[0]) == observation(dl[1]) == "PRESENT"

# An exhausted listener neither blocks nor supplies another listener's effect.
occ, report, jobs, dl = reset()
for _ in range(3):
    assert run("claim", "index") == "CLAIM"
    expire(jobs[0])
assert run("claim", "index") == "TERMINAL" and state(jobs[0]) == "3|3|2"
assert run("work", "audit") == "DONE" and counts() == (0, 1, 1)
due()
assert run("prune") == "2 LIMIT" and counts() == (0, 1, 1)
assert observation(dl[0]) == "ABSENT" and observation(dl[1]) == "PRESENT"

# The second reviewed enum value runs through both adapters unchanged.
occ, report, jobs, dl = reset()
sql("UPDATE fw_event_occurrences SET payload='count'; UPDATE fw_jobs SET payload='count'")
assert run("work", "index") == run("work", "audit") == "DONE" and counts() == (1, 1, 2)

# A valid event key for another slot cannot authorize this compiled job.
occ, report, jobs, dl = reset()
sql(f"UPDATE fw_jobs SET op_key='event:'||repeat('b',24)||'01' WHERE id={jobs[0]}")
assert run("work", "index") == "REPAIR" and state(jobs[0]) == "0|0|0"
assert run("work", "audit") == "DONE" and counts() == (0, 1, 1)


# Each case disturbs exactly one piece of the immutable plan/domain link, or
# introduces a receipt/projection inconsistency. The matching worker must
# refuse without attempting a repair or creating the absent counterpart.
changes = [
    "UPDATE fw_event_occurrences SET event_name='wrong'",
    "UPDATE fw_event_occurrences SET event_version=2",
    "UPDATE fw_event_occurrences SET event_key=repeat('b',24)",
    "UPDATE fw_event_occurrences SET plan_version=2",
    "UPDATE fw_event_occurrences SET plan_count=1",
    "UPDATE fw_event_occurrences SET payload='count'",
    "UPDATE fw_event_deliveries SET ordinal=3 WHERE slot=0",
    "UPDATE fw_event_deliveries SET listener_version=2 WHERE slot=0",
    "UPDATE fw_event_deliveries SET listener_name='demo.audit_report' WHERE slot=0",
    "UPDATE fw_event_deliveries SET job_version=2 WHERE slot=0",
    "UPDATE fw_event_deliveries SET job_name='demo.audit_report' WHERE slot=0",
    "UPDATE fw_event_deliveries SET op_key=repeat('b',32) WHERE slot=0",
    "UPDATE fw_event_deliveries SET original_job_id=original_job_id+1000 WHERE slot=0",
    "UPDATE fw_event_deliveries SET pruned_job_id=original_job_id WHERE slot=0",
    "DELETE FROM fw_event_deliveries WHERE slot=1",
    "DELETE FROM demo_report_requests",
    "INSERT INTO fw_event_receipts(delivery_id) SELECT id FROM fw_event_deliveries WHERE slot=0",
    """INSERT INTO demo_report_index(delivery_id,report_id)
       SELECT d.id,r.id FROM fw_event_deliveries d,demo_report_requests r WHERE d.slot=0""",
    """INSERT INTO demo_report_audit(delivery_id,report_id)
       SELECT d.id,r.id FROM fw_event_deliveries d,demo_report_requests r WHERE d.slot=0;
       INSERT INTO fw_event_receipts(delivery_id) SELECT id FROM fw_event_deliveries WHERE slot=0""",
]
for change in changes:
    occ, report, jobs, dl = reset()
    sql(change)
    prior = counts()
    assert run("work", "index") == "MISMATCH" and counts() == prior
    assert state(jobs[0]) == "1|1|0" and state(jobs[1]) == "0|0|0"

# A projection for this delivery but a different report cannot authorize repair.
occ, report, jobs, dl = reset()
other = int(sql("""INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
               VALUES (repeat('b',24),'demo.report_requested',1,'count',1,2) RETURNING id"""))
report2 = int(sql(f"INSERT INTO demo_report_requests(occurrence_id) VALUES({other}) RETURNING id"))
sql(f"""INSERT INTO demo_report_index(delivery_id,report_id) VALUES({dl[0]},{report2});
    INSERT INTO fw_event_receipts(delivery_id) VALUES({dl[0]})""")
assert run("work", "index") == "MISMATCH" and counts() == (1, 0, 1)
sql(f"UPDATE fw_jobs SET state=2,attempt=1,active=false,payload='',floor_ms=0,next_ms=604800000 WHERE id={jobs[0]}")
assert run("prune") == "0 REPAIR" and count("fw_jobs") == 2
assert sql("SELECT count(*) FROM fw_event_deliveries WHERE pruned_job_id IS NOT NULL") == "0"
assert sql("SELECT physical FROM fw_job_gate") == "2"

# A receipt insert failing after a successful projection insert must roll back both.
occ, report, jobs, dl = reset()
sql("""CREATE FUNCTION refuse_receipt() RETURNS trigger LANGUAGE plpgsql AS
   $$ BEGIN RAISE EXCEPTION 'fixture' USING ERRCODE='22000'; END $$;
   CREATE TRIGGER refuse_receipt BEFORE INSERT ON fw_event_receipts
   FOR EACH ROW EXECUTE FUNCTION refuse_receipt()""")
assert run("work", "index") == "MISMATCH" and counts() == (0, 0, 0)
sql("DROP TRIGGER refuse_receipt ON fw_event_receipts; DROP FUNCTION refuse_receipt()")
expire(jobs[0])
assert run("work", "index") == "DONE" and counts() == (1, 0, 1)

print("Verified two durable listener effects, crash recovery, immutable evidence checks, atomic failure and retention")
