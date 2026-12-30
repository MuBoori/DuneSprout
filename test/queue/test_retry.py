"""Qualify explicit retries and retirement through the real demo/PostgreSQL boundary."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import json
import os
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog

catalog.require_owned_environment()
exe,queue_grants,retry_grants,schema_source = [Path(path).resolve() for path in sys.argv[1:5]]
catalog.CLI = str(exe)
schema = DiscoverySchema(json.loads(schema_source.read_text()))
db_socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
env = dict(os.environ)
for name in ("FRAMEWORK_QUEUE_RETRY_DATABASE_URL","FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL",
             "FRAMEWORK_QUEUE_WORKER_DATABASE_URL","FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL"):
    env.pop(name,None)


def uri(role,host=db_socket):
    return "postgresql:///?" + urlencode(dict(host=str(host),dbname="framework_test",user=role))


def key(i):
    return f"{i:032x}"


def cli(command,*args,settings=env):
    return subprocess.run([exe,command,"--json",*args],env=settings,capture_output=True,timeout=12)


def args(source,operation):
    return [f"--job-id={source}",f"--operation-id={operation}"]


def parse(result,command):
    assert not result.stderr, "operator CLI returned unexpected diagnostics"
    assert all(value not in result.stdout for value in (b"postgresql:",b"summary",b"hidden-retry-name"))
    report = json.loads(result.stdout)
    assert schema.accepts(report) and report["operation"] == command, "invalid retry response contract"
    return result.returncode, report.get("data",report.get("error",{}).get("code"))


def call(command,source,operation,settings=env):
    return parse(cli(command,*args(source,operation),settings=settings),command)


retry,status,forget = "queue:retry","queue:retry-status","queue:forget-retry"
assert call(retry,1,key(100)) == (2,"missing_configuration")
assert call(retry,1,key(100),dict(env,FRAMEWORK_ENV="production")) == (3,"production_guard")
assert call(retry,"01",key(100)) == (2,"invalid_input")
assert call(retry,1,"invalid-operation") == (2,"invalid_input")
catalog.cli("migrate")
roles = {"PRODUCER":"framework_producer","WORKER":"framework_worker","MAINTENANCE":"framework_maintenance",
         "RETRY":"framework_queue_retry"}
for label,role in roles.items():
    catalog.psql("ADMIN",f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
    env[f"FRAMEWORK_QUEUE_{label}_DATABASE_URL"] = uri(role)
    os.environ[f"FRAMEWORK_TEST_QUEUE_{label}_URI"] = uri(role)
# Reapplying the reviewed grants must narrow previously provisioned logins too.
catalog.psql("MIGRATION", """GRANT SELECT ON public.fw_job_gate, public.fw_jobs,
    public.demo_work_items, public.demo_work_retries TO framework_queue_retry;
    GRANT INSERT ON public.demo_work_retries TO framework_queue_retry""")
for grants in (queue_grants,retry_grants):
    catalog.psql("MIGRATION",grants.read_text())
for table in ("fw_job_gate", "fw_jobs", "demo_work_items", "demo_work_retries"):
    assert catalog.psql("QUEUE_RETRY", f"SELECT has_table_privilege('public.{table}', 'SELECT')") == "f"
assert catalog.psql("QUEUE_RETRY", "SELECT has_table_privilege('public.demo_work_retries', 'INSERT')") == "f"
wrong = dict(env,FRAMEWORK_QUEUE_RETRY_DATABASE_URL=uri(roles["PRODUCER"]))
assert call(retry,1,key(100),wrong) == (2,"invalid_configuration")
for statement in ("SELECT lock_slot FROM fw_jobs", "DELETE FROM demo_work_retries","UPDATE demo_work_retries SET created_ms=0",
                  "UPDATE fw_jobs SET state=0","INSERT INTO demo_work_receipts(work_item_id) VALUES (1)"):
    catalog.psql("QUEUE_RETRY",statement,error="42501")
catalog.psql("QUEUE_PRODUCER","SELECT source_job_id FROM demo_work_retries",error="42501")
catalog.psql("QUEUE_WORKER","SELECT source_job_id FROM demo_work_retries",error="42501")
catalog.psql("QUEUE_MAINTENANCE","UPDATE demo_work_retries SET created_ms=0",error="42501")
catalog.psql("QUEUE_MAINTENANCE","INSERT INTO demo_work_retries DEFAULT VALUES",error="42501")

for number in range(1,8):
    submitted = cli("queue:submit","--mode","summary",f"--operation-id={key(number)}")
    assert submitted.returncode == 0 and not submitted.stderr
assert call(status,1,key(100)) == (0,{"status":"not_observed"})
assert call(retry,1,key(100)) == (4,"not_eligible")
catalog.psql("MIGRATION", """UPDATE fw_jobs SET active=false,state=3,reason=2,attempt=3,
 payload='',floor_ms=1,next_ms=604800001;
 UPDATE fw_jobs SET reason=1 WHERE id=3;
 UPDATE fw_jobs SET job_name='hidden-retry-name' WHERE id=4;
 INSERT INTO demo_work_receipts(work_item_id)
   SELECT id FROM demo_work_items WHERE original_job_id=2""")
for refused in (2,3,4,999):
    assert call(retry,refused,key(100)) == (4,"not_eligible")
catalog.psql("MIGRATION","UPDATE fw_jobs SET state=4,reason=3 WHERE id=3")
assert call(retry,3,key(100)) == (4,"not_eligible")
assert call(retry,5,key(7)) == (4,"conflict")


def recorded(source,data):
    assert data["status"] == "recorded" and data["source_job_id"] == str(source)
    return int(data["target_job_id"])


with ThreadPoolExecutor(max_workers=2) as clients:
    duplicates = list(clients.map(lambda _: call(retry,1,key(100)),range(2)))
assert duplicates[0] == duplicates[1] and duplicates[0][0] == 0
target = recorded(1,duplicates[0][1])
assert call(status,1,key(100)) == duplicates[0]
assert call(retry,1,key(101)) == call(retry,5,key(100)) == (4,"conflict")
assert call(status,1,key(101)) == call(status,5,key(100)) == (4,"conflict")
assert call(forget,1,key(100)) == (4,"not_retired")
assert catalog.psql("MIGRATION","SELECT active,state,attempt,reason,payload='' FROM fw_jobs WHERE id=1") == "f|3|3|2|t"
worker = cli("queue:work","--max-jobs","1","--max-seconds","5")
assert worker.returncode == 0 and json.loads(worker.stdout)["data"]["succeeded"] == 1
assert catalog.psql("MIGRATION",f"SELECT state FROM fw_jobs WHERE id={target}") == "2"
assert catalog.psql("MIGRATION",f"""SELECT count(*) FROM demo_work_receipts r JOIN demo_work_items i ON i.id=r.work_item_id
 WHERE i.original_job_id={target}""") == "1"

with ThreadPoolExecutor(max_workers=2) as clients:
    race = list(clients.map(lambda operation: call(retry,5,operation),[key(102),key(103)]))
assert sorted(code for code,_ in race) == [0,4]
assert next(data for code,data in race if code == 4) == "conflict"

catalog.psql("MIGRATION","REVOKE INSERT (slot, source_job_id, source_item_id, operation_id, target_job_id, target_item_id, created_ms) ON demo_work_retries FROM framework_queue_retry")
before = catalog.psql("MIGRATION","SELECT physical,(SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM demo_work_items) FROM fw_job_gate")
assert call(retry,6,key(104)) == (4,"unavailable")
assert call(status,6,key(104)) == (0,{"status":"not_observed"})
assert catalog.psql("MIGRATION","SELECT physical,(SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM demo_work_items) FROM fw_job_gate") == before
catalog.psql("MIGRATION","GRANT INSERT (slot, source_job_id, source_item_id, operation_id, target_job_id, target_item_id, created_ms) ON demo_work_retries TO framework_queue_retry")

proxy = uri(roles["RETRY"],db_socket.parent / "ack")
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([exe,retry,"--json",*args(6,key(104))],
                          env=dict(env,FRAMEWORK_QUEUE_RETRY_DATABASE_URL=proxy),
                          stdout=subprocess.PIPE,stderr=subprocess.PIPE) as child:
        try:
            assert gate.confirmed.wait(timeout=8) and child.poll() is None
            confirmed = call(status,6,key(104))
            assert confirmed[0] == 0 and recorded(6,confirmed[1]) > 6
            assert catalog.psql("MIGRATION","SELECT count(*) FROM demo_work_retries WHERE source_job_id=6") == "1"
        finally:
            gate.release.set()
        stdout,stderr = child.communicate(timeout=8)
        assert not stderr and child.returncode == 4 and key(104).encode() not in stdout
        response = json.loads(stdout)
        assert schema.accepts(response) and response["error"]["code"] == "commit_unknown"
assert gate.selected == 1 and not gate.errors
assert call(retry,6,key(104)) == confirmed
assert catalog.psql("MIGRATION","SELECT count(*),(SELECT physical FROM fw_job_gate) FROM demo_work_retries") == "3|10"

# Occupy every free slot with fixture-only synthetic durable work item pairs.
catalog.psql("MIGRATION", """WITH free AS (
 SELECT s FROM generate_series(1,4096) s WHERE NOT EXISTS (SELECT FROM demo_work_retries l WHERE l.slot=s)
), inserted AS (
 INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
 SELECT lpad(to_hex(100000+s*2+t),32,'0'),100000+s*2+t,'summary',0
 FROM free CROSS JOIN generate_series(0,1) t ORDER BY s,t RETURNING id,original_job_id,op_key
)
INSERT INTO demo_work_retries(slot,source_job_id,source_item_id,operation_id,target_job_id,target_item_id,created_ms)
SELECT s,a.original_job_id,a.id,b.op_key,b.original_job_id,b.id,0
 FROM free JOIN inserted a ON a.original_job_id=100000+s*2
 JOIN inserted b ON b.original_job_id=a.original_job_id+1""")
assert catalog.psql("MIGRATION","SELECT count(*) FROM demo_work_retries") == "4096"
assert call(retry,7,key(105)) == (4,"lineage_full")
assert call(retry,1,key(100)) == duplicates[0]
catalog.psql("MIGRATION","UPDATE demo_work_retries SET slot=4097 WHERE source_job_id=1",error="23514")

# Move only the selected fixture job deadlines into retention eligibility.
catalog.psql("MIGRATION",f"""UPDATE fw_jobs SET next_ms=253402300799999 WHERE NOT active AND id NOT IN (1,{target});
 UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE id IN (1,{target})""")
assert call(forget,1,key(100)) == (4,"not_retired")
pruned = cli("queue:prune","--limit","2")
assert json.loads(pruned.stdout)["data"] == {"pruned":2,"stop":"limit"}
assert call(status,1,key(100)) == duplicates[0]
assert call(forget,1,key(100)) == (4,"not_retired")
catalog.psql("MIGRATION","UPDATE demo_work_retries SET created_ms=0 WHERE source_job_id=1")
code,forgotten = call(forget,1,key(100))
assert code == 0 and forgotten == dict(duplicates[0][1],status="forgotten")
assert call(status,1,key(100)) == (0,{"status":"not_observed"})
assert call(retry,1,key(100)) == (4,"not_eligible")
assert call(retry,7,key(100)) == (4,"conflict")
assert recorded(7,call(retry,7,key(105))[1]) > target
assert catalog.psql("MIGRATION","SELECT count(*) FROM demo_work_retries") == "4096"
print("Owned PostgreSQL verified retry races, committed lineage, unknown acknowledgement and authorized retirement.")
