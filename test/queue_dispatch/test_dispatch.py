"""Exercise dispatcher admission, slot ownership and signals on owned PostgreSQL."""
from contextlib import contextmanager
from pathlib import Path
import os
import select
import signal
import subprocess
import sys
import time
import json
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from test_account_catalog import cli, psql, require_owned_environment

fixture, demo, grants, trace_grants = sys.argv[1:]
require_owned_environment()
cli("migrate", executable=demo)
psql("ADMIN", """CREATE ROLE framework_worker LOGIN; CREATE ROLE framework_producer LOGIN;
    CREATE ROLE framework_maintenance LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_worker,framework_producer,framework_maintenance""")
psql("MIGRATION", Path(grants).read_text())
sql = lambda statement: psql("MIGRATION", statement)


def seed(total=1, version=1, payload="summary"):
    sql(f"""WITH ins AS (INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,
                 next_ms,floor_ms,reason,lock_slot)
            SELECT lpad(to_hex(i),32,'0'),'dispatch.test',{version},'{payload}',true,0,0,0,0,0,0
            FROM generate_series(1,{total}) i RETURNING id,op_key)
        INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
            SELECT op_key,id,'summary',0 FROM ins""")


def reset():
    sql("TRUNCATE demo_work_retries,demo_work_receipts,demo_work_items,fw_jobs")


def line(proc, seconds=10):
    if not select.select([proc.stdout], [], [], seconds)[0]:
        raise TimeoutError("dispatcher fixture")
    value = proc.stdout.readline().decode("ascii").strip()
    if not value:
        raise AssertionError("dispatcher stopped")
    return value


@contextmanager
def run(mode="fast", versions=1, slots=4, jobs=1, seconds=10, endpoint="direct"):
    proc = subprocess.Popen([fixture, mode, str(versions), str(slots), str(jobs), str(seconds), endpoint],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        assert line(proc) == "READY"
        yield proc
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=3)


def collect(proc, final, seconds=10):
    """Read fixture lines up to the final marker, returning logs and the marker fields."""
    logs = []
    while True:
        data = line(proc, seconds)
        if data.startswith("LOG "):
            logs.append(dict(field.split("=", 1) for field in data[4:].split()))
        elif data.startswith(final + " "):
            assert proc.wait(timeout=3) == 0
            return logs, data.split()[1:]
        else:
            raise AssertionError("unexpected dispatcher fixture line")


def expire_leases():
    sql("UPDATE fw_jobs SET floor_ms=floor_ms-30001,next_ms=next_ms-30001 WHERE state=1")


def finish(proc, seconds=10):
    data = line(proc, seconds).split()
    assert data[0] == "END" and proc.wait(timeout=3) == 0
    keys = ["selected", "succeeded", "rejected", "released", "terminalized", "lost", "unknown", "errors", "failed"]
    result = {**dict(zip(keys, map(int, data[1:10]))), "stop": data[10], "handlers": int(data[11]),
              "peak": int(data[12]), "renewals": int(data[13]),
              "probes": [] if len(data) == 14 else list(map(int, data[14].split(",")))}
    assert result["failed"] == 0, result
    return result


with run(jobs=99, seconds=1) as proc:
    result = finish(proc)
    assert result["stop"] == "time" and result["probes"] == [1] * len(result["probes"])
    assert 1 <= len(result["probes"]) <= 4 and result["selected"] == 0

seed(version=9)
before = time.monotonic()
with run(versions=9) as proc:
    result = finish(proc)
    assert result["probes"] == list(range(1, 10)) and result["succeeded"] == 1
    assert time.monotonic() - before >= .5
reset()

seed(2)
sql("UPDATE fw_jobs SET version=2 WHERE op_key=lpad('2',32,'0')")
with run("twice", versions=2) as proc:
    result = finish(proc)
    assert result["probes"] == [1, 2] and result["handlers"] == 2 and result["succeeded"] == 1
reset()

seed(15)
with run("slow", slots=3, jobs=7) as proc:
    result = finish(proc)
    assert result["stop"] == "jobs" and result["selected"] == result["succeeded"] == 7
    assert result["peak"] == 3 and len(result["probes"]) == 7
assert sql("SELECT count(*) FROM demo_work_receipts") == "7"
assert sql("SELECT count(*) FROM fw_jobs WHERE attempt=0") == "8"
reset()

seed(12, payload="broken")
with run(jobs=3) as proc:
    result = finish(proc)
    assert result["selected"] == result["terminalized"] == 3
    assert result["handlers"] == 0 and len(result["probes"]) == 3
reset()

for mode, counter in [("retry", "released"), ("reject", "rejected")]:
    seed()
    with run(mode) as proc:
        assert finish(proc)[counter] == 1
    reset()

seed()
with run("overlap") as proc:
    assert finish(proc)["succeeded"] == 1
reset()

# A handler can catch cooperative cancellation during cleanup and return a
# disposition. After the drain cutoff only fenced release is permitted.
seed()
with run("catch_drain") as proc:
    assert line(proc) == "PARKED"
    result = finish(proc, 15)
    assert result["released"] == 1 and result["succeeded"] == 0
assert sql("SELECT state,attempt FROM fw_jobs") == "0|1"
assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
reset()

# A real signal received during an already-committed probe releases its lease
# before handler entry. A second signal during the same scope stays idempotent.
seed()
with run("claim_barrier") as proc:
    assert line(proc) == "BARRIER"
    proc.send_signal(signal.SIGTERM)
    proc.send_signal(signal.SIGINT)
    proc.stdin.write(b"GO\n"); proc.stdin.flush()
    result = finish(proc)
    assert result["stop"] == "signal" and result["handlers"] == 0 and result["released"] == 1
assert sql("SELECT state,attempt FROM fw_jobs") == "0|1"
reset()

# No further probes while all slots are occupied. Renewals continue while the
# single parked handler owns its lease and during the cooperative drain.
seed(2)
with run("signal_drain", slots=1, jobs=2, seconds=60) as proc:
    assert line(proc) == "PARKED"
    assert line(proc) == "RENEWED"
    floor = int(sql("SELECT floor_ms FROM fw_jobs WHERE state=1"))
    before = time.monotonic()
    proc.send_signal(signal.SIGINT)
    proc.stdin.write(b"DRAIN\n"); proc.stdin.flush()
    assert line(proc) == "RENEWED"
    assert int(sql("SELECT floor_ms FROM fw_jobs WHERE state=1")) > floor
    # The second heartbeat committed and parked outside PostgreSQL. The
    # following renew_wait case exercises cancellation inside a transaction.
    result = finish(proc, 15)
    assert result["released"] == 1 and result["stop"] == "signal" and result["probes"] == [1], result
    assert result["renewals"] == 2 and result["unknown"] == result["lost"] == 0, result
    assert time.monotonic() - before >= 9.8
assert sql("SELECT count(*) FROM fw_jobs WHERE state=0 AND attempt=1") == "1"
assert sql("SELECT count(*) FROM fw_jobs WHERE attempt=0") == "1"
reset()

# Hard drain also interrupts a heartbeat that is already waiting on PostgreSQL.
# Its uncertain transaction cannot authorize settlement or a release.
seed()
with run("renew_wait") as proc:
    assert line(proc) == "PARKED"
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_MIGRATION_URI"]],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as locker:
        locker.stdin.write(b"BEGIN; SELECT pg_backend_pid() FROM fw_jobs LIMIT 1 FOR UPDATE;\n")
        blocking_pid = int(line(locker))
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if psql("ADMIN", f"""SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_worker'
                     AND wait_event_type='Lock' AND {blocking_pid}=ANY(pg_blocking_pids(pid)))""") == "t":
                break
            time.sleep(.08)
        else:
            raise AssertionError("heartbeat did not reach the database wait")
        result = finish(proc, 9)
        assert result["stop"] == "unknown" and result["unknown"] == 1 and result["released"] == 0
        locker.stdin.write(b"ROLLBACK;\n\\q\n")
assert sql("SELECT state,attempt FROM fw_jobs") == "1|1"
reset()

# A heartbeat queued for the only connection must not enter its transaction
# after the cutoff. No statement ran, so the quiesced lease can be released.
seed()
with run("pool_wait") as proc:
    assert line(proc) == "PARKED"
    result = finish(proc, 17)
    assert result["released"] == 1 and result["unknown"] == result["renewals"] == 0
assert sql("SELECT state,attempt FROM fw_jobs") == "0|1"
reset()

# A cancelled handler gets the 20-second execution budget when admissions stay
# open. SIGTERM after its first release ends this run before a retry is due.
seed()
with run("park", slots=1, jobs=3, seconds=60) as proc:
    assert line(proc) == "PARKED"
    before = time.monotonic()
    deadline = before + 24
    while time.monotonic() < deadline:
        if sql("SELECT state,attempt FROM fw_jobs") == "0|1":
            break
        time.sleep(.08)
    else:
        raise AssertionError("missing cooperative handler deadline")
    proc.send_signal(signal.SIGTERM)
    result = finish(proc)
    assert result["released"] == 1 and result["handlers"] == 1 and time.monotonic() - before >= 19.5
reset()

# Lose the actual claim COMMIT acknowledgement. No subsequent probe or handler
# is allowed after this outcome, including with unused execution slots.
seed(2)
with owned_gate() as gate:
    gate.armed.set()
    with run(endpoint="ack") as proc:
        assert gate.confirmed.wait(timeout=5)
        assert sql("SELECT count(*) FROM fw_jobs WHERE state=1") == "1"
        gate.release.set()
        result = finish(proc)
        assert result["stop"] == "unknown" and result["unknown"] == 1
        assert result["selected"] == result["handlers"] == 0 and result["probes"] == [1]
    assert not gate.errors and gate.selected == 1
# The final admitted handler can commit its receipt but lose acknowledgment.
# Report its unknown outcome even though reaching the job budget began drain.
reset()
seed()
with owned_gate() as gate, run("effect_barrier", endpoint="ack") as proc:
    assert line(proc) == "BARRIER"
    gate.armed.set()
    proc.stdin.write(b"GO\n"); proc.stdin.flush()
    assert gate.confirmed.wait(timeout=5)
    assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
    gate.release.set()
    result = finish(proc)
    assert result["selected"] == result["handlers"] == result["unknown"] == 1
    assert result["stop"] == "unknown" and result["succeeded"] == 0
    assert result["probes"] == [1] and not gate.errors and gate.selected == 1
assert sql("SELECT state,attempt FROM fw_jobs") == "1|1"
reset()

# A handler that raises after its receipt commit lost acknowledgement is
# counted unknown, not failed, and stops the run as indeterminate.
seed()
with owned_gate() as gate, run("unknown_raise", endpoint="ack") as proc:
    assert line(proc) == "BARRIER"
    gate.armed.set()
    proc.stdin.write(b"GO\n"); proc.stdin.flush()
    assert gate.confirmed.wait(timeout=5)
    assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
    gate.release.set()
    result = finish(proc)
    assert result["selected"] == result["handlers"] == result["unknown"] == 1, result
    assert result["stop"] == "unknown" and result["succeeded"] == result["errors"] == 0, result
    assert not gate.errors and gate.selected == 1
assert sql("SELECT state,attempt FROM fw_jobs") == "1|1"
reset()

# Interrupt an owned receipt transaction at drain expiry. A fresh read is the
# only source of durable evidence; the dispatcher reports uncertainty and
# cannot automatically settle or replay the interrupted operation.
seed()
with run("pending_effect") as proc:
    assert line(proc) == "EFFECT_PENDING"
    result = finish(proc, 15)
    assert result["stop"] == "unknown" and result["unknown"] == 1
    assert result["succeeded"] == result["released"] == result["lost"] == 0
assert sql("SELECT count(*) FROM demo_work_receipts") == "0"
assert sql("SELECT state,attempt FROM fw_jobs") == "1|1"

SENTINEL = b"dispatch-handler-sentinel-7f3a"


def captured(mode, slots, jobs, after_parked=None):
    """Run the fixture to exit, capturing both streams. The handler exception
    message is a sentinel that must never reach either stream."""
    proc = subprocess.Popen([fixture, mode, "1", str(slots), str(jobs), "20", "direct"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
    try:
        early = []
        if after_parked:
            early = [line(proc), line(proc)]
            assert early == ["READY", "PARKED"], early
            after_parked()
        out, err = proc.communicate(timeout=40)
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=3)
    assert SENTINEL not in out and SENTINEL not in err, mode
    lines = early + out.decode().splitlines()
    assert proc.returncode == 0 and lines[0] == "READY", (mode, proc.returncode, lines[-1:])
    logs = [dict(f.split("=", 1) for f in entry[4:].split()) for entry in lines if entry.startswith("LOG ")]
    return logs, [entry.split() for entry in lines if not entry.startswith("LOG ")][1:]


# Shutdown and fatal exceptions raised by a handler, including wrapped forms,
# still abort the run with the attempt abandoned and later work untouched.
reset()
for mode, label, event in [("cancel", "cancelled", "cancelled"), ("out_of_memory", "out_of_memory", "failed"),
                           ("stack_overflow", "stack_overflow", "failed"), ("multiple", "multiple", "failed"),
                           ("finally", "finally", "failed")]:
    seed(2)
    logs, rest = captured(mode, slots=1, jobs=2)
    assert rest == [["ABORTED", label, "1"]], (mode, rest)
    assert [log["event"] for log in logs] == ["started", event], (mode, logs)
    assert all(log["source"] == "queue" for log in logs)
    assert sql("SELECT state,attempt FROM fw_jobs ORDER BY id") == "1|1\n0|0", mode
    reset()
print("Verified cancellation, fatal and wrapped shutdown exceptions still abort the dispatcher")


# An ordinary handler exception is contained per job. Unrelated jobs settle,
# the abandoned lease follows the existing expiry and attempt accounting.
seed(3)
proc = subprocess.Popen([fixture, "raise_middle", "1", "1", "3", "10", "direct"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
out, err = proc.communicate(timeout=20)
assert SENTINEL not in out and SENTINEL not in err
lines = out.decode().splitlines()
assert proc.returncode == 0 and lines[0] == "READY", (proc.returncode, lines[-1:])
end = [entry for entry in lines if entry.startswith("END ")]
assert len(end) == 1, lines[-1:]
data = end[0].split()
keys = ["selected", "succeeded", "rejected", "released", "terminalized", "lost", "unknown", "errors", "failed"]
result = {**dict(zip(keys, map(int, data[1:10]))), "stop": data[10]}
assert result == dict(selected=3, succeeded=2, rejected=0, released=0, terminalized=0, lost=0,
                      unknown=0, errors=0, failed=1, stop="jobs"), result
logs = [dict(f.split("=", 1) for f in entry[4:].split()) for entry in lines if entry.startswith("LOG ")]
assert [log["event"] for log in logs] == ["started", "returned", "started", "failed", "started", "returned"], logs
failed_id = sql("SELECT id FROM fw_jobs WHERE state=1")
assert [log["job"] for log in logs if log["event"] == "failed"] == [failed_id]
assert sql("SELECT state,attempt FROM fw_jobs WHERE state=1") == "1|1"
assert sql("SELECT count(*) FROM demo_work_receipts") == "2"
expire_leases()
with run(slots=1, jobs=1) as proc:
    result = finish(proc)
    assert result["succeeded"] == 1 and result["selected"] == 1, result
assert sql(f"SELECT attempt FROM fw_jobs WHERE id={failed_id}") == "2"
assert sql("SELECT count(*) FROM demo_work_receipts") == "3"
reset()

# Eight contained failures in one run stop further admissions.
seed(10)
with run("raise_all", slots=1, jobs=10) as proc:
    logs, data = collect(proc, "END")
    keys = ["selected", "succeeded", "rejected", "released", "terminalized", "lost", "unknown", "errors", "failed"]
    result = {**dict(zip(keys, map(int, data[:9]))), "stop": data[9]}
    assert result == dict(selected=8, succeeded=0, rejected=0, released=0, terminalized=0, lost=0,
                          unknown=0, errors=0, failed=8, stop="handler_failures"), result
    assert [log["event"] for log in logs] == ["started", "failed"] * 8
assert sql("SELECT state||':'||attempt||':'||count(*) FROM fw_jobs GROUP BY state,attempt ORDER BY state") == "0:0:2\n1:1:8"
reset()

# Counters partition the selected attempts. A handler that converts the
# heartbeat's ownership-loss cancellation into an ordinary exception is counted
# as lost, not failed, and does not count toward the failure bound.
seed()
logs, rest = captured("convert_lost", slots=1, jobs=1, after_parked=expire_leases)
end = [entry for entry in rest if entry[0] == "END"]
assert len(end) == 1, rest
keys = ["selected", "succeeded", "rejected", "released", "terminalized", "lost", "unknown", "errors", "failed"]
result = {**dict(zip(keys, map(int, end[0][1:10]))), "stop": end[0][10]}
assert result == dict(selected=1, succeeded=0, rejected=0, released=0, terminalized=0, lost=1,
                      unknown=0, errors=0, failed=0, stop="jobs"), result
assert [log["event"] for log in logs] == ["started", "failed"], logs
assert sql("SELECT count(*) FROM demo_work_receipts") == "0"
reset()

# Correlate a failed lifecycle record with queue:failed and trace storage.
sql(subprocess.check_output([fixture, "trace-schema"], text=True))
sql(Path(trace_grants).read_text())
seed()
job_id = sql("SELECT id FROM fw_jobs")
sql(f"INSERT INTO fw_job_trace_v1(job_id,trace_id) VALUES ({job_id},repeat('c4',16))")
records = []
for attempt in range(4):
    with run("raise_traced", slots=1, jobs=1) as proc:
        logs, data = collect(proc, "END")
        records += logs
    expire_leases()
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE id={job_id}") == "3|3"
failed_records = [log for log in records if log["event"] == "failed"]
assert len(failed_records) == 3 and all(list(log) == ["source", "event", "job", "trace_id"] for log in records)
maintenance = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test",
                                                 user="framework_maintenance"))
listed = subprocess.run([demo, "queue:failed", "--json"], capture_output=True, timeout=10,
                        env=dict(os.environ, FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL=maintenance))
assert listed.returncode == 0 and not listed.stderr and SENTINEL not in listed.stdout
entries = json.loads(listed.stdout)["data"]["jobs"]
assert [(entry["id"], entry["failure"], entry["attempts"]) for entry in entries] == [(job_id, "exhausted", 3)]
stored = sql(f"SELECT trace_id FROM fw_job_trace_v1 WHERE job_id={job_id}")
assert {(log["job"], log["trace_id"]) for log in failed_records} == {(entries[0]["id"], stored)}
print("Verified contained handler failures, the failure bound and queue record correlation")

print("Verified rotating probes, slot and job limits, renewals, deadlines, SIGTERM/SIGINT and unknown claims")
