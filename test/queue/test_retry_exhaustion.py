"""Drive a normal submission through real worker failures and operator retry."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

catalog.require_owned_environment()
exe, queue_grants, retry_grants = map(Path.resolve, map(Path, sys.argv[1:]))
catalog.CLI = str(exe)
catalog.cli("migrate")
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
env = dict(os.environ)
for binding, role in (
    ("PRODUCER", "framework_producer"), ("WORKER", "framework_worker"),
    ("MAINTENANCE", "framework_maintenance"), ("RETRY", "framework_queue_retry"),
):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
    uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user=role))
    env[f"FRAMEWORK_QUEUE_{binding}_DATABASE_URL"] = uri
for grants in (queue_grants, retry_grants):
    catalog.psql("MIGRATION", grants.read_text())


def cli(command, *args, code=0):
    process = subprocess.run([exe, command, "--json", *args], env=env,
                             capture_output=True, text=True, timeout=15)
    assert process.returncode == code and not process.stderr, (command, process.returncode, process.stderr)
    reply = json.loads(process.stdout)
    assert reply["operation"] == command and reply["ok"] == (code == 0)
    return reply["data"] if code == 0 else reply["error"]["code"]


def worker_turn():
    return cli("queue:work", "--slots=1", "--max-jobs=1", "--max-seconds=5")


def sql(statement):
    return catalog.psql("MIGRATION", statement)


source_operation = "1" * 32
retry_operation = "2" * 32
cli("queue:submit", "--mode=count", "--operation-id=" + source_operation)
assert sql("SELECT count(*) FROM fw_jobs") == "1"
source = int(sql("SELECT id FROM fw_jobs"))
assert sql(f"SELECT active,state,attempt,reason FROM fw_jobs WHERE id={source}") == "t|0|0|0"
retry = ("--job-id=" + str(source), "--operation-id=" + retry_operation)
assert cli("queue:retry", *retry, code=4) == "not_eligible"

# Only the disposable fixture administers this permission fault. The stock
# worker claims the real job and encounters PostgreSQL's denial when recording
# its receipt. Its failed transaction leaves the lease for later recovery.
sql("REVOKE INSERT (work_item_id) ON demo_work_receipts FROM framework_worker")
for generation in range(1, 4):
    failed = worker_turn()
    assert (failed["selected"], failed["errors"], failed["succeeded"]) == (1, 1, 0), failed
    assert sql(f"SELECT active,state,attempt,reason FROM fw_jobs WHERE id={source}") == f"t|1|{generation}|0"
    assert sql("SELECT count(*) FROM demo_work_receipts") == "0"
    assert not cli("queue:failed")["jobs"]
    assert cli("queue:retry", *retry, code=4) == "not_eligible"

    # Move only the two timestamps backwards equally. Keep the exact lease
    # interval and phase intact while avoiding three real 30-second sleeps.
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-30001,next_ms=next_ms-30001
                   WHERE id={source} AND active AND state=1 AND attempt={generation}
                   RETURNING (next_ms<=floor(extract(epoch FROM clock_timestamp())*1000))""") == "t"

exhausted = worker_turn()
assert (exhausted["selected"], exhausted["terminalized"], exhausted["errors"]) == (1, 1, 0), exhausted
original = sql(f"SELECT active,state,attempt,reason,payload, floor_ms,next_ms FROM fw_jobs WHERE id={source}")
assert original.startswith("f|3|3|2||")
failed_job, = cli("queue:failed")["jobs"]
assert (failed_job["id"], failed_job["failure"], failed_job["attempts"]) == (str(source), "exhausted", 3)
assert sql("SELECT count(*) FROM demo_work_receipts") == "0"

sql("GRANT INSERT (work_item_id) ON demo_work_receipts TO framework_worker")
lineage = cli("queue:retry", *retry)
target = int(lineage["target_job_id"])
assert target != source and lineage == {"status": "recorded", "source_job_id": str(source), "target_job_id": str(target)}
assert cli("queue:retry-status", *retry) == lineage
assert sql(f"SELECT mode,requested_delay_ms,pruned_job_id IS NULL FROM demo_work_items WHERE original_job_id={target}") == "count|0|t"
assert sql(f"SELECT active,state,attempt,reason FROM fw_jobs WHERE id={target}") == "t|0|0|0"
completed = worker_turn()
assert (completed["selected"], completed["succeeded"], completed["errors"]) == (1, 1, 0), completed
assert sql(f"SELECT active,state,attempt,reason,payload='' FROM fw_jobs WHERE id={target}") == "f|2|1|0|t"
assert sql("""SELECT i.original_job_id FROM demo_work_receipts r
              JOIN demo_work_items i ON i.id=r.work_item_id""") == str(target)
assert sql(f"SELECT active,state,attempt,reason,payload, floor_ms,next_ms FROM fw_jobs WHERE id={source}") == original
assert cli("queue:retry", *retry) == lineage
assert sql("SELECT count(*),(SELECT count(*) FROM fw_jobs), (SELECT physical FROM fw_job_gate) FROM demo_work_retries") == "1|2|2"
print("Stock worker exhausted a normally submitted job after three real receipt failures; operator retry committed a single replacement receipt.")
