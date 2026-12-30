"""Exercise the durable event workflow on the harness-owned PostgreSQL database."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, listener, queue_grants, event_grants = sys.argv[1:]
contract = json.loads(subprocess.check_output([demo, "schema", "--operation", "event:status", "--json"]))
event_schema = DiscoverySchema(contract["data"]["document"])
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(statement, user="framework_admin"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-h", socket, "-U", user, "-d", "framework_test"], input=statement,
                          text=True, capture_output=True, timeout=10, check=True).stdout.strip()


def call(operation, role, *args, code=0):
    uri = "postgresql:///?" + urlencode(dict(host=socket, user="framework_" + role, dbname="framework_test"))
    result = subprocess.run([demo, operation, "--json", *args], text=True, capture_output=True, timeout=20,
                            env=dict(os.environ, **{"FRAMEWORK_QUEUE_" + role.upper() + "_DATABASE_URL": uri}))
    assert result.returncode == code and result.stderr == "", (operation, result.returncode)
    envelope = json.loads(result.stdout)
    assert envelope["operation"] == operation and envelope["schema_version"] == 1
    if operation in ("event:status", "event:publish"):
        assert event_schema.accepts(envelope), envelope
    return envelope["data"] if envelope["ok"] else envelope["error"]["code"]


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for path in (queue_grants, event_grants):
    sql(Path(path).read_text(), "framework_migrator")
event_id = "a3" * 12


def event(operation, key=event_id, mode="summary", code=0):
    return call("event:" + operation, "producer", "--event-id", key, "--mode", mode, code=code)


def counts():
    return sql("SELECT (SELECT retained FROM fw_event_gate),(SELECT physical FROM fw_job_gate),"
               "(SELECT count(*) FROM fw_event_occurrences),(SELECT count(*) FROM demo_report_requests),"
               "(SELECT count(*) FROM fw_event_deliveries),(SELECT count(*) FROM fw_jobs)")


assert event("status") == {"status": "not_observed"}
with ThreadPoolExecutor(max_workers=4) as threads:
    published = list(threads.map(lambda _: event("publish"), range(4)))
assert counts() == "1|2|1|1|2|2"
waiting = published[0]
assert all(result == waiting for result in published)
assert waiting["status"] == "committed"
listeners = ("demo.index_report", "demo.audit_report")
for i, entry in enumerate(waiting["deliveries"]):
    assert entry == dict(slot=i, order=i, listener=listeners[i], version=1, phase="waiting", receipt_present=False)
assert len(waiting["deliveries"]) == 2
def accepts_publication(deliveries):
    return event_schema.accepts({"schema_version": 1, "operation": "event:publish", "ok": True,
                                 "data": {"status": "committed", "deliveries": deliveries}})


first, second = waiting["deliveries"]
for malformed in ([second, first], [first, first], [first], [first, second, second],
                  [dict(first, receipt_present=1), second], [first, dict(second, version=2)],
                  [dict(first, occurrence=event_id), second]):
    assert not accepts_publication(malformed)
assert not event_schema.accepts({"schema_version": 1, "operation": "event:publish", "ok": True,
                                 "data": {"status": "not_observed"}})
assert not event_schema.accepts({"schema_version": 1, "operation": "event:status", "ok": False,
                                 "error": {"code": "full", "message": "Event or queue capacity reached"}})
assert event("status") == waiting and event("publish", mode="count", code=4) == "conflict"
assert counts() == "1|2|1|1|2|2"

# Later failure cannot commit the first listener or domain fact.
sql("REVOKE INSERT(occurrence_id,slot,ordinal,listener_name,listener_version,job_name,job_version,op_key,"
    "original_job_id) ON fw_event_deliveries FROM framework_producer")
event("publish", key="b4"*12, code=4)
assert counts() == "1|2|1|1|2|2" and event("status", key="b4"*12) == {"status":"not_observed"}
sql(Path(event_grants).read_text(), "framework_migrator")

summary = call("queue:work", "worker", "--max-jobs", "2", "--slots", "2", "--max-seconds", "10")
assert summary["succeeded"] == summary["selected"] == 2 and summary["stop"] == "job_limit"
done = event("status")
assert [r["listener"] for r in done["deliveries"]] == list(listeners)
assert all(r["phase"] == "succeeded" and r["receipt_present"] for r in done["deliveries"])
assert event("publish") == done
assert sql("SELECT (SELECT count(*) FROM demo_report_index),(SELECT count(*) FROM demo_report_audit),"
           "(SELECT count(*) FROM fw_event_receipts)") == "1|1|2"
sql("UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE state=2")
assert call("queue:prune", "maintenance", "--limit", "2") == dict(pruned=2, stop="limit")
pruned = event("publish")
assert all(r["phase"] == "pruned" and r["receipt_present"] for r in pruned["deliveries"])
assert event("status") == pruned and counts() == "1|0|1|1|2|0"
print("Domain fact, two listener effects and their original plan survived duplicate publication and pruning.")


def work(limit):
    return call("queue:work", "worker", "--max-jobs", str(limit), "--slots", "1", "--max-seconds", "8")


def delivery(key, slot, mode="summary"):
    return event("status", key=key, mode=mode)["deliveries"][slot]


def make_due(key, slot):
    sql(f"UPDATE fw_jobs SET floor_ms=0,next_ms=1000 WHERE op_key='event:{key}{slot:02x}'")


def audit_receipt(key):
    return sql(f"""SELECT a.id,r.id FROM fw_event_receipts r
        JOIN demo_report_audit a ON a.delivery_id=r.delivery_id
        JOIN fw_event_deliveries d ON d.id=r.delivery_id
        WHERE d.op_key='event:{key}01'""")


# A reviewed listener can explicitly release a known retryable attempt.
# Run the stock dispatcher with one slot so a failed attempt cannot hide
# behind other work already admitted to the same run.
retry, unrelated = "c5" * 12, "d6" * 12
assert event("publish", retry)["status"] == "committed"
assert event("publish", unrelated, "count")["status"] == "committed"
changed = subprocess.run([listener, "dispatch-retry"], text=True, capture_output=True, timeout=15)
assert (changed.returncode, changed.stdout.strip(), len(changed.stderr)) == (0, "RELEASED 1 SETTLED 3", 0)
assert delivery(retry, 0)["phase"] == "succeeded"
assert delivery(retry, 1)["phase"] == "waiting" and not delivery(retry, 1)["receipt_present"]
assert all(delivery(unrelated, slot, "count")["phase"] == "succeeded" for slot in (0, 1))
assert audit_receipt(retry) == ""
make_due(retry, 1)
assert work(1)["succeeded"] == 1 and delivery(retry, 1)["receipt_present"]
assert audit_receipt(retry)

# An ordinary listener exception is contained to its own delivery. The other
# deliveries settle in the same run and the abandoned lease follows the
# existing expiry and attempt accounting.
raising, bystander = "a8" * 12, "b9" * 12
assert event("publish", raising)["status"] == "committed"
assert event("publish", bystander, "count")["status"] == "committed"
contained = subprocess.run([listener, "dispatch-raise"], capture_output=True, timeout=15)
assert b"listener-handler-sentinel" not in contained.stdout + contained.stderr
assert (contained.returncode, contained.stdout.decode().strip(), len(contained.stderr)) == \
    (0, "CONTAINED 1 SETTLED 3", 0), contained.stdout
assert delivery(raising, 0)["phase"] == "succeeded"
assert delivery(raising, 1)["phase"] == "leased" and not delivery(raising, 1)["receipt_present"]
assert all(delivery(bystander, slot, "count")["phase"] == "succeeded" for slot in (0, 1))
assert sql(f"SELECT attempt FROM fw_jobs WHERE op_key='event:{raising}01'") == "1"
sql(f"UPDATE fw_jobs SET floor_ms=floor_ms-30001,next_ms=next_ms-30001 WHERE op_key='event:{raising}01'")
assert work(1)["succeeded"] == 1 and delivery(raising, 1)["receipt_present"]
assert sql(f"SELECT attempt FROM fw_jobs WHERE op_key='event:{raising}01'") == "2"

# The same stock worker must stop admissions if it loses confirmation of
# the receipt transaction itself. Observe the true commit independently
# before allowing the test-owned proxy to close the worker connection.
ambiguous, later = "e7" * 12, "f8" * 12
assert event("publish", ambiguous)["status"] == "committed"
assert event("publish", later, "count")["status"] == "committed"
worker_uri = "postgresql:///?" + urlencode(dict(host=Path(socket).parent / "ack", user="framework_worker",
                                                dbname="framework_test"))
with owned_gate(commit_number=2) as gate:
    gate.armed.set()
    with subprocess.Popen([demo, "queue:work", "--slots", "1", "--max-jobs", "4",
                           "--max-seconds", "10", "--json"], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True,
                          env=dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=worker_uri)) as child:
        try:
            assert gate.confirmed.wait(timeout=8), "worker receipt did not reach PostgreSQL COMMIT"
            confirmed_receipt = audit_receipt(ambiguous)
            assert confirmed_receipt, "the proxy must withhold the receipt commit, not a different transaction"
            assert delivery(ambiguous, 1)["phase"] == "leased" and delivery(ambiguous, 1)["receipt_present"]
            assert delivery(ambiguous, 0)["phase"] == "waiting"
            assert all(delivery(later, slot, "count")["phase"] == "waiting" for slot in (0, 1))
        finally:
            gate.release.set()
        stdout, stderr = child.communicate(timeout=10)
        assert child.returncode == 0 and not stderr
        outcome = json.loads(stdout)["data"]
        assert outcome == dict(selected=1, succeeded=0, rejected=0, released=0, terminalized=0,
                               lost=0, unknown=1, errors=0, failed=0, stop="indeterminate"), outcome
assert gate.selected == 1
assert all(delivery(later, slot, "count")["phase"] == "waiting" for slot in (0, 1))
assert delivery(ambiguous, 1)["phase"] == "leased"
assert work(3)["succeeded"] == 3
assert delivery(ambiguous, 0)["phase"] == "succeeded"
assert all(delivery(later, slot, "count")["phase"] == "succeeded" for slot in (0, 1))
make_due(ambiguous, 1)
assert work(1)["succeeded"] == 1 and delivery(ambiguous, 1)["phase"] == "succeeded"
assert audit_receipt(ambiguous) == confirmed_receipt
print("Known listener retry isolated later deliveries; an unknown receipt commit paused admissions and recovered without duplicate effects.")

# A publisher can lose the acknowledgement after both jobs become visible.
unconfirmed_id = "12" * 12
producer_uri = "postgresql:///?" + urlencode(dict(host=Path(socket).parent / "ack", user="framework_producer",
                                                  dbname="framework_test"))
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([demo, "event:publish", "--event-id", unconfirmed_id, "--mode", "summary", "--json"],
                          env=dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=producer_uri),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        try:
            assert gate.confirmed.wait(timeout=8)
            assert event("status", unconfirmed_id) == waiting
        finally:
            gate.release.set()
        stdout, stderr = child.communicate(timeout=10)
        assert child.returncode == 4 and not stderr
        response = json.loads(stdout)
        assert event_schema.accepts(response)
        assert response["operation"] == "event:publish" and response["error"]["code"] == "commit_unknown"
assert gate.selected == 1 and not gate.errors
print("A fresh status command reconciled the published event while its acknowledgement was withheld.")
