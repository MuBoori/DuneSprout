"""Exercise the installed command surface against only the harness-owned database."""
import json
import os
from pathlib import Path
import signal
import re
import subprocess
import time
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import require_owned_environment
from discovery_schema import DiscoverySchema

require_owned_environment()
demo, grants, event_grants = sys.argv[1:]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
setting = "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL"
key = "b3" * 16
event_id = "a9" * 12
contracts = {}
for operation in ("queue:submit", "queue:status", "queue:work", "queue:prune", "event:publish", "event:status"):
    lookup = json.loads(subprocess.check_output([demo, "schema", "--operation", operation, "--json"]))
    contracts[operation] = DiscoverySchema(lookup["data"]["document"])


def sql(command, role="framework_admin"):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-h", socket, "-U", role, "-d", "framework_test"],
                            input=command, text=True, capture_output=True, timeout=10)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def uri(role, host=socket):
    return "postgresql:///?" + urlencode({"host": host, "dbname": "framework_test", "user": role})


def check_command(operation, args, exit_code, expected, *, environment="test", database=None, setting=setting):
    env = dict(os.environ)
    for name, value in [(setting, database), ("FRAMEWORK_ENV", environment)]:
        if value is None:
            env.pop(name, None)
        else:
            env[name] = value
    result = subprocess.run([demo, operation, "--json", *args], env=env, capture_output=True, text=True, timeout=15)
    assert (result.returncode, result.stderr) == (exit_code, ""), (operation, result.returncode)
    assert all(x not in result.stdout for x in [key, event_id, "sensitive-marker", "postgresql:", "summary"])
    envelope = json.loads(result.stdout)
    assert envelope["schema_version"] == 1 and envelope["operation"] == operation
    assert contracts[operation].accepts(envelope), envelope
    if exit_code:
        assert not envelope["ok"] and envelope["error"]["code"] == expected, envelope
    else:
        assert envelope["ok"] and envelope["data"] == expected, envelope


def check(operation, exit_code, expected, *, mode="summary", delay="19", operation_id=key, **settings):
    args = ["--operation-id", operation_id, "--mode", mode, f"--delay-ms={delay}"]
    check_command(operation, args, exit_code, expected, **settings)


def work(args, code, expected, **settings):
    check_command("queue:work", args, code, expected, setting="FRAMEWORK_QUEUE_WORKER_DATABASE_URL", **settings)


for operation in ("queue:submit", "queue:status"):
    for environment in ("production", None):
        check(operation, 3, "production_guard", environment=environment, database="sensitive-marker")
    parser_error = subprocess.run([demo, operation, "--force", "--json"], capture_output=True, text=True)
    assert parser_error.returncode == 124 and parser_error.stdout == "" and "--force" in parser_error.stderr
    check(operation, 2, "invalid_environment", environment="")
    check(operation, 2, "missing_configuration")
    check(operation, 2, "invalid_configuration", database=uri("framework_migrator"))
    check(operation, 2, "invalid_configuration", database=uri("framework_producer", "/tmp"))
    check(operation, 2, "invalid_input", operation_id="sensitive-marker")
    check(operation, 2, "invalid_input", mode="sensitive-marker")
    for delay in ["-1", "2678400001"]:
        check(operation, 2, "invalid_input", delay=delay)


def maintenance(limit, expected, *, code=0, **settings):
    check_command("queue:prune", ["--limit", str(limit)], code, expected,
                  setting="FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL", **settings)


work([], 3, "production_guard", environment=None)
work([], 3, "production_guard", environment="production")
work([], 2, "missing_configuration")
work([], 2, "invalid_configuration", database=uri("framework_maintenance"))
for flag, invalid in [("--slots", 5), ("--max-jobs", 0), ("--max-jobs", 1001), ("--max-seconds", 3601)]:
    work([flag, str(invalid)], 2, "invalid_limits")
maintenance(1, "production_guard", code=3, environment="production")
for limit in [0, 33]:
    maintenance(limit, "invalid_limit", code=2)
maintenance(1, "missing_configuration", code=2)
maintenance(1, "invalid_configuration", code=2, database=uri("framework_producer"))
assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(Path(grants).read_text(), "framework_migrator")
database = uri("framework_producer")
check("queue:status", 0, {"status": "not_observed"}, database=database)
committed = {"status": "committed", "phase": "waiting", "receipt_present": False}
check("queue:submit", 0, committed, database=database, environment="development")
check("queue:submit", 0, committed, database=database)
check("queue:status", 0, committed, database=database)
check("queue:submit", 4, "conflict", mode="count", database=database)
check("queue:status", 4, "conflict", delay="20", database=database)
assert sql("SELECT physical,(SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM demo_work_items) "
           "FROM fw_job_gate") == "1|1|1"
# A deferred constraint rejects the actual commit. The submitter cannot infer the result.
sql("ALTER TABLE demo_work_items ADD UNIQUE(mode) DEFERRABLE INITIALLY DEFERRED")
check("queue:submit", 4, "commit_unknown", database=database, operation_id="a7" * 16)
check("queue:status", 0, {"status": "not_observed"}, database=database, operation_id="a7" * 16)
assert sql("SELECT physical FROM fw_job_gate") == "1"
summary = {"selected": 1, "succeeded": 1, "rejected": 0, "released": 0, "terminalized": 0,
           "lost": 0, "unknown": 0, "errors": 0, "failed": 0, "stop": "job_limit"}
# An older, structurally corrupt candidate stops the whole run. The later
# healthy job and the blocked row remain byte-for-byte unchanged.
sql("""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
       VALUES(repeat('c',32),'demo.process_work_item',1,'sensitive-marker',true,0,99,0,0,0,0);
       UPDATE fw_job_gate SET physical=physical+1""")
worker_uri = uri("framework_worker")
repair = dict(summary, succeeded=0, errors=1, stop="repair_required")
worker_args = ["--slots", "1", "--max-jobs", "2", "--max-seconds", "5"]


def job_snapshot():
    return sql("SELECT jsonb_agg(to_jsonb(j) ORDER BY j.id) FROM fw_jobs j")


# Observe the actual blocked locking statement before the server can select
# the row. Only the identity appears before FROM in its projection.
with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                       "-h", socket, "-U", "framework_admin", "-d", "framework_test"],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
    blocker.stdin.write("BEGIN; LOCK TABLE fw_jobs IN ACCESS EXCLUSIVE MODE; SELECT 17;\n")
    blocker.stdin.flush()
    assert blocker.stdout.readline().strip() == "17"
    worker_env = dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=worker_uri)
    with subprocess.Popen([demo, "queue:work", "--json", *worker_args], env=worker_env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        try:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                prefix = sql("SELECT split_part(query,' FROM ',1) FROM pg_stat_activity "
                             "WHERE usename='framework_worker' AND wait_event_type='Lock' "
                             "AND query LIKE '%FOR UPDATE SKIP LOCKED%'")
                if prefix:
                    assert set(re.findall(r'"([a-z_]+)"', prefix)) == {"id"}
                    break
                assert child.poll() is None, "candidate query did not reach the relation lock"
                time.sleep(.01)
            else:
                raise AssertionError("missing candidate query")
        finally:
            blocker.stdin.write("ROLLBACK;\n"); blocker.stdin.flush()
        stdout, stderr = child.communicate(timeout=8)
        assert child.returncode == 0 and not stderr and json.loads(stdout)["data"] == repair
    blocker.stdin.close()
    assert blocker.wait(timeout=5) == 0

before = job_snapshot()
work(worker_args, 0, repair, database=worker_uri)
plain = subprocess.run([demo, "queue:work", *worker_args],
                       env=dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=worker_uri),
                       capture_output=True, text=True, timeout=10)
assert plain.returncode == 0 and plain.stderr == ""
header, data = plain.stdout.split("\n", 1)
assert header == "queue:work" and json.loads(data) == repair
assert before == job_snapshot() and sql("SELECT count(*) FROM demo_work_receipts") == "0"

# Leave enough privilege for the ID-only probe, then deny the separate body
# read. An access error is an operational failure and cannot diagnose bad data.
sql("""REVOKE SELECT ON fw_jobs FROM framework_worker;
       GRANT SELECT(id,job_name,version,active,next_ms) ON fw_jobs TO framework_worker""")
work(worker_args, 0, dict(repair, selected=0, stop="database_error"), database=worker_uri)
assert job_snapshot() == before
sql(Path(grants).read_text(), "framework_migrator")

# A typed body projection can itself fail before the lifecycle decoder runs.
# A fixture-only relaxed column bound simulates historical storage damage.
constraint = sql("SELECT conname FROM pg_constraint WHERE conrelid='fw_jobs'::regclass "
                 "AND contype='c' AND pg_get_constraintdef(oid) LIKE '%payload%'")
assert constraint == "fw_jobs_payload_check"
sql("ALTER TABLE fw_jobs DROP CONSTRAINT fw_jobs_payload_check; "
    "UPDATE fw_jobs SET attempt=0,payload=repeat('x',4097) WHERE op_key=repeat('c',32)")
before = job_snapshot()
work(worker_args, 0, repair, database=worker_uri)
assert before == job_snapshot() and sql("SELECT count(*) FROM demo_work_receipts") == "0"

# The owner removes only its injected row. The next invocation can process the
# unmodified healthy job through the normal worker command.
sql("DELETE FROM fw_jobs WHERE op_key=repeat('c',32); UPDATE fw_job_gate SET physical=physical-1; "
    "ALTER TABLE fw_jobs ADD CONSTRAINT fw_jobs_payload_check CHECK(octet_length(payload)<=4096)")
work(["--slots", "1", "--max-jobs", "1", "--max-seconds", "5"], 0, summary, database=uri("framework_worker"))
check("queue:status", 0, {"status": "committed", "phase": "succeeded", "receipt_present": True}, database=database)
work(["--max-seconds", "1"], 0, dict(summary, selected=0, succeeded=0, stop="time_limit"),
     database=uri("framework_worker"))
# The role connection is established after the actual command scopes signal handling.
with subprocess.Popen([demo, "queue:work", "--json", "--max-seconds", "30"],
                      env=dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker")),
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
    try:
        deadline = time.monotonic() + 5
        while sql("SELECT count(*) FROM pg_stat_activity WHERE usename='framework_worker'") == "0":
            assert child.poll() is None and time.monotonic() < deadline
            time.sleep(.02)
        child.send_signal(signal.SIGTERM)
        stdout, stderr = child.communicate(timeout=6)
        assert child.returncode == 0 and stderr == ""
        report = json.loads(stdout)
        assert contracts["queue:work"].accepts(report)
        assert report == {"schema_version": 1, "operation": "queue:work", "ok": True,
                          "data": dict(summary, selected=0, succeeded=0, stop="requested")}
    finally:
        if child.poll() is None:
            child.kill()

maint = uri("framework_maintenance")
maintenance(32, {"pruned": 0, "stop": "empty"}, database=maint)
sql("UPDATE fw_jobs SET next_ms=604800000,floor_ms=0; DELETE FROM demo_work_receipts")
maintenance(32, {"pruned": 0, "stop": "repair_required"}, database=maint)
sql("INSERT INTO demo_work_receipts(work_item_id) SELECT id FROM demo_work_items")
maintenance(1, {"pruned": 1, "stop": "limit"}, database=maint)
check("queue:status", 0, {"status": "committed_pruned", "receipt_present": True}, database=database)
assert sql("SELECT physical FROM fw_job_gate") == "0"
sql("REVOKE SELECT(work_item_id) ON demo_work_receipts FROM framework_producer")
check("queue:status", 4, "indeterminate", database=database)
print("Queue command guard, reconciliation, closed results and scoped role verified")

def report(operation, code, expected, *, identifier=event_id, mode="summary", **settings):
    check_command(operation, ["--event-id", identifier, "--mode", mode], code, expected, **settings)


for operation in ("event:publish", "event:status"):
    for environment in (None, "production"):
        report(operation, 3, "production_guard", environment=environment, database="sensitive-marker")
    report(operation, 2, "invalid_environment", environment="")
    report(operation, 2, "missing_configuration")
    report(operation, 2, "invalid_configuration", database=uri("framework_worker"))
    report(operation, 2, "invalid_configuration", database=uri("framework_producer", "/tmp"))
    for invalid in ("sensitive-marker", key, event_id.upper(), "event:" + event_id + "00"):
        report(operation, 2, "invalid_input", identifier=invalid)
    report(operation, 2, "invalid_input", mode="sensitive-marker")
    parser_error = subprocess.run([demo, operation, "--force", "--json"], capture_output=True, text=True)
    assert parser_error.returncode == 124 and not parser_error.stdout and "--force" in parser_error.stderr

sql(Path(event_grants).read_text(), "framework_migrator")
missing = {"status": "not_observed"}
report("event:status", 0, missing, database=database)


def observed(phases, receipts):
    return {"status": "committed", "deliveries": [
        {"slot": slot, "order": slot, "listener": listener, "version": 1, "phase": phase, "receipt_present": receipt}
        for slot, (listener, phase, receipt) in enumerate(zip(
            ["demo.index_report", "demo.audit_report"], phases, receipts, strict=True))]}


waiting = observed(["waiting", "waiting"], [False, False])
for operation in ("event:publish", "event:publish", "event:status"):
    report(operation, 0, waiting, database=database)
    report(operation, 4, "conflict", mode="count", database=database)
assert sql("SELECT (SELECT physical FROM fw_job_gate),retained,(SELECT count(*) FROM demo_report_requests),"
           "(SELECT count(*) FROM fw_event_deliveries) FROM fw_event_gate") == "2|1|1|2"

# Reconcile a rolled-back fan-out after a deferred commit failure.
sql("ALTER TABLE fw_event_occurrences ADD UNIQUE(event_name) DEFERRABLE INITIALLY DEFERRED")
report("event:publish", 4, "commit_unknown", database=database, identifier="63" * 12)
report("event:status", 0, missing, database=database, identifier="63" * 12)

work(["--slots", "2", "--max-jobs", "2", "--max-seconds", "5"], 0,
     dict(summary, selected=2, succeeded=2), database=worker_uri)
done = observed(["succeeded", "succeeded"], [True, True])
report("event:status", 0, done, database=database)
assert sql("SELECT (SELECT count(*) FROM fw_event_receipts),(SELECT count(*) FROM demo_report_index),"
           "(SELECT count(*) FROM demo_report_audit)") == "2|1|1"
sql("UPDATE fw_jobs SET next_ms=604800000,floor_ms=0")
maintenance(1, {"pruned": 1, "stop": "limit"}, database=maint)
report("event:status", 0, observed(["pruned", "succeeded"], [True, True]), database=database)
maintenance(1, {"pruned": 1, "stop": "limit"}, database=maint)
report("event:publish", 0, observed(["pruned", "pruned"], [True, True]), database=database)
assert sql("SELECT physical FROM fw_job_gate") == "0"
sql("DELETE FROM demo_report_index")
report("event:status", 4, "indeterminate", database=database)
print("Event publication, ordered dispatch and receipts, pruning, redaction and role guards verified")
