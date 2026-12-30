"""Verify the typed batch producer and its consumers on an owned private primary."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, fixture, grants = sys.argv[1:]
fixture = str(Path(fixture).resolve())
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
first = "a" * 24
second = "b" * 24


def sql(statement, role="framework_admin"):
    return subprocess.check_output(
        [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         "-h", str(socket), "-U", role, "-d", "framework_test"],
        input=statement, text=True, timeout=12).strip()


def env(role, host=socket):
    params = dict(host=str(host), dbname="framework_test", user="framework_" + role)
    return dict(os.environ, FRAMEWORK_TEST_BATCH_URI="postgresql:///?" + urlencode(params))


def call(operation, key=first, role="producer"):
    return subprocess.check_output([fixture, operation, key], text=True, env=env(role), timeout=12).strip()


def counts():
    return sql("SELECT physical,(SELECT count(*) FROM fw_jobs),"
               "(SELECT count(*) FROM batch_fixture_markers) FROM fw_job_gate")


def reset():
    sql("TRUNCATE fw_jobs,batch_fixture_markers; UPDATE fw_job_gate SET physical=0,floor_ms=0")


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for name in ["producer", "worker", "maintenance"]:
    sql(f"CREATE ROLE framework_{name} LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_{name}")
sql(Path(grants).read_text(), "framework_migrator")
sql("CREATE TABLE batch_fixture_markers(job_id bigint primary key); "
    "GRANT SELECT,INSERT ON batch_fixture_markers TO framework_producer")

assert call("qualify") == "qualified" and counts() == "0|0|0"
assert call("eight") == "eight" and counts() == "8|8|0"
assert sql("SELECT count(DISTINCT floor_ms),count(DISTINCT op_key) FROM fw_jobs") == "1|8"
reset()
assert call("late_fail") == "refused" and counts() == "0|0|0"
sql("ALTER TABLE fw_jobs ADD CONSTRAINT fixture_fail_second CHECK(right(op_key,2) <> '01')")
assert call("append") == "refused" and counts() == "0|0|0"
sql("ALTER TABLE fw_jobs DROP CONSTRAINT fixture_fail_second")
sql("INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)"
    " SELECT lpad(to_hex(n),32,'0'),'legacy.queued',1,'value',true,0,0,0,0,0,0 "
    "FROM generate_series(1,4095) AS n; UPDATE fw_job_gate SET physical=4095")
assert call("append") == "full" and counts() == "4095|4095|0"
reset()
with ThreadPoolExecutor(max_workers=4) as executor:
    results = list(executor.map(lambda _: call("publish"), range(4)))
assert results.count("inserted") == 1 and results.count("observed") == 3 and counts() == "2|2|2"
history = "0/demo.fixture.index/1/one,1/demo.fixture.audit/1/one"
assert call("show_v2") == history
assert sql("SELECT count(DISTINCT floor_ms)=1 AND bool_and(next_ms=floor_ms) FROM fw_jobs") == "t"
assert call("append") == "refused" and counts() == "2|2|2"

# Hold slot 1. The status reader locks slot 0 first and waits at slot 1.
# A real SKIP LOCKED worker cannot acquire slot 0 in that interval.
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", str(socket), "-U", "framework_admin", "-d", "framework_test"]
with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
    blocker.stdin.write("BEGIN; SELECT pg_backend_pid() FROM fw_jobs WHERE job_name='demo.fixture.audit' FOR UPDATE;\n")
    blocker.stdin.flush()
    locker_pid = int(blocker.stdout.readline())
    assert locker_pid > 0
    with ThreadPoolExecutor(max_workers=1) as executor:
        snapshot = executor.submit(call, "show_v2")
        try:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if sql("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_producer' "
                       f"AND {locker_pid}=ANY(pg_blocking_pids(pid)))") == "t":
                    break
                time.sleep(.02)
            else:
                raise AssertionError(("missing producer wait", snapshot.result() if snapshot.done() else "running",
                                      sql("SELECT state,wait_event_type,wait_event FROM pg_stat_activity "
                                          "WHERE usename='framework_producer'")))
            assert call("claim_v1", role="worker") == "empty"
        finally:
            blocker.stdin.write("ROLLBACK;\n")
            blocker.stdin.flush()
        assert snapshot.result(timeout=8) == history
    blocker.communicate(timeout=6)

# Probe an unplanned seventh slot and refuse a fresh append against the orphan.
sql(f"UPDATE fw_jobs SET op_key='event:{second}07' WHERE op_key='event:{first}01'")
assert call("show_v2", second) == "7/demo.fixture.audit/1/one"
assert call("append", second) == "refused" and counts() == "2|2|2"
sql(f"UPDATE fw_jobs SET op_key='event:{first}01' WHERE op_key='event:{second}07'")
assert call("claim_v2", role="worker") == "empty"
for malformed in ["c" * 32, "event:" + second + "01", "event:" + second + "0A"]:
    sql(f"UPDATE fw_jobs SET op_key='{malformed}' WHERE job_name='demo.fixture.index'")
    assert call("claim_v1", role="worker") == "repair"
    assert sql("SELECT state,attempt FROM fw_jobs WHERE job_name='demo.fixture.index'") == "0|0"
sql(f"UPDATE fw_jobs SET op_key='event:{first}00' WHERE job_name='demo.fixture.index'")
assert call("claim_v1", role="worker") == "claimed"
sql("UPDATE fw_jobs SET state=2,active=false,attempt=1,payload='',floor_ms=0,next_ms=604800000")
assert call("prune_missing", role="maintenance") == call("prune_legacy", role="maintenance") == "blocked"
assert call("prune_wrong", role="maintenance") == call("prune_legacy_known", role="maintenance") == "repair"
sql(f"UPDATE fw_jobs SET op_key='event:{second}01' WHERE job_name='demo.fixture.index'")
assert call("prune", role="maintenance") == "repair" and counts() == "2|2|2"
sql(f"UPDATE fw_jobs SET op_key='event:{first}00' WHERE job_name='demo.fixture.index'")
assert call("prune", role="maintenance") == "pruned" and counts() == "1|1|2"
assert call("prune", role="maintenance") == "pruned" and counts() == "0|0|2"

# Lose the acknowledgement from a committed append. Another producer can see
# precisely two jobs and both fixture mappings before the first caller returns.
reset()
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([fixture, "append", first], env=env("producer", socket.parent / "ack"),
                          stdout=subprocess.PIPE, text=True) as writer:
        try:
            assert gate.confirmed.wait(timeout=8)
            assert counts() == "2|2|2" and call("show_v2") == history
        finally:
            gate.release.set()
        assert writer.communicate(timeout=8)[0].strip() == "unknown" and writer.returncode == 0
assert gate.selected == 1 and not gate.errors and counts() == "2|2|2"
print("Bounded atomic batch, historical observation, scoped rollback and exact key consumers verified")
