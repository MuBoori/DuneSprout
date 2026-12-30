"""Exercise durable queue dispatch using two real PostgreSQL orchestrators."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import select
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
import test_account_catalog as catalog

catalog.require_owned_environment()
fixture, demo, queue_grants = (Path(path).resolve() for path in sys.argv[1:])
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
catalog.CLI = str(demo)


def uri(role, host=socket):
    return "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user=role))


for role in ("framework_producer", "framework_worker", "framework_maintenance", "framework_schedule_runner"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")


def sql(statement):
    return catalog.psql("MIGRATION", statement)


def process(args, env):
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and not result.stderr, (args, result.stderr)
    return json.loads(result.stdout) if result.stdout else None


env = dict(os.environ, FRAMEWORK_TEST_SCHEDULER_URI=uri("framework_schedule_runner"),
           FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker"),
           FRAMEWORK_TEST_ENABLE_SCHEDULE="yes")
process([fixture, "migrate"], env)
sql(queue_grants.read_text())
catalog.psql("ADMIN", "GRANT framework_producer TO framework_schedule_runner")
sql("""
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence),
  UPDATE (last_minute,sequence) ON fw_schedule_slots_v1 TO framework_schedule_runner;
GRANT SELECT (ring_slot,schedule_slot,minute,job_id), INSERT (ring_slot,schedule_slot,minute,job_id),
  UPDATE (minute,job_id) ON fw_schedule_receipts_v1 TO framework_schedule_runner;
""")
os.environ["FRAMEWORK_TEST_SCHEDULER_URI"] = env["FRAMEWORK_TEST_SCHEDULER_URI"]
for denied in ("UPDATE fw_schedule_slots_v1 SET enabled=1", "DELETE FROM fw_schedule_receipts_v1",
               "UPDATE fw_schedule_slots_v1 SET pin_e=0", "UPDATE fw_jobs SET state=3", "INSERT INTO demo_work_receipts(work_item_id) VALUES (1)"):
    catalog.psql("SCHEDULER", denied, error="42501")


def invoke(*args, setting=env):
    return process([fixture, *map(str,args)], setting)


offline = invoke("list", setting={})
assert [entry["name"] for entry in offline] == ["concurrent", "rotating", "uncertain"]
assert all(entry["timezone"] == "UTC" and entry["missed_ticks"] == "skip" and "payload" not in entry
           for entry in offline)
pins = sql("""SELECT lpad(to_hex(pin_a),15,'0') || lpad(to_hex(pin_b),15,'0') ||
                   lpad(to_hex(pin_c),15,'0') || lpad(to_hex(pin_d),15,'0') || lpad(to_hex(pin_e),4,'0')
              FROM fw_schedule_slots_v1 ORDER BY slot""").splitlines()
assert pins == [entry["checksum"] for entry in sorted(offline, key=lambda entry: entry["slot"])]
assert invoke("run", "concurrent") == {"state": "disabled"}
sql("UPDATE fw_schedule_slots_v1 SET enabled=1,maintenance=1 WHERE slot=1")
assert invoke("run", "concurrent", setting=dict(env, FRAMEWORK_TEST_ENABLE_SCHEDULE="no")) == {"state": "disabled"}
assert invoke("run", "concurrent") == {"state": "maintenance"}
assert invoke("run", "altered") == {"state": "invalid_database_value"}
# Mutate only the final SHA-256 word. The prefix is exactly the original pin.
sql("UPDATE fw_schedule_slots_v1 SET pin_e=pin_e+1 WHERE slot=1")
assert invoke("run", "concurrent") == {"state": "invalid_database_value"}
assert invoke("status", "concurrent", 0) == {"state": "invalid_database_value"}
sql("UPDATE fw_schedule_slots_v1 SET pin_e=pin_e-1 WHERE slot=1")
assert sql("SELECT count(*) FROM fw_jobs") == "0"
sql("UPDATE fw_schedule_slots_v1 SET maintenance=0 WHERE slot=1")

# Start both processes with enough time left in one real database minute.
remaining = int(sql("SELECT 60000-mod(floor(extract(epoch FROM clock_timestamp())*1000)::bigint,60000)"))
if remaining < 5_000:
    time.sleep(remaining / 1000 + .1)
# Hold the scheduler lock through an independent connection. Observe real
# contention before disconnecting the owner without a COMMIT.
locker_cmd = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAt", "-v", "ON_ERROR_STOP=1",
              os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
with subprocess.Popen(locker_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as locker:
    try:
        locker.stdin.write("BEGIN; SELECT 'locked' FROM fw_schedule_slots_v1 WHERE slot=1 FOR UPDATE;\n")
        locker.stdin.flush()
        assert select.select([locker.stdout], [], [], 5)[0]
        assert locker.stdout.readline().strip() == "locked"
        with ThreadPoolExecutor(max_workers=2) as pool:
            running = [pool.submit(invoke, "run", "concurrent") for _ in range(2)]
            try:
                stop = time.monotonic() + 3
                blocked = "0"
                while blocked == "0" and time.monotonic() < stop:
                    blocked = catalog.psql("ADMIN", """SELECT count(*) FROM pg_stat_activity
                       WHERE usename='framework_schedule_runner' AND wait_event_type='Lock'""")
                    if blocked == "0":
                        time.sleep(.01)
                assert blocked != "0", "no real scheduler row-lock waiter"
                assert sql("SELECT count(*) FROM fw_jobs") == "0"
            finally:
                locker.terminate()
                locker.wait(timeout=5)
            reports = [pending.result() for pending in running]
    finally:
        if locker.poll() is None:
            locker.kill()
            locker.wait(timeout=5)
assert sorted(report["state"] for report in reports) == ["already_dispatched", "dispatched"], reports
first = reports[0]
assert reports[1]["job_id"] == first["job_id"] and reports[1]["minute"] == first["minute"]
assert invoke("status", "concurrent", first["minute"]) == dict(first, state="recorded")
assert sql("SELECT count(*),(SELECT count(*) FROM fw_schedule_receipts_v1) FROM fw_jobs") == "1|1"

# Force the receipt write to fail and verify the queued job, gate charge and
# scheduler head roll back before testing independent acknowledgement loss.
sql("UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=2")
cols = "(ring_slot,schedule_slot,minute,job_id)"
sql(f"REVOKE INSERT {cols} ON fw_schedule_receipts_v1 FROM framework_schedule_runner")
assert invoke("run", "uncertain")["state"] not in ("dispatched", "already_dispatched")
assert sql("SELECT sequence FROM fw_schedule_slots_v1 WHERE slot=2") == "0"
assert sql("SELECT count(*),(SELECT physical FROM fw_job_gate) FROM fw_jobs") == "1|1"
sql(f"GRANT INSERT {cols} ON fw_schedule_receipts_v1 TO framework_schedule_runner")
proxy = dict(env, FRAMEWORK_TEST_SCHEDULER_URI=uri("framework_schedule_runner", socket.parent / "ack"))
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([fixture,"run","uncertain"], env=proxy, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as child:
        try:
            assert gate.confirmed.wait(8) and child.poll() is None
            minute = sql("SELECT last_minute FROM fw_schedule_slots_v1 WHERE slot=2")
            observed = invoke("status", "uncertain", minute)
            assert observed["state"] == "recorded" and observed["minute"] == minute
        finally:
            gate.release.set()
        stdout,stderr = child.communicate(timeout=8)
        assert child.returncode == 0 and not stderr
        assert json.loads(stdout) == {"state":"commit_unknown","minute":minute}
assert gate.selected == 1 and not gate.errors
assert sql("SELECT count(*),(SELECT count(*) FROM fw_schedule_receipts_v1) FROM fw_jobs") == "2|2"

worked = process([demo,"queue:work","--slots=1","--max-jobs=2","--max-seconds=10","--json"], env)
assert worked["data"]["succeeded"] == 2
assert sql("SELECT count(*) FROM demo_work_receipts") == "2"

# Build a prior history in an isolated slot without changing the clock. The
# next ordinary orchestrator turn must rotate the oldest receipt and retain
# the real committed receipt in the other slot.
cut = int(sql("SELECT floor(extract(epoch FROM clock_timestamp())/60)::bigint"))
sql(f"""UPDATE fw_schedule_slots_v1 SET enabled=1,last_minute={cut}-1,sequence=32 WHERE slot=3;
INSERT INTO fw_schedule_receipts_v1(ring_slot,schedule_slot,minute,job_id)
SELECT 64+n,3,{cut}-33+n,1000+n FROM generate_series(1,32) AS n""")
advanced = invoke("run", "rotating")
assert advanced["state"] == "dispatched", advanced
assert invoke("status", "rotating", cut - 32) == {"state":"evidence_expired"}
assert invoke("status", "rotating", cut - 31)["job_id"] == "1002"
assert invoke("status", "uncertain", minute) == observed
assert sql("SELECT count(*) FROM fw_schedule_receipts_v1 WHERE schedule_slot=3") == "32"
assert sql("SELECT count(*) FROM fw_jobs") == "3"
print("Real scheduler processes serialized the same minute, reconciled lost COMMIT, and dispatched registered worker jobs.")
