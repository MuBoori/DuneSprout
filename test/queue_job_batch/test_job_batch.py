"""Exercise independently runnable job batches and their callbacks on PostgreSQL."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
import test_account_catalog as catalog

catalog.require_owned_environment()
arguments = sys.argv[1:]
bytecode = arguments[:1] == ["--bytecode"]
if bytecode:
    arguments = arguments[1:]
fixture, queue_grants, batch_grants, cancel_grants, retire_grants, trace_grants = map(Path.resolve, map(Path, arguments))
runner = ["ocamlrun"] if bytecode else []
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
for name in ("producer", "worker", "maintenance"):
    role = "framework_" + name
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")


def args(role, *command, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=host, dbname="framework_test", user="framework_" + role))
    return [*runner, fixture, *command], dict(os.environ, FRAMEWORK_TEST_BATCH_URI=uri)


def call(role, *command):
    cmd, env = args(role, *command)
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=20)
    assert p.returncode == 0 and not p.stderr, (command[0], p.returncode, len(p.stderr))
    return p.stdout.strip()


def sql(statement):
    return catalog.psql("MIGRATION", statement)


def producer(action, key, mode="full"):
    return call("producer", action, key * 24, mode)


origin_a, origin_b = "1" * 32, "2" * 32


def traced(action, key, origin=origin_a, mode="full"):
    return call("producer", "trace-" + action, key * 24, mode, origin)


def origins(key):
    return sql(f"""SELECT right(j.op_key,2)||':'||coalesce(t.trace_id,'absent') FROM fw_jobs j
        LEFT JOIN fw_job_trace_v1 t ON t.job_id=j.id WHERE j.op_key LIKE 'batch:{key * 24}%'
        ORDER BY j.op_key""").splitlines()


def worker(action, stage):
    return call("worker", action, stage)


def parked(*command, host=socket):
    argv, env = args("worker", *command, host=host)
    return subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)


def reached(process, expected):
    assert select.select([process.stdout], [], [], 10)[0]
    assert process.stdout.readline().strip() == expected


def resume(process):
    process.stdin.write("continue\n")
    process.stdin.flush()


def finish(process, expected):
    output, diagnostic = process.communicate(timeout=10)
    assert (process.returncode, output.strip(), len(diagnostic)) == (0, expected, 0)


def cancel(process):
    if process.poll() is None:
        process.kill()
        process.wait(timeout=5)


@contextmanager
def locked(statement):
    admin = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
             os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    with subprocess.Popen(admin, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
        try:
            process.stdin.write(f"BEGIN; SET LOCAL statement_timeout='7s'; SELECT pg_backend_pid(); {statement};\n")
            process.stdin.flush()
            assert select.select([process.stdout], [], [], 10)[0]
            pid = process.stdout.readline().strip()
            assert pid.isdigit()
            yield process, int(pid), process.stdout.readline().strip()
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                cancel(process)


def unlock(process):
    process.stdin.write("ROLLBACK;\n")
    process.stdin.flush()


def await_waiters(role, blocker_pid, expected):
    deadline = time.monotonic() + 7
    while time.monotonic() < deadline:
        count = catalog.psql("ADMIN", f"""
            WITH RECURSIVE edges(origin,pid) AS (
              SELECT pid,pid FROM pg_stat_activity WHERE usename='{role}' AND wait_event_type='Lock'
              UNION
              SELECT origin, blockers.pid FROM edges,
                  LATERAL unnest(pg_blocking_pids(edges.pid)) AS blockers(pid)
            )
            SELECT count(DISTINCT origin) FROM edges WHERE pid={blocker_pid} AND pid<>origin""")
        if count == str(expected):
            return
        time.sleep(.02)
    raise AssertionError(f"expected {expected} blocked {role} sessions, observed {count}")


def count():
    return sql("""SELECT physical, (SELECT retained FROM fw_job_batch_gate_v1),
                         (SELECT count(*) FROM fw_job_batches_v1),
                         (SELECT count(*) FROM demo_work_receipts) FROM fw_job_gate""")


def make_due(key, position, delta):
    operation_id = f"batch:{key * 24}{position:02x}"
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-{delta},next_ms=next_ms-{delta}
                   WHERE op_key='{operation_id}' RETURNING id""").isdigit()


assert call("producer", "migrate") == ""
for grants in (queue_grants, batch_grants):
    sql(grants.read_text())
assert sql("""SELECT has_column_privilege('framework_worker','fw_job_batches_v1','cancelled','UPDATE'),
                     has_table_privilege('framework_worker','fw_job_batch_gate_v1','SELECT'),
                     has_column_privilege('framework_worker','fw_jobs','op_key','INSERT')""") == "f|f|f"
assert producer("rollback", "f") == "rollback"
assert producer("status", "f") == "not_observed" and count() == "0|0|0|0"

# Aggregate capacity is independent of physical capacity. Rejected admission
# rolls back all tentative jobs and domain evidence.
sql("""INSERT INTO fw_job_batches_v1
       SELECT lpad(to_hex(i),24,'0'),'fixture.full','1,2,0,0,0,0,0,0,0,0',2,2,0,0,0
       FROM generate_series(1,1024) i;
       UPDATE fw_job_batch_gate_v1 SET retained=1024;""")
assert producer("submit", "f") == "full"
assert producer("status", "f") == "not_observed" and count() == "0|1024|1024|0"
sql("""DELETE FROM fw_job_batches_v1 WHERE plan_identity='fixture.full';
        UPDATE fw_job_batch_gate_v1 SET retained=0;""")

# A submitted batch survives a lost acknowledgment with both members eligible.
with owned_gate() as gate:
    gate.armed.set()
    argv, env = args("producer", "submit", "a" * 24, "full", host=socket.parent / "ack")
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pending:
        try:
            assert gate.confirmed.wait(timeout=10)
            assert producer("status", "a") == "2,0,0,0,none"
        finally:
            gate.release.set()
        finish(pending, "commit_unknown")
assert gate.selected == 1 and not gate.errors
assert producer("submit", "a") == "2,0,0,0,none" and count() == "4|1|1|0"
assert producer("status", "a", "different") == "conflict"
assert worker("work", "success") == worker("work", "failure") == "empty"

assert traced("submit", "a") == "2,0,0,0,none"  # no trace table exists for this replay
assert call("producer", "migrate-traces") == ""
baseline = count()
assert call("producer", "facade", "f"*24, "full", origin_a) == "unavailable"
assert traced("submit", "f") == "unavailable"
assert producer("status", "f") == "not_observed" and count() == baseline
assert sql("SELECT count(*) FROM fw_job_trace_v1") == "0"
sql(trace_grants.read_text())
assert traced("submit", "a") == "2,0,0,0,none"
slots = ["00", "01", "08", "09"]
assert origins("a") == [slot + ":absent" for slot in slots]
assert traced("rollback", "f") == "rollback"
assert producer("status", "f") == "not_observed" and count() == baseline
assert sql("SELECT count(*) FROM fw_job_trace_v1") == "0"

# Both workers independently commit their member receipts while neither has
# settled. Then force the final settlement transaction, including activation
# of its callback, to abort during COMMIT.
with parked("park-settlement", "first") as first, parked("park-settlement", "second") as second:
    try:
        reached(first, "receipted")
        reached(second, "receipted")
        assert producer("status", "a") == "2,0,0,0,none" and count() == "4|1|1|2"
        assert worker("work", "success") == worker("work", "failure") == "empty"
        resume(first)
        finish(first, "current")
        assert producer("status", "a") == "1,1,0,0,none"
        sql("""CREATE FUNCTION reject_batch_end() RETURNS trigger LANGUAGE plpgsql AS $$
               BEGIN RAISE EXCEPTION USING ERRCODE='23514'; END $$;
               CREATE CONSTRAINT TRIGGER reject_batch_end AFTER UPDATE ON fw_job_batches_v1
                 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.succeeded=2)
                 EXECUTE FUNCTION reject_batch_end();""")
        resume(second)
        finish(second, "commit_unknown")
        assert producer("status", "a") == "1,1,0,0,none"
        assert worker("work", "success") == worker("work", "failure") == "empty"
    finally:
        cancel(first)
        cancel(second)
sql("DROP TRIGGER reject_batch_end ON fw_job_batches_v1; DROP FUNCTION reject_batch_end()")

# The second member restarts using its existing receipt. Lost acknowledgement
# now follows an actual commit, so only the success callback becomes eligible.
make_due("a", 1, 30001)
with owned_gate() as gate:
    with parked("park-settlement", "second", host=socket.parent / "ack") as pending:
        try:
            reached(pending, "receipted")
            gate.armed.set()
            resume(pending)
            assert gate.confirmed.wait(timeout=10)
            try:
                assert producer("status", "a") == "0,2,0,0,success"
                assert worker("observe", "success") == "absent\ncurrent"
                assert worker("work", "success") == worker("work", "failure") == "empty"
            finally:
                gate.release.set()
            finish(pending, "commit_unknown")
        finally:
            cancel(pending)
assert gate.selected == 1 and not gate.errors
assert count() == "4|1|1|3"

# The failure callback waits for the remaining independently runnable member.
assert traced("enqueue", "b") == "2,0,0,0,none"
assert traced("enqueue", "b", origin_b) == "conflict"
assert call("producer", "facade", "b"*24, "full", origin_b) == "observed"
assert traced("submit", "b", origin_b) == "2,0,0,0,none"
assert origins("b") == [slot + ":" + origin_a for slot in slots]
assert worker("reject", "first") == "current"
assert producer("status", "b") == "1,0,1,0,none" and worker("work", "failure") == "empty"
assert worker("observe-legacy", "second") == "absent\ncurrent"
assert producer("status", "b") == "0,1,1,0,failure"
assert worker("observe", "failure") == origin_a + "\ncurrent"
assert worker("work", "success") == worker("work", "failure") == "empty"
assert count() == "8|2|2|5"

# Both members must wait for the same dormant callback row before they can
# update progress. After release they count exactly once and admit it once.
assert traced("submit", "e", origin_b) == "2,0,0,0,none"
assert origins("e") == [slot + ":" + origin_b for slot in slots]
with parked("park-settlement", "first") as first, parked("park-settlement", "second") as second:
    try:
        reached(first, "receipted")
        reached(second, "receipted")
        callback_key = "batch:" + "e" * 24 + "08"
        with locked(f"SELECT id FROM fw_jobs WHERE op_key='{callback_key}' FOR UPDATE") as (blocker, pid, ident):
            assert ident.isdigit()
            try:
                resume(first)
                resume(second)
                await_waiters("framework_worker", pid, 2)
                assert producer("status", "e") == "2,0,0,0,none"
            finally:
                unlock(blocker)
        finish(first, "current")
        finish(second, "current")
    finally:
        cancel(first)
        cancel(second)
assert producer("status", "e") == "0,2,0,0,success"
assert worker("work", "success") == "current"
assert worker("work", "success") == worker("work", "failure") == "empty"
assert count() == "12|3|3|8"

# Optional operator roles are installed separately, each with read-only
# operation evidence. Leaving out callbacks uses no physical job slots.
for role, grants in (("queue_batch_cancel", cancel_grants), ("queue_batch_retire", retire_grants)):
    catalog.psql("ADMIN", f"CREATE ROLE framework_{role} LOGIN; "
                        f"GRANT CONNECT ON DATABASE framework_test TO framework_{role}")
    sql(grants.read_text())
    sql(f"""GRANT SELECT (id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id)
           ON demo_work_items TO framework_{role};
           GRANT SELECT (work_item_id) ON demo_work_receipts TO framework_{role};""")
assert sql("""SELECT has_column_privilege('framework_queue_batch_cancel','fw_job_batches_v1','succeeded','UPDATE'),
                     has_table_privilege('framework_queue_batch_cancel','fw_job_batch_gate_v1','SELECT'),
                     has_column_privilege('framework_queue_batch_retire','fw_jobs','state','UPDATE')""") == "f|f|f"


def operator(role, action, key, mode="full"):
    return call("queue_batch_" + role, action, key * 24, mode)


assert traced("submit", "c", origin_b, "simple") == "2,0,0,0,none" and count() == "14|4|4|8"
assert origins("c") == ["00:" + origin_b, "01:" + origin_b]
assert producer("cancel", "c", "simple") == "unavailable"
assert operator("cancel", "cancel", "c", "simple") == "cancelled:0,0,0,2,none"
assert operator("retire", "retire", "c", "simple") == "retention_pending"

assert producer("submit", "d") == "2,0,0,0,none"
with parked("park-release", "first") as pending:
    try:
        reached(pending, "receipted")
        assert operator("cancel", "cancel", "d") == "in_flight"
        resume(pending)
        finish(pending, "current")
    finally:
        cancel(pending)
assert operator("cancel", "cancel", "d") == "receipt_present"
make_due("d", 0, 1001)
assert worker("work", "first") == "current"
assert operator("cancel", "cancel", "d") == "cancelled:0,1,0,1,none"
assert worker("work", "success") == worker("work", "failure") == "empty"

# Pruning the chosen callback never changes completed aggregate progress.
make_due("a", 8, 604800001)
assert call("maintenance", "prune") == "1"
assert producer("status", "a") == "0,2,0,0,success"
assert operator("retire", "retire", "a") == "retention_pending"
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001 WHERE NOT active")
assert call("maintenance", "prune") == "17"
assert sql("SELECT count(*) FROM fw_job_trace_v1") == "0"
assert count() == "0|5|5|9"
assert producer("status", "a") == "0,2,0,0,success"
assert producer("status", "b") == "0,1,1,0,failure"
with locked("SELECT retained FROM fw_job_batch_gate_v1 FOR UPDATE") as (blocker, pid, retained):
    assert retained == "5"
    with ThreadPoolExecutor(max_workers=2) as pool:
        retirees = [pool.submit(operator, "retire", "retire", "a") for _ in range(2)]
        try:
            await_waiters("framework_queue_batch_retire", pid, 2)
        finally:
            unlock(blocker)
        assert sorted(task.result(timeout=20) for task in retirees) == ["deleted","retired"]
assert producer("status", "a") == producer("submit", "a") == "retired"
assert producer("submit", "a", "different") == "retired"
assert operator("retire", "retire", "a") == "retired"
assert count() == "0|4|4|9"

print("Durable batches, independent members, both callback branches and COMMIT outcomes, operator cancellation and stable retention verified.")
