"""Verify durable event storage and effective writer privileges on a disposable database."""
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, grants = sys.argv[1:]
assert json.loads(subprocess.check_output([demo, "migrate", "--json"], timeout=15))["ok"]


def sql(role, statement, expected_error=None):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-v", "VERBOSITY=sqlstate", "-h", os.environ["FRAMEWORK_TEST_SOCKET"],
                             "-U", role, "-d", "framework_test"], input=statement, text=True,
                            capture_output=True, timeout=10)
    if expected_error:
        assert result.returncode and expected_error in result.stderr, result.stderr
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout.strip()


admin, owner = "framework_admin", "framework_migrator"
producer, worker, maintenance = "framework_producer", "framework_worker", "framework_maintenance"
assert sql(owner, "SELECT to_regclass('public.fw_event_gate') IS NOT NULL") == "t", "event gate migration missing"
for role in (producer, worker, maintenance):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(owner, Path(grants).read_text())
assert sql(producer, "SELECT gate_key,retained FROM fw_event_gate FOR UPDATE") == "1|0"
sql(producer, """BEGIN;
 INSERT INTO fw_event_occurrences(event_key,event_name,event_version,payload,plan_version,plan_count)
 VALUES (repeat('a',24),'demo.report_requested',1,'summary',1,2);
 INSERT INTO demo_report_requests(occurrence_id) VALUES (1);
 INSERT INTO fw_event_deliveries(occurrence_id,slot,ordinal,listener_name,listener_version,
 job_name,job_version,op_key,original_job_id)
 VALUES (1,0,0,'demo.index_report',1,'demo.index_report',1,'event:'||repeat('a',24)||'00',11),
        (1,1,1,'demo.audit_report',1,'demo.audit_report',1,'event:'||repeat('a',24)||'01',12);
 UPDATE fw_event_gate SET retained=1 WHERE gate_key=1;
 COMMIT""")
sql(producer, """INSERT INTO demo_report_requests(occurrence_id) VALUES (1)""", "23505")
sql(producer, """INSERT INTO demo_report_requests(occurrence_id) VALUES (99)""", "23503")
for column, value in (("slot", "0"), ("ordinal", "0"), ("original_job_id", "11"),
                      ("op_key", "'event:'||repeat('a',24)||'00'")):
    sql(owner, f"UPDATE fw_event_deliveries SET {column}={value} WHERE id=2", "23505")
sql(worker, """BEGIN;
 INSERT INTO demo_report_index(delivery_id,report_id) VALUES (1,1);
 INSERT INTO demo_report_audit(delivery_id,report_id) VALUES (2,1);
 INSERT INTO fw_event_receipts(delivery_id) VALUES (1),(2);
 COMMIT""")
sql(worker, "INSERT INTO fw_event_receipts(delivery_id) VALUES (1)", "23505")
sql(maintenance, "UPDATE fw_event_deliveries SET pruned_job_id=original_job_id WHERE id=1")
assert sql(producer, "SELECT pruned_job_id FROM fw_event_deliveries WHERE id=1") == "11"
for role in (producer, worker, maintenance):
    sql(role, "UPDATE fw_event_deliveries SET listener_version=2", "42501")
    sql(role, "DELETE FROM fw_event_receipts", "42501")
for role in (producer, maintenance):
    sql(role, "INSERT INTO fw_event_receipts(delivery_id) VALUES (2)", "42501")
for role in (worker, maintenance):
    sql(role, "UPDATE fw_event_gate SET retained=0", "42501")
sql("framework_app", "SELECT event_key FROM fw_event_occurrences", "42501")
print("Event migration, immutable subscriber plan constraints and separated writer roles verified.")
