"""Observe only reviewed terminal failure metadata on a real owned database."""
from pathlib import Path
import json
import os
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog

catalog.require_owned_environment()
demo, grants, schema_file = [Path(path).resolve() for path in sys.argv[1:4]]
catalog.CLI = str(demo)
schema = DiscoverySchema(json.loads(schema_file.read_text()))
setting = "FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL"
known = "demo.process_work_item"
canaries = (b"sensitive-payload-marker", b"hidden-name-marker", b"postgresql:", b"abababababababababababababababab")
env = dict(os.environ)
env.pop(setting,None)


def uri(role):
    return "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],dbname="framework_test",user=role))


def failed(*arguments, code=0, error=None, settings=env):
    result = subprocess.run([demo,"queue:failed","--json",*arguments], env=settings,
                            capture_output=True, timeout=8)
    assert result.returncode == code and not result.stderr, "failed-job CLI returned an unexpected outcome"
    assert all(text not in result.stdout for text in canaries), "failed-job inspection leaked stored data"
    envelope = json.loads(result.stdout)
    assert schema.accepts(envelope), "failed-job CLI emitted an invalid envelope"
    assert envelope["schema_version"] == 1 and envelope["operation"] == "queue:failed"
    if error is not None:
        assert not envelope["ok"] and envelope["error"]["code"] == error
    else:
        assert envelope["ok"]
        return envelope["data"]


for invalid in ("0","33"):
    failed("--limit",invalid,code=2,error="invalid_limit")
for invalid in ("0","-1","+1","01","0x1","9223372036854775808"):
    failed("--before="+invalid,code=2,error="invalid_before")
failed(code=2,error="missing_configuration")
failed(code=3,error="production_guard",settings=dict(env,FRAMEWORK_ENV="production"))
failed(code=2,error="invalid_configuration",settings=dict(env,**{setting:uri("framework_worker")}))

catalog.cli("migrate")
for role in ("framework_producer","framework_worker","framework_maintenance"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
catalog.psql("MIGRATION", grants.read_text())
env[setting] = uri("framework_maintenance")
os.environ["FRAMEWORK_TEST_MAINTENANCE_URI"] = env[setting]
assert failed() == {"jobs":[],"next_before":None}

submit = [demo,"queue:submit","--json","--operation-id","ab"*16,"--mode","summary"]
producer = dict(env,FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri("framework_producer"))
assert subprocess.run(submit, env=producer, capture_output=True, timeout=12).returncode == 0
catalog.psql("MIGRATION", "UPDATE fw_jobs SET payload='sensitive-payload-marker' WHERE id=1")
work = subprocess.run([demo,"queue:work","--max-jobs","1","--max-seconds","4","--json"],
                      env=dict(env,FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker")),
                      capture_output=True, timeout=12,check=True)
counts = json.loads(work.stdout)["data"]
assert counts["selected"] == counts["terminalized"] == 1
start,end = [int(value) for value in catalog.psql("MIGRATION",
    "SELECT floor_ms,next_ms FROM fw_jobs WHERE id=1").split("|")]

catalog.psql("MIGRATION", """INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 VALUES (repeat('b',32),'demo.process_work_item',1,'',false,3,1,604800100,100,1,0),
        (repeat('c',32),'hidden-name-marker',42,'sensitive-payload-marker',false,3,3,604800101,101,2,0),
        (repeat('d',32),'demo.process_work_item',1,'',false,2,1,604800102,102,0,0),
        (repeat('e',32),'demo.process_work_item',1,'sensitive-payload-marker',true,0,0,103,103,0,0);
 UPDATE fw_job_gate SET physical=5""")
registered = {"name":known,"version":1}


def row(job_id, failure, attempts, at, expiry, job=registered):
    return {"id":str(job_id),"job":job,"failure":failure,"attempts":attempts,
            "failed_at_ms":at,"prune_after_ms":expiry}


first = row(3,"exhausted",3,101,604800101,job=None)
second = row(2,"rejected",1,100,604800100)
third = row(1,"quarantined_invalid_payload",0,start,end)
assert failed("--limit","2") == {"jobs":[first,second],"next_before":"2"}
assert failed("--before","2") == {"jobs":[third],"next_before":None}
assert failed("--before","1") == {"jobs":[],"next_before":None}
assert failed() == {"jobs":[first,second,third],"next_before":None}
human = subprocess.run([demo,"queue:failed","--limit","1"], env=env, capture_output=True, timeout=8)
header, body = human.stdout.split(b"\n",1)
assert human.returncode == 0 and not human.stderr and header == b"queue:failed"
assert json.loads(body) == {"jobs":[first],"next_before":"3"}
assert all(text not in human.stdout for text in canaries)

# Inspection has no row or gate lock. It also works under a reduced role that
# cannot read payloads, operation identifiers or perform retention mutations.
postgres = [os.environ["FRAMEWORK_TEST_PSQL"],"-XqAtw","-v","ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
with subprocess.Popen(postgres, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
    blocker.stdin.write("BEGIN; SELECT id FROM fw_jobs WHERE id=3 FOR UPDATE; "
                        "SELECT gate_key FROM fw_job_gate FOR UPDATE;\n")
    blocker.stdin.flush()
    assert blocker.stdout.readline().strip() == "3"
    assert blocker.stdout.readline().strip() == "1"
    try:
        assert failed("--limit","1") == {"jobs":[first],"next_before":"3"}
    finally:
        blocker.communicate("ROLLBACK;\n",timeout=5)
catalog.psql("MIGRATION", """
 REVOKE ALL ON fw_jobs,fw_job_gate FROM framework_maintenance;
 GRANT SELECT (id,job_name,version,active,state,attempt,floor_ms,next_ms,reason)
   ON fw_jobs TO framework_maintenance
""")
for statement in ("SELECT op_key FROM fw_jobs","SELECT payload FROM fw_jobs","SELECT lock_slot FROM fw_jobs",
                  "UPDATE fw_jobs SET state=1","DELETE FROM fw_jobs","SELECT physical FROM fw_job_gate"):
    catalog.psql("MAINTENANCE",statement,error="42501")
assert failed() == {"jobs":[first,second,third],"next_before":None}
assert catalog.psql("MIGRATION", "SELECT count(*),max(attempt) FROM fw_jobs") == "5|3"
assert catalog.psql("MIGRATION", "SELECT physical FROM fw_job_gate") == "5"

catalog.psql("MIGRATION", """INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
 VALUES (repeat('f',32),'demo.process_work_item',42,'',false,4,2,604800105,105,4,0);
 UPDATE fw_job_gate SET physical=6""")
unregistered = row(6,"quarantined_invalid_record",2,105,604800105,job=None)
assert failed("--limit","1") == {"jobs":[unregistered],"next_before":"6"}
catalog.psql("MIGRATION","UPDATE fw_jobs SET reason=999 WHERE id=2")
failed(code=4,error="repair_required")
catalog.psql("MIGRATION","REVOKE SELECT (reason) ON fw_jobs FROM framework_maintenance")
failed(code=4,error="unavailable")
assert catalog.psql("MIGRATION","SELECT reason FROM fw_jobs WHERE id=2") == "999"
print("Failed-job inspection used read-only projections, paged terminal failures, and suppressed sensitive and malformed evidence.")
