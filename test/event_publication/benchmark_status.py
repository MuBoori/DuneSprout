"""Populate a durable, full queue and retained report history in a disposable database."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, bench, queue_grants, event_grants = sys.argv[1:]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(statement, user="framework_admin"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", socket,
                           "-U", user, "-d", "framework_test"], input=statement, text=True,
                          capture_output=True, timeout=30, check=True).stdout.strip()


assert sql("SHOW fsync; SHOW synchronous_commit") == "on\non"
assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for file in (queue_grants,event_grants):
    sql(Path(file).read_text(),"framework_migrator")

sql("""BEGIN;
 INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
 SELECT lpad(to_hex(n),24,'0'),'demo.report_requested',1,'summary',1,2 FROM generate_series(1,4096) n ORDER BY n;
 INSERT INTO demo_report_requests(occurrence_id) SELECT id FROM fw_event_occurrences ORDER BY id;
 INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,
                                 op_key,original_job_id,pruned_job_id)
 SELECT o.id,s,s,name,1,name,1,'event:'||o.event_key||lpad(to_hex(s),2,'0'),2*o.id+s-1,
        CASE WHEN o.id<=2048 THEN 2*o.id+s-1 END
 FROM fw_event_occurrences o CROSS JOIN (VALUES (0,'demo.index_report'),(1,'demo.audit_report')) slots(s,name);
 INSERT INTO demo_report_index(delivery_id,report_id)
 SELECT d.id,r.id FROM fw_event_deliveries d JOIN demo_report_requests r USING(occurrence_id)
 WHERE d.slot=0 AND d.pruned_job_id IS NOT NULL;
 INSERT INTO demo_report_audit(delivery_id,report_id)
 SELECT d.id,r.id FROM fw_event_deliveries d JOIN demo_report_requests r USING(occurrence_id)
 WHERE d.slot=1 AND d.pruned_job_id IS NOT NULL;
 INSERT INTO fw_event_receipts(delivery_id) SELECT id FROM fw_event_deliveries WHERE pruned_job_id IS NOT NULL;
 INSERT INTO fw_jobs(id,op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 OVERRIDING SYSTEM VALUE SELECT original_job_id,op_key,job_name,job_version,'summary',true,0,0,0,0,0,0
 FROM fw_event_deliveries WHERE pruned_job_id IS NULL;
 SELECT setval(pg_get_serial_sequence('fw_jobs','id'),8192);
 UPDATE fw_job_gate SET physical=4096;
 UPDATE fw_event_gate SET retained=4096;
 COMMIT; ANALYZE""")
counts = sql("SELECT (SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM fw_event_occurrences),"
             "(SELECT count(*) FROM fw_event_deliveries),(SELECT count(*) FROM fw_event_receipts)")
assert counts == "4096|4096|8192|4096"
uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user="framework_producer"))
subprocess.run([bench], env=dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri), timeout=150, check=True)
print("Verified status at 4096 retained occurrences, 8192 deliveries and 4096 live jobs.")
