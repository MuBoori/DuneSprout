"""Run the registered generated declaration through real PostgreSQL roles."""
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import cli, psql, require_owned_environment

demo, fixture, grants, *chain_grants = sys.argv[1:]
require_owned_environment()
if chain_grants:
    subprocess.run([fixture, "migrate"], check=True, timeout=30)
else:
    cli("migrate", executable=demo)
for name in ("framework_producer", "framework_worker", "framework_maintenance"):
    psql("ADMIN", f"CREATE ROLE {name} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {name}")
for grant in [grants, *chain_grants]:
    psql("MIGRATION", Path(grant).read_text())


def run(operation, role):
    uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                             dbname="framework_test", user="framework_" + role))
    return subprocess.check_output([fixture, operation], text=True, timeout=15,
                                   env=dict(os.environ, FRAMEWORK_TEST_SCAFFOLDED_JOB_URI=uri)).strip()


if chain_grants:
    assert run("chain-submit", "producer") == "waiting,dormant"
    assert run("chain-work", "worker") == "done"
    assert run("chain-status", "producer") == "succeeded,waiting"
    assert run("chain-work", "worker") == "done"
    assert run("chain-status", "producer") == "succeeded,succeeded"
    assert run("chain-work", "worker") == "empty"
    assert psql("MIGRATION", """SELECT count(*) FROM fw_jobs j
        JOIN demo_work_items i ON i.original_job_id=j.id AND i.op_key=j.op_key
        JOIN demo_work_receipts r ON r.work_item_id=i.id
        WHERE j.job_name='index_bookmarks' AND j.version=1 AND NOT j.active AND j.state=2""") == "2"
    print("Generated chain declaration delivered both steps in order with distinct durable receipts.")
else:
    assert run("submit", "producer") == "WAITING"
    assert run("submit", "producer") == "WAITING"
    assert psql("MIGRATION", "SELECT job_name,version,payload,state,attempt FROM fw_jobs") == "refresh_bookmarks|3|run|0|0"
    assert run("work", "worker") == "DONE"
    assert run("work", "worker") == "EMPTY"
    assert run("status", "producer") == "SUCCEEDED"
    assert psql("MIGRATION", "SELECT job_name,version,payload,state,attempt FROM fw_jobs") == "refresh_bookmarks|3||2|1"
    assert psql("MIGRATION", "SELECT count(*) FROM demo_work_receipts") == "1"
    print("Generated job submitted, claimed, decoded and settled through the durable queue.")
