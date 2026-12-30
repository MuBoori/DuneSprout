"""Three service processes with separate role credentials share one disposable database."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

demo, producer, worker, maintenance, grants = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(query, user="framework_admin"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-U", user, "-h", socket, "-d", "framework_test"], input=query,
                          text=True, capture_output=True, check=True, timeout=10).stdout.strip()


def service(role, executable, *args):
    uri = "postgresql:///?" + urlencode(dict(dbname="framework_test", user="framework_" + role, host=socket))
    return subprocess.check_output([executable, *args], timeout=15, text=True,
        env=dict(os.environ, **{"FRAMEWORK_TEST_" + role.upper() + "_URI": uri})).strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ["framework_worker", "framework_maintenance", "framework_producer"]:
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(Path(grants).read_text(), "framework_migrator")
key = "12000000000000000000000000000003"
def command(action):
    return service("producer", producer, action, key, "summary", "0")

assert command("status") == "not_observed"
assert command("submit") == "committed"
assert service("worker", worker) == "processed"
assert service("worker", worker) == "empty"
assert command("status") == command("submit") == "committed_effect"
assert service("maintenance", maintenance, "32") == "0 empty"
assert sql("SELECT physical,(SELECT count(*) FROM demo_work_receipts) FROM fw_job_gate") == "1|1"
# Advance only this disposable fixture to the retention boundary.
sql("UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE state=2")
assert service("maintenance", maintenance, "32") == "1 empty"
assert command("status") == command("submit") == "pruned_effect"
assert sql("SELECT physical,(SELECT count(*) FROM demo_work_receipts) FROM fw_job_gate") == "0|1"
print("submitted, processed, deduplicated and pruned through separate PostgreSQL roles")
