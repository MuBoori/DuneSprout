"""Exercise the typed maintenance service on the cluster created by with_postgres.py."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, fixture, grants = sys.argv[1:]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user="framework_maintenance"))


def sql(query, role="framework_admin"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-h", socket, "-d", "framework_test", "-U", role], input=query,
                          capture_output=True, text=True, timeout=10, check=True).stdout.strip()


def prune(limit):
    return subprocess.check_output([str(Path(fixture).resolve()), str(limit)],
                                   env=dict(os.environ, FRAMEWORK_TEST_MAINTENANCE_URI=uri),
                                   text=True, timeout=10).strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(Path(grants).read_text(), "framework_migrator")
assert prune(0) == prune(33) == "0 invalid"
assert prune(1) == "0 empty"
sql("""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 SELECT lpad(to_hex(i),32,'0'), CASE WHEN i=1 THEN 'future.job' ELSE 'demo.process_work_item' END,
 1,'',false,2,1,604800000+i,0,0,19 FROM generate_series(1,2) i;
 INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
 SELECT op_key,id,'summary',0 FROM fw_jobs;
 UPDATE fw_job_gate SET physical=2""")
state = """SELECT physical,(SELECT count(*) FROM fw_jobs),
 (SELECT count(pruned_job_id) FROM demo_work_items) FROM fw_job_gate"""
assert prune(32) == "0 blocked" and sql(state) == "2|2|0"
sql("UPDATE fw_jobs SET job_name='demo.process_work_item' WHERE id=1")
assert prune(32) == "0 repair" and sql(state) == "2|2|0"
sql("INSERT INTO demo_work_receipts(work_item_id) SELECT id FROM demo_work_items")
sql("REVOKE DELETE ON fw_jobs FROM framework_maintenance")
assert prune(1) == "0 unavailable" and sql(state) == "2|2|0"
sql("GRANT DELETE ON fw_jobs TO framework_maintenance")
assert prune(1) == "1 limit" and sql(state) == "1|1|1"
assert sql("SELECT pruned_job_id FROM demo_work_items WHERE original_job_id=1") == "1"
sql("UPDATE fw_jobs SET next_ms=253402300799999")
assert prune(32) == "0 empty" and sql(state) == "1|1|1"
sql("UPDATE fw_jobs SET next_ms=604800002")
assert prune(32) == "1 empty" and sql(state) == "0|0|2"
assert sql("SELECT count(*) FROM demo_work_receipts") == "2"

# A later transaction can fail after an earlier prune in the same batch committed.
sql("""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 SELECT lpad(to_hex(i),32,'0'),'demo.process_work_item',1,'',false,2,1,604800000+i,0,0,19
 FROM generate_series(3,5) i;
 INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
 SELECT op_key,id,'count',0 FROM fw_jobs;
 INSERT INTO demo_work_receipts(work_item_id) SELECT id FROM demo_work_items WHERE mode='count';
 UPDATE fw_job_gate SET physical=3;
 CREATE TABLE retention_hold(job_id bigint REFERENCES fw_jobs(id) DEFERRABLE INITIALLY DEFERRED);
 INSERT INTO retention_hold VALUES (4)""")
assert prune(32) == "1 unknown"
assert sql(state) == "2|2|3"
assert sql("SELECT id FROM fw_jobs ORDER BY id") == "4\n5"
sql("DELETE FROM retention_hold")

# Lose the response to a successful deletion. Current-state inspection sees exactly
# one additional marker. The worker must stop before pruning the next eligible row.
with owned_gate() as gate:
    gate.armed.set()
    proxy_uri = "postgresql:///?" + urlencode(dict(host=str(Path(socket).parent / "ack"),
                                                  dbname="framework_test", user="framework_maintenance"))
    with subprocess.Popen([str(Path(fixture).resolve()), "32"], text=True, stdout=subprocess.PIPE,
                          env=dict(os.environ, FRAMEWORK_TEST_MAINTENANCE_URI=proxy_uri)) as child:
        try:
            assert gate.confirmed.wait(timeout=5)
            assert sql(state) == "1|1|4"
        finally:
            gate.release.set()
        assert child.communicate(timeout=8)[0].strip() == "0 unknown" and child.returncode == 0
assert gate.selected == 1 and not gate.errors
assert sql("SELECT id FROM fw_jobs") == "5"
assert sql("SELECT count(*) FROM demo_work_receipts") == "5"

# A full gate with a blocked oldest job must retain the later row and refuse
# new submissions until maintenance actually returns capacity.
sql("""UPDATE fw_jobs SET job_name='future.job' WHERE id=5;
 INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 SELECT lpad(to_hex(i),32,'0'),'demo.process_work_item',1,
        CASE WHEN i=6 THEN '' ELSE 'summary' END, i<>6,
        CASE WHEN i=6 THEN 2 ELSE 0 END, CASE WHEN i=6 THEN 1 ELSE 0 END,
        CASE WHEN i=6 THEN 604800006 ELSE 0 END,0,0,19 FROM generate_series(6,4100) i;
 INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
 SELECT op_key,id,'summary',0 FROM fw_jobs WHERE id>=6;
 INSERT INTO demo_work_receipts(work_item_id) SELECT id FROM demo_work_items WHERE original_job_id=6;
 UPDATE fw_job_gate SET physical=4096""")
producer_uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user="framework_producer"))


def fresh_submit():
    completed = subprocess.run([demo, "queue:submit", "--operation-id", "a5"*16,
                                "--mode", "summary", "--json"], text=True, capture_output=True, timeout=10,
                               env=dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=producer_uri))
    return completed.returncode, json.loads(completed.stdout)


for _ in range(2):
    assert prune(32) == "0 blocked" and sql(state) == "4096|4096|4"
code, result = fresh_submit()
assert code == 4 and result["error"]["code"] == "full", result
sql("UPDATE fw_jobs SET job_name='demo.process_work_item' WHERE id=5")
assert prune(1) == "1 limit" and sql(state) == "4095|4095|5"
code, result = fresh_submit()
assert code == 0 and result["data"]["status"] == "committed", result
assert sql(state) == "4096|4096|5"
assert sql("SELECT pruned_job_id IS NULL FROM demo_work_items WHERE original_job_id=6") == "t"
print("Retention verified receipt preservation, partial and uncertain commits, and full-gate recovery.")
