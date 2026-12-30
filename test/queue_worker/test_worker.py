"""Exercise the compiled worker's normal operations through distinct disposable logins."""
from contextlib import contextmanager
from itertools import count
from pathlib import Path
import os
import select
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from test_account_catalog import cli, psql, require_owned_environment

fixture, demo, grants = sys.argv[1:]
require_owned_environment()
cli("migrate", executable=demo)
psql("ADMIN", """
    CREATE ROLE framework_producer LOGIN; CREATE ROLE framework_worker LOGIN;
    CREATE ROLE framework_maintenance LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_producer,framework_worker,framework_maintenance;
""")
psql("MIGRATION", Path(grants).read_text())
sql = lambda statement: psql("MIGRATION", statement)
numbers = count(1)
now = 'floor(extract(epoch from clock_timestamp())*1000)::bigint'


def seed(version=1, payload="summary", delay=0):
    op = f"{next(numbers):032x}"
    job = int(sql(f"""INSERT INTO fw_jobs
        (op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
        VALUES ('{op}','demo.process_work_item',{version},'{payload}',true,0,0,{delay},0,0,0)
        RETURNING id"""))
    sql(f"""INSERT INTO demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
            VALUES ('{op}',{job},'summary',0)""")
    return job


def expire(job):
    sql(f"UPDATE fw_jobs SET next_ms={now}-1,floor_ms={now}-300 WHERE id={job}")


def state(job):
    return sql(f"SELECT state,attempt,reason,payload FROM fw_jobs WHERE id={job}")


def receipts(job):
    return sql(f"""SELECT count(*) FROM demo_work_receipts r JOIN demo_work_items i
                ON i.id=r.work_item_id WHERE i.original_job_id={job}""")


def read(proc):
    if not select.select([proc.stdout], [], [], 8)[0]:
        raise TimeoutError("worker response")
    line = proc.stdout.readline().strip()
    if not line:
        raise AssertionError("worker stopped")
    return line


def send(proc, command):
    proc.stdin.write(command + "\n")
    proc.stdin.flush()


def check(proc, command, expected):
    send(proc, command)
    actual = read(proc)
    assert actual == expected, (command, actual, expected)


@contextmanager
def worker(version=1, endpoint="direct"):
    proc = subprocess.Popen([fixture, str(version), endpoint], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, text=True)
    try:
        assert read(proc) == "READY"
        yield proc
    finally:
        if proc.poll() is None:
            send(proc, "STOP")
            assert proc.wait(timeout=4) == 0


with worker() as old, worker() as other:
    future = seed(version=2)
    delayed = seed(delay=253402300000000)
    bad = seed(payload="broken")
    check(old, "CLAIM", "TERMINAL")
    assert state(bad) == "4|0|3|"
    check(old, "CLAIM", "EMPTY")
    assert state(future) == state(delayed) == "0|0|0|summary"
    with worker(version=2) as compatible:
        check(compatible, "CLAIM", "ACQUIRED")
        check(compatible, "PERFORM", "DONE")
        check(compatible, "ESCAPED", "CLOSED")
        check(compatible, "PERFORM", "CLOSED")
        check(compatible, "SUCCEED", "CURRENT")
        assert receipts(future) == "1" and state(future) == "2|1|0|"

    first, second = seed(), seed()
    # Hold the earliest candidate in an independent session while old polls.
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_MIGRATION_URI"]],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
        send(locker, f"BEGIN; SELECT id FROM fw_jobs WHERE id={first} FOR UPDATE;")
        assert read(locker) == str(first)
        check(old, "CLAIM", "ACQUIRED")
        assert state(second) == "1|1|0|summary"
        check(other, "CLAIM", "EMPTY")
        send(locker, "ROLLBACK;")
        send(locker, "\\q")
    check(other, "CLAIM", "ACQUIRED")
    check(other, "RENEW", "CURRENT")
    check(old, "RELEASE", "CURRENT")
    assert sql(f"SELECT next_ms-floor_ms FROM fw_jobs WHERE id={second}") == "1000"
    check(other, "PERFORM", "DONE")
    expire(first)
    check(old, "CLAIM", "ACQUIRED")
    check(other, "SUCCEED", "LOST")
    check(other, "RENEW", "LOST")
    check(other, "RELEASE", "LOST")
    check(old, "PERFORM", "DONE")
    check(old, "SUCCEED", "CURRENT")
    assert state(first) == "2|2|0|" and receipts(first) == "1"
    sql(f"UPDATE fw_jobs SET next_ms=1000,floor_ms=0 WHERE id={second}")
    check(other, "CLAIM", "ACQUIRED")
    check(other, "RELEASE", "CURRENT")
    assert sql(f"SELECT next_ms-floor_ms FROM fw_jobs WHERE id={second}") == "5000"
    sql(f"UPDATE fw_jobs SET next_ms=5000,floor_ms=0 WHERE id={second}")
    check(other, "CLAIM", "ACQUIRED")
    expire(second)
    check(old, "CLAIM", "TERMINAL")
    check(other, "PERFORM", "LOST")
    assert state(second) == "3|3|2|" and receipts(second) == "0"

    for operation in ("PERFORM", "RENEW", "RELEASE", "REJECT"):
        item = seed()
        check(old, "CLAIM", "ACQUIRED")
        expire(item)
        check(old, operation, "LOST")
        assert state(item) == "0|1|0|summary" and receipts(item) == "0"
        check(other, "CLAIM", "ACQUIRED")
        check(other, "REJECT", "CURRENT")

    inconsistent = seed(payload="count")
    check(old, "CLAIM", "ACQUIRED")
    check(old, "PERFORM", "INVALID")
    check(old, "SUCCEED", "LOST")
    assert receipts(inconsistent) == "0"
    sql(f"UPDATE fw_jobs SET active=false WHERE id={inconsistent}")

# Each disruption targets a single real COMMIT on the owned Unix socket. Observe
# its durable outcome independently before allowing the client to see the drop.
for command, after in [("CLAIM", "1|1|0|summary"), ("RENEW", "1|1|0|summary"),
                       ("PERFORM", "1|1|0|summary"), ("RELEASE", "0|1|0|summary"),
                       ("SUCCEED", "2|1|0|")]:
    item = seed()
    with owned_gate() as gate, worker(endpoint="ack") as uncertain:
        if command != "CLAIM":
            check(uncertain, "CLAIM", "ACQUIRED")
        if command == "SUCCEED":
            check(uncertain, "PERFORM", "DONE")
        gate.armed.set()
        send(uncertain, command)
        assert gate.confirmed.wait(timeout=5), command
        assert state(item) == after
        assert receipts(item) == ("1" if command in ("PERFORM", "SUCCEED") else "0")
        gate.release.set()
        assert read(uncertain) == "UNKNOWN"
        if command != "CLAIM":
            check(uncertain, "RENEW", "LOST")
            check(uncertain, "PERFORM", "LOST")
        else:
            check(uncertain, "COUNT", "0")
        assert gate.selected == 1 and not gate.errors
    # Independent fixture cleanup between cases, after all durable assertions.
    sql(f"UPDATE fw_jobs SET active=false WHERE id={item}")


# PostgreSQL can reject a transaction during COMMIT. The worker must return
# unknown in this case too, even though an independent reader sees no mutation.
sql("""CREATE FUNCTION reject_worker_commit() RETURNS trigger LANGUAGE plpgsql
       AS $$ BEGIN RAISE EXCEPTION 'fixture deferred rejection'; END $$""")
for command in ("CLAIM", "RENEW", "PERFORM", "RELEASE", "SUCCEED"):
    item = seed()
    with worker() as uncertain:
        if command != "CLAIM":
            check(uncertain, "CLAIM", "ACQUIRED")
        if command == "SUCCEED":
            check(uncertain, "PERFORM", "DONE")
        snapshot = sql(f"SELECT row_to_json(j)::text FROM fw_jobs j WHERE id={item}")
        count_before = receipts(item)
        sql("""CREATE CONSTRAINT TRIGGER reject_at_end AFTER UPDATE ON fw_jobs
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION reject_worker_commit()""")
        try:
            check(uncertain, command, "UNKNOWN")
            assert sql(f"SELECT row_to_json(j)::text FROM fw_jobs j WHERE id={item}") == snapshot
            assert receipts(item) == count_before
            if command == "CLAIM":
                check(uncertain, "COUNT", "0")
            else:
                check(uncertain, "RENEW", "LOST")
        finally:
            sql("DROP TRIGGER reject_at_end ON fw_jobs")
    sql(f"UPDATE fw_jobs SET active=false WHERE id={item}")

# Kill the process with an open reservation. A new process must reclaim the
# expired generation and recognize its predecessor's stable domain receipt.
for effect_committed in (False, True):
    item = seed()
    with worker() as original:
        check(original, "CLAIM", "ACQUIRED")
        if effect_committed:
            check(original, "PERFORM", "DONE")
        original.kill()
        assert original.wait(timeout=3) < 0
    assert state(item) == "1|1|0|summary"
    assert receipts(item) == ("1" if effect_committed else "0")
    expire(item)
    with worker() as replacement:
        check(replacement, "CLAIM", "ACQUIRED")
        check(replacement, "PERFORM", "DONE")
        check(replacement, "SUCCEED", "CURRENT")
    assert state(item) == "2|2|0|" and receipts(item) == "1"

# A handler parked before its effect leaves the single pooled connection free.
# Cancellation closes that handler context. A quiesced, still-owned reservation
# can then be released for ordinary redelivery.
item = seed()
with worker() as parked:
    check(parked, "CLAIM", "ACQUIRED")
    check(parked, "PARK_CANCEL", "QUIESCED")
    check(parked, "ESCAPED", "CLOSED")
    check(parked, "RELEASE", "CURRENT")
assert state(item) == "0|1|0|summary" and receipts(item) == "0"
sql(f"UPDATE fw_jobs SET active=false WHERE id={item}")

# A domain-table wait crossing lease expiry must stop the insert before it
# consumes even a sequence value. A fresh transaction invalidates the lease.
sequence_state = sql("SELECT last_value,is_called FROM demo_work_receipts_id_seq")
item = seed()
with worker() as owner:
    check(owner, "CLAIM", "ACQUIRED")
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_MIGRATION_URI"]],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
        send(blocker, "BEGIN; LOCK TABLE demo_work_items IN ACCESS EXCLUSIVE MODE; SELECT 1;")
        assert read(blocker) == "1"
        sql(f"UPDATE fw_jobs SET next_ms={now}+1200,floor_ms={now} WHERE id={item}")
        send(owner, "PERFORM")
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if psql("ADMIN", """SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_worker'
                        AND wait_event_type='Lock' AND query LIKE '%demo_work_items%')""") == "t":
                break
            time.sleep(.02)
        else:
            raise AssertionError("worker did not reach domain read under its job lock")
        while time.monotonic() < deadline:
            if sql(f"SELECT {now} >= next_ms FROM fw_jobs WHERE id={item}") == "t":
                break
            time.sleep(.02)
        else:
            raise AssertionError("database did not pass lease expiry")
        send(blocker, "ROLLBACK;")
        send(blocker, "\\q")
        assert read(owner) == "LOST"
    assert sql("SELECT last_value,is_called FROM demo_work_receipts_id_seq") == sequence_state
    assert state(item) == "0|1|0|summary" and receipts(item) == "0"
    check(owner, "RENEW", "LOST")
sql(f"UPDATE fw_jobs SET active=false WHERE id={item}")

# Cancellation inside the receipt transaction rolls back its provisional write
# and closes the local lease. Subsequent use must return lost.
item = seed()
with worker() as owner:
    check(owner, "CLAIM", "ACQUIRED")
    check(owner, "CANCEL_EFFECT", "QUIESCED")
    check(owner, "ESCAPED", "CLOSED")
    check(owner, "RELEASE", "LOST")
    check(owner, "RENEW", "LOST")
    assert state(item) == "1|1|0|summary" and receipts(item) == "0"
sql(f"UPDATE fw_jobs SET active=false WHERE id={item}")

# Exercise the same checked declaration, handler, registry and adapter used by
# the actual demo composition root.
item = seed()
with worker(version="demo") as demo_worker:
    check(demo_worker, "CLAIM", "ACQUIRED")
    check(demo_worker, "PERFORM", "DONE")
    check(demo_worker, "SUCCEED", "CURRENT")
assert state(item) == "2|1|0|" and receipts(item) == "1"

# A valid lease shape with its floor ahead of the available database clock
# cannot be renewed, settled or used to write a receipt.
item = seed()
with worker() as owner:
    check(owner, "CLAIM", "ACQUIRED")
    sql(f"UPDATE fw_jobs SET floor_ms={now}+10000,next_ms={now}+20000 WHERE id={item}")
    check(owner, "PERFORM", "INVALID")
    check(owner, "RENEW", "LOST")
    assert state(item) == "1|1|0|summary" and receipts(item) == "0"

print("Verified worker claims, fencing, receipts, crashes and both durable outcomes of five uncertain commits")
