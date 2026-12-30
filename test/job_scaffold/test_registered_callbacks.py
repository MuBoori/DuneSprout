"""Execute the same typed chain plan served by the installed starter's inspect command."""
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import psql, require_owned_environment

fixture, *grants = map(Path.resolve, map(Path, sys.argv[1:]))
require_owned_environment()
subprocess.run([fixture, "migrate"], check=True, timeout=30)
for name in ("framework_producer", "framework_worker", "framework_maintenance"):
    psql("ADMIN", f"CREATE ROLE {name} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {name}")
for grant in grants:
    psql("MIGRATION", grant.read_text())


def call(command, key="a"):
    role = "producer" if command in ("submit", "observe") else "worker"
    uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                            dbname="framework_test", user="framework_" + role))
    result = subprocess.run([fixture, command, key * 24], text=True, capture_output=True, timeout=15,
                            env=dict(os.environ, FRAMEWORK_TEST_SCAFFOLDED_JOB_URI=uri))
    assert (result.returncode, len(result.stderr)) == (0, 0), command
    return result.stdout.strip()


assert call("submit") == "waiting,dormant"
assert call("observe") == "waiting,dormant|dormant|dormant"
assert call("work-success") == call("work-failure") == "empty"
assert call("work-step") == "done"
assert call("observe") == "succeeded,waiting|dormant|dormant"
assert call("work-step") == "done"
assert call("observe") == "succeeded,succeeded|waiting|stopped"
assert call("work-success") == "done"
assert call("work-success") == call("work-failure") == "empty"
assert call("observe") == "succeeded,succeeded|succeeded|stopped"

assert call("submit", "b") == "waiting,dormant"
assert call("reject-step", "b") == "done"
assert call("observe", "b") == "failed,stopped|stopped|waiting"
assert call("work-failure", "b") == "done"
assert call("work-failure", "b") == call("work-success", "b") == "empty"
assert call("observe", "b") == "failed,stopped|stopped|succeeded"
receipts = psql("MIGRATION", """SELECT j.job_name,count(*) FROM fw_jobs j
    JOIN demo_work_items i ON i.original_job_id=j.id AND i.op_key=j.op_key
    JOIN demo_work_receipts r ON r.work_item_id=i.id
    GROUP BY j.job_name ORDER BY j.job_name""")
assert receipts == "finish_bookmarks|1\nindex_bookmarks|2\nrecord_bookmark_failure|1"
print("Generated registered plan executed each selected callback once with separate durable receipts.")
