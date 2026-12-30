"""Independent connections to a with_postgres.py disposable cluster."""
import concurrent.futures
import json
import time
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, fixture, composition, grants = sys.argv[1:]
fixture = str(Path(fixture).resolve())
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])


def producer_env(host):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user="framework_producer"))
    return dict(os.environ, FRAMEWORK_TEST_PRODUCER_URI=uri)


def sql(statement, role="framework_admin"):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-h", str(socket), "-U", role, "-d", "framework_test"],
                            input=statement, text=True, capture_output=True, timeout=10)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def call(action, key, mode="summary", delay=0):
    return subprocess.check_output([fixture, action, key, mode, str(delay)],
                                   env=producer_env(socket), text=True, timeout=10).strip()


def counts():
    return sql("SELECT physical,(SELECT count(*) FROM fw_jobs),(SELECT count(*) FROM demo_work_items) "
               "FROM fw_job_gate WHERE gate_key=1")


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(Path(grants).read_text(), "framework_migrator")
a, b, c, d = (letter * 32 for letter in "abcd")
assert call("status", a) == "not_observed"
assert call("submit", a.upper()) == call("submit", a, delay=-1) == "invalid"
assert call("submit", a, delay=2678400001) == "invalid"
with concurrent.futures.ThreadPoolExecutor(max_workers=6) as executor:
    assert list(executor.map(lambda _: call("submit", a, delay=37), range(6))) == ["committed"] * 6
assert counts() == "1|1|1"
assert sql("SELECT next_ms-floor_ms FROM fw_jobs") == "37"
assert call("submit", a, "count", 37) == call("status", a, delay=38) == "conflict"
sql("UPDATE fw_jobs SET lock_slot=99")
assert call("status", a, delay=37) == "committed"

# Deny the final domain write after insertion and the gate update.
sql("REVOKE INSERT(op_key,original_job_id,mode,requested_delay_ms) ON demo_work_items FROM framework_producer")
assert call("submit", b) == "unavailable"
assert counts() == "1|1|1" and call("status", b) == "not_observed"
sql(Path(grants).read_text(), "framework_migrator")

# A deferred uniqueness violation occurs during COMMIT. The DB runtime reports
# uncertainty. Independent observation sees neither the losing job nor the item.
sql("ALTER TABLE demo_work_items ADD UNIQUE(mode) DEFERRABLE INITIALLY DEFERRED")
assert call("submit", b) == "commit_unknown"
assert counts() == "1|1|1" and call("status", b) == "not_observed"
sql("ALTER TABLE demo_work_items DROP CONSTRAINT demo_work_items_mode_key")

# A future gate floor refuses fresh admission without creating evidence.
sql("UPDATE fw_job_gate SET floor_ms=253402300799999 WHERE gate_key=1")
assert call("submit", b) == "indeterminate" and counts() == "1|1|1"
sql("UPDATE fw_job_gate SET floor_ms=(SELECT floor_ms FROM fw_jobs) WHERE gate_key=1")

# Lose the real commit acknowledgement. The observation uses an independent primary connection.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([fixture, "submit", b, "count", "0"], env=producer_env(socket.parent / "ack"),
                          text=True, stdout=subprocess.PIPE) as child:
        assert gate.confirmed.wait(timeout=5)
        try:
            assert counts() == "2|2|2" and call("status", b, "count") == "committed"
        finally:
            gate.release.set()
        assert child.communicate(timeout=6)[0].strip() == "commit_unknown" and child.returncode == 0
assert gate.selected == 1 and not gate.errors and counts() == "2|2|2"

# Park a real status read on the domain table, after the gate and job lock.
# The worker cannot take that job until status has read its linked receipt.
base = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", str(socket), "-d", "framework_test"]
with subprocess.Popen([*base, "-U", "framework_admin"], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, text=True) as blocker:
    blocker.stdin.write("BEGIN; LOCK TABLE demo_work_items IN ACCESS EXCLUSIVE MODE; SELECT 17;\n")
    blocker.stdin.flush()
    assert blocker.stdout.readline().strip() == "17"
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
        reading = executor.submit(call, "status", b, "count")
        try:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if sql("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_producer' "
                       "AND wait_event_type='Lock' AND query LIKE '%demo_work_items%')") == "t":
                    break
                time.sleep(.02)
            else:
                raise AssertionError("status did not reach the domain read under lock")
            held = subprocess.run([*base, "-U", "framework_worker", "-v", "VERBOSITY=sqlstate"],
                                  input="SELECT id FROM fw_jobs WHERE op_key=repeat('b',32) FOR UPDATE NOWAIT",
                                  capture_output=True, text=True, timeout=5)
            assert held.returncode and "55P03" in held.stderr
        finally:
            blocker.stdin.write("ROLLBACK;\n"); blocker.stdin.flush()
        assert reading.result(timeout=4) == "committed"
    blocker.stdin.close()
    assert blocker.wait(timeout=5) == 0

# Fill all but one physical slot with unrelated retained terminal jobs.
sql("""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
       SELECT lpad(to_hex(i),32,'0'),'old.version',1,'',false,2,1,604800000,0,0,0
       FROM generate_series(1,4093) i;
       UPDATE fw_job_gate SET physical=4095""")
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
    assert sorted(executor.map(lambda key: call("submit", key), [c, d])) == ["committed", "full"]
assert call("submit", a, delay=37) == "committed" and counts() == "4096|4096|3"

# The job lock guards the receipt snapshot, including after settlement and verified pruning.
sql("""INSERT INTO demo_work_receipts(work_item_id) SELECT id FROM demo_work_items WHERE mode='count';
       UPDATE fw_jobs SET active=false,state=2,attempt=1,payload='',next_ms=floor_ms+604800000
       WHERE op_key=repeat('b',32)""")
assert call("status", b, "count") == "committed_effect"
sql("UPDATE demo_work_items SET pruned_job_id=original_job_id WHERE mode='count'")
assert call("submit", b, "count") == "indeterminate"
sql("DELETE FROM fw_jobs WHERE op_key=repeat('b',32); UPDATE fw_job_gate SET physical=physical-1")
assert call("submit", b, "count") == call("status", b, "count") == "pruned_effect"
sql("UPDATE demo_work_items SET pruned_job_id=original_job_id+1 WHERE mode='count'")
assert call("submit", b, "count") == "indeterminate"
assert counts() == "4095|4095|3"
print("Verified atomic submission, reconciliation, response loss and capacity as the producer role")

# Isolate composable tests from the retained-row capacity fixture above.
sql("TRUNCATE demo_work_retries,demo_work_receipts,demo_work_items,fw_jobs; UPDATE fw_job_gate SET physical=0,floor_ms=0")
sql("""CREATE TABLE queue_composition_fixture(marker bigint NOT NULL);
       INSERT INTO queue_composition_fixture VALUES (0);
       GRANT UPDATE(marker) ON queue_composition_fixture TO framework_producer""")
assert subprocess.check_output([str(Path(composition).resolve())], env=producer_env(socket),
                               text=True, timeout=15).strip() == "composed"
assert counts() == "3|3|3"
assert sql("SELECT bool_and(op_key=ANY(ARRAY[lpad(to_hex(5001),32,'0'),"
           "lpad(to_hex(5011),32,'0'),lpad(to_hex(5012),32,'0')])) FROM fw_jobs") == "t"
assert sql("SELECT marker=(SELECT id FROM fw_jobs WHERE op_key=lpad(to_hex(5011),32,'0')) "
           "FROM queue_composition_fixture") == "t"
print("Verified work/owner affinity, revocation, swallowed errors and same-transaction domain writes")

# A dropped acknowledgment on the caller's *outer* commit covers both the
# application's write and the producer's joins. Status issues no replay.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([str(Path(composition).resolve()), "uncertain"],
                          env=producer_env(socket.parent / "ack"), text=True, stdout=subprocess.PIPE) as child:
        assert gate.confirmed.wait(timeout=5)
        try:
            assert counts() == "4|4|4" and call("status", f"{5099:032x}", "count") == "committed"
            assert sql("SELECT marker=(SELECT id FROM fw_jobs WHERE op_key=lpad(to_hex(5099),32,'0')) "
                       "FROM queue_composition_fixture") == "t"
        finally:
            gate.release.set()
        assert child.communicate(timeout=6)[0].strip() == "commit_unknown" and child.returncode == 0
assert gate.selected == 1 and not gate.errors and counts() == "4|4|4"
