"""Exercise stock workers on a dedicated SQL-backed scheduled job."""
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

catalog.require_owned_environment()
fixture, queue_grants = (Path(value).resolve() for value in sys.argv[1:])
socket_dir = os.environ["FRAMEWORK_TEST_SOCKET"]


def uri(role):
    return "postgresql:///?" + urlencode(dict(host=socket_dir, dbname="framework_test", user=role))


for role in ("framework_schedule_runner", "framework_worker", "framework_producer", "framework_maintenance"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")

env = dict(os.environ, MUTEX_RUNNER_URI=uri("framework_schedule_runner"), MUTEX_WORKER_URI=uri("framework_worker"))
os.environ["FRAMEWORK_TEST_SCHEDULER_URI"] = env["MUTEX_RUNNER_URI"]
os.environ["FRAMEWORK_TEST_WORKER_URI"] = env["MUTEX_WORKER_URI"]


def sql(statement):
    return catalog.psql("MIGRATION", statement)


def invoke(*args):
    result = subprocess.run([fixture, *args], env=env, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and not result.stderr, (args, result.stdout, result.stderr)
    return result.stdout.strip()


def start(*args):
    return subprocess.Popen([fixture, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            stdin=subprocess.PIPE, text=True)


def expect_barrier(child, marker):
    assert select.select([child.stdout], [], [], 5)[0], marker
    assert child.stdout.readline().strip() == marker, child.poll()


def reap(child):
    if child.poll() is None:
        child.kill()
    child.communicate(timeout=8)


def eventually(check, seconds, label):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(.25)
    raise AssertionError(label)


def clock_ms():
    return int(sql("SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint"))


def owner():
    return tuple(map(int, sql("SELECT owner_job,generation,floor_ms,expires_ms FROM fw_job_execution_mutex_v1").split("|")))


def job_state(job):
    return tuple(map(int, sql(f"SELECT state,attempt,floor_ms,next_ms FROM fw_jobs WHERE id={job}").split("|")))


def receipts():
    return int(sql("SELECT count(*) FROM demo_work_receipts"))


assert invoke("migrate") == ""
sql(queue_grants.read_text())
catalog.psql("ADMIN", "GRANT framework_producer TO framework_schedule_runner")
sql("""
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence),
  UPDATE (last_minute,sequence) ON fw_schedule_slots_v1 TO framework_schedule_runner;
GRANT SELECT (ring_slot,schedule_slot,minute,job_id), INSERT (ring_slot,schedule_slot,minute,job_id),
  UPDATE (minute,job_id) ON fw_schedule_receipts_v1 TO framework_schedule_runner;
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,owner_job,generation,floor_ms,expires_ms),
  UPDATE (owner_job,generation,floor_ms,expires_ms) ON fw_job_execution_mutex_v1 TO framework_worker;
UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=1;
""")
catalog.psql("SCHEDULER", "SELECT owner_job FROM fw_job_execution_mutex_v1", error="42501")
catalog.psql("WORKER", "UPDATE fw_job_execution_mutex_v1 SET pin_e=pin_e+1", error="42501")

first = invoke("dispatch").split()
assert first[0] == "DISPATCHED", first
first_tick, first_id = map(int, first[1:])
eventually(lambda: clock_ms() // 60_000 > first_tick, 65, "second real schedule minute")
second = invoke("dispatch").split()
assert second[0] == "DISPATCHED", second
second_tick, second_id = map(int, second[1:])
assert second_tick > first_tick and second_id > first_id and receipts() == 0

# An unprovisioned or substituted identity cannot claim or spend an attempt.
sql("UPDATE fw_job_execution_mutex_v1 SET pin_e=pin_e+1")
assert int(invoke("worker", "normal").split()[-1]) == 1
assert job_state(first_id)[:2] == (0,0) and job_state(second_id)[:2] == (0,0)
sql("UPDATE fw_job_execution_mutex_v1 SET pin_e=pin_e-1")

stale = start("stale")
crashed = None
try:
    expect_barrier(stale, "LEASE")
    first_owner = owner()
    assert first_owner[:2] == (first_id, 1) and first_owner[2:] == job_state(first_id)[2:]
    assert invoke("worker", "normal") == "0 0 0 0 0"
    assert job_state(second_id)[:2] == (0,0) and receipts() == 0
    eventually(lambda: clock_ms() >= first_owner[3], 34, "original lease expiry")

    crashed = start("worker", "hold")
    expect_barrier(crashed, "HANDLER")
    fresh_owner = owner()
    assert fresh_owner[:2] == (second_id,1), fresh_owner
    stale.stdin.write("resume\n")
    stale.stdin.flush()
    stdout, stderr = stale.communicate(timeout=8)
    assert stale.returncode == 0 and stdout.strip() == "FENCED" and not stderr, (stdout, stderr)
    after_stale = owner()
    assert after_stale[:2] == fresh_owner[:2] and after_stale[3] >= fresh_owner[3] and receipts() == 0
    eventually(lambda: owner()[3] > fresh_owner[3], 9, "stock heartbeat extended the execution fence")
    renewed = owner()
    assert renewed[:2] == (second_id,1)
    assert sql("""
      SELECT m.floor_ms=j.floor_ms AND m.expires_ms=j.next_ms
      FROM fw_job_execution_mutex_v1 m JOIN fw_jobs j ON j.id=m.owner_job
    """) == "t"
    crashed.kill()
    crashed.communicate(timeout=5)
    final_owner = owner()
    assert final_owner[:2] == renewed[:2] and final_owner[3] >= renewed[3]
    assert invoke("worker", "normal") == "0 0 0 0 0"
    assert owner() == final_owner and receipts() == 0
    eventually(lambda: clock_ms() >= final_owner[3], 34, "crashed worker lease expiry")
finally:
    if stale.poll() is None:
        reap(stale)
    if crashed is not None and crashed.poll() is None:
        reap(crashed)

# A normal retry releases the mutex. Two stock worker restarts eventually
# settle both durable jobs, each with one checked business receipt.
assert invoke("worker", "retry") == "1 0 1 0 0"
assert owner()[:2] == (0,0) and owner()[3] == 0 and receipts() == 0
eventually(lambda: invoke("worker", "normal") == "1 1 0 0 0", 12, "first retried business receipt")
eventually(lambda: invoke("worker", "normal") == "1 1 0 0 0", 12, "second retried business receipt")
assert owner()[:2] == (0,0) and owner()[3] == 0
assert receipts() == 2 and job_state(first_id)[0] == job_state(second_id)[0] == 2
assert sql("""
 SELECT count(*) FROM demo_work_receipts r
 JOIN demo_work_items i ON i.id=r.work_item_id
 JOIN fw_schedule_receipts_v1 s ON s.job_id=i.original_job_id
""") == "2"
print("Two actual schedule occurrences used one durable execution mutex across competing workers, renewal, stale effect and release, crash, retry and two verified business receipts.")
