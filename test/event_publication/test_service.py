"""Independent observers exercise the service before any listener executes."""
from concurrent.futures import ThreadPoolExecutor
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
demo, service, queue_grants, event_grants = sys.argv[1:]
service = str(Path(service).resolve())
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])


def env(host):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user="framework_producer"))
    return dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri)


def sql(statement, user="framework_admin"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-h", str(socket), "-U", user, "-d", "framework_test"],
                          input=statement, text=True, capture_output=True, timeout=10, check=True).stdout.strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for path in (queue_grants, event_grants):
    sql(Path(path).read_text(), "framework_migrator")
a,b,c = [letter*24 for letter in "abc"]
plan = "0/0/demo.index_report/1/false,1/1/demo.audit_report/1/false"


def call(operation, key=a, mode="summary"):
    return subprocess.check_output([service, operation, key, mode], env=env(socket), text=True, timeout=10).strip()


def counts():
    return sql("SELECT (SELECT physical FROM fw_job_gate),(SELECT retained FROM fw_event_gate),"
               "(SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM fw_event_deliveries),"
               "(SELECT count(*) FROM fw_event_occurrences),(SELECT count(*) FROM demo_report_requests)")


assert call("status") == "absent" and call("publish", "short") == "invalid"
with ThreadPoolExecutor(max_workers=4) as executor:
    assert list(executor.map(lambda _: call("publish"), range(4))) == [plan]*4
assert counts() == "2|1|2|2|1|1" and call("status", mode="count") == "conflict"
assert call("publish", mode="count") == "conflict" and counts() == "2|1|2|2|1|1"

# Fail on the second subscriber, after the first job, domain fact and first delivery.
sql("ALTER TABLE fw_event_deliveries ADD CONSTRAINT second_occurrence "
    "CHECK (occurrence_id=1 OR slot<>1)")
assert call("publish", b) in ("unavailable","indeterminate") and call("status", b) == "absent"
assert counts() == "2|1|2|2|1|1"
sql("ALTER TABLE fw_event_deliveries DROP CONSTRAINT second_occurrence")

# Confirmed COMMIT with lost acknowledgement, inspected by a new producer.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([service,"publish",b,"count"], env=env(socket.parent/"ack"),
                          stdout=subprocess.PIPE, text=True) as child:
        try:
            assert gate.confirmed.wait(timeout=7)
            assert counts() == "4|2|4|4|2|2" and call("status",b,"count") == plan
        finally:
            gate.release.set()
        assert child.communicate(timeout=10)[0].strip() == "unknown" and child.returncode == 0
assert gate.selected == 1 and not gate.errors
assert call("publish",b,"count") == plan and counts() == "4|2|4|4|2|2"

# One spare slot cannot admit half a plan. Existing observations still succeed.
sql("UPDATE fw_job_gate SET physical=4095")
assert call("publish",c) == "full" and call("status",a) == plan
assert counts() == "4095|2|4|4|2|2"
sql("UPDATE fw_job_gate SET physical=4; UPDATE fw_event_gate SET retained=4096")
assert call("publish",c) == "full" and call("publish",a) == plan
sql("UPDATE fw_event_gate SET retained=2")

# A retained marker alongside a live job is inconsistent across both projections.
sql("UPDATE fw_event_deliveries SET pruned_job_id=original_job_id WHERE id=1")
assert call("status") == call("publish") == "indeterminate"
sql("UPDATE fw_event_deliveries SET pruned_job_id=NULL WHERE id=1")
assert call("status") == plan and counts() == "4|2|4|4|2|2"
print("Verified atomic fan-out, duplicate and conflict handling, capacity, corruption and lost acknowledgement.")

# A valid registry with incompatible v1 ordering cannot issue a writer.
alternate_status = call("alternate")
sql("REVOKE SELECT ON fw_event_occurrences FROM framework_producer")
denied_read = call("status")
sql(Path(event_grants).read_text(), "framework_migrator")
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([service,"status",a,"summary"], env=env(socket.parent/"ack"),
                          stdout=subprocess.PIPE,text=True) as child:
        try:
            assert gate.confirmed.wait(timeout=7) and call("status",a) == plan
        finally:
            gate.release.set()
        lost_read = child.communicate(timeout=10)[0].strip()
        assert child.returncode == 0
assert gate.selected == 1 and not gate.errors
observations = (alternate_status, denied_read, lost_read)
assert observations == ("invalid_plan", "indeterminate", "indeterminate"), observations

# The batched ownership read includes slots outside the currently published plan.
sql("UPDATE fw_event_deliveries SET op_key='event:'||repeat('c',24)||'07' WHERE id=1")
assert call("status",c) == call("publish",c) == "indeterminate"
assert call("status",a) == "indeterminate" and counts() == "4|2|4|4|2|2"
sql("UPDATE fw_event_deliveries SET op_key='event:'||repeat('a',24)||'00' WHERE id=1")
assert call("status",a) == plan and call("status",c) == "absent"
