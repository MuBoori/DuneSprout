"""Exercise ordered chains on independent producer and worker processes."""
from concurrent.futures import ThreadPoolExecutor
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
fixture, queue_grants, chain_grants, cancellation_grants = map(Path.resolve, map(Path, arguments))
runner = ["ocamlrun"] if bytecode else []
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
for name in ("producer", "worker", "maintenance"):
    role = "framework_" + name
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")


def args(role, *command, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=host, dbname="framework_test", user="framework_" + role))
    return [*runner, fixture, *command], dict(os.environ, FRAMEWORK_TEST_CHAIN_URI=uri)


def call(role, *command):
    cmd, env = args(role, *command)
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=20)
    assert p.returncode == 0 and not p.stderr, (command[0], p.returncode, len(p.stderr))
    return p.stdout.strip()


def sql(statement):
    return catalog.psql("MIGRATION", statement)


def producer(action, key):
    return call("producer", action, key * 24)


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


def count():
    return sql("""SELECT physical, (SELECT count(*) FROM fw_job_chain_members_v1),
                         (SELECT count(*) FROM demo_work_receipts receipts
                            JOIN demo_work_items items ON (items.id=receipts.work_item_id)
                            WHERE items.op_key LIKE 'chain:%') FROM fw_job_gate""")


def make_due(key, stage, delta):
    index = ["first", "second", "third"].index(stage)
    operation_id = f"chain:{key * 24}{index:02x}"
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-{delta}, next_ms=next_ms-{delta}
                   WHERE op_key='{operation_id}' RETURNING id""").isdigit()


# Populate the old schema and keep an ordinary version in the same queue
# during the optional upgrade. New chain declarations use a fresh version.
assert call("producer", "migrate-base") == ""
sql(queue_grants.read_text())
assert sql("SELECT to_regclass('public.fw_job_chain_members_v1') IS NULL") == "t"
assert call("producer", "ordinary-submit") == "waiting"
before = sql("SELECT id,op_key,version,state,attempt FROM fw_jobs")
assert before.endswith("|" + "a"*32 + "|1|0|0")
assert call("producer", "migrate") == ""
sql(chain_grants.read_text())
assert sql("SELECT id,op_key,version,state,attempt FROM fw_jobs") == before
assert sql("SELECT count(*) FROM fw_job_chain_members_v1") == "0"
assert call("worker", "ordinary-work") == "current"
assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001")
assert call("maintenance", "prune") == "1"
assert sql("""SELECT has_table_privilege('framework_worker','fw_job_chain_members_v1','INSERT'),
                     has_table_privilege('framework_worker','fw_job_chain_members_v1','UPDATE'),
                     has_column_privilege('framework_worker','fw_jobs','op_key','INSERT'),
                     has_column_privilege('framework_producer','fw_jobs','active','UPDATE')""") == "f|f|f|f"
assert producer("rollback", "f") == "rollback"
assert producer("status", "f") == "not_observed" and count() == "0|0|0"

admin = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
         os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
with subprocess.Popen(admin, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as blocker:
    try:
        blocker.stdin.write("BEGIN; SELECT physical FROM fw_job_gate FOR UPDATE;\n")
        blocker.stdin.flush()
        reached(blocker, "0")
        with ThreadPoolExecutor(max_workers=3) as pool:
            admissions = [pool.submit(producer, "submit", "a") for _ in range(3)]
            try:
                deadline = time.monotonic() + 7
                while time.monotonic() < deadline:
                    blocked = catalog.psql("ADMIN", """
                        SELECT count(*) FROM pg_stat_activity WHERE usename='framework_producer'
                          AND wait_event_type='Lock' AND query LIKE '%fw_job_gate%'""")
                    if blocked == "3":
                        break
                    time.sleep(.02)
                else:
                    raise AssertionError("all three chain producers must contend for admission")
            finally:
                blocker.stdin.write("ROLLBACK;\n")
                blocker.stdin.flush()
            assert [x.result(timeout=20) for x in admissions] == ["waiting,dormant,dormant"] * 3
    finally:
        blocker.stdin.close()
        try:
            blocker.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cancel(blocker)
assert producer("conflict", "a") == "conflict" and count() == "3|3|0"
assert worker("work", "second") == worker("work", "third") == "empty"

# This worker committed a receipt before its lease expired. Its stale success
# must not advance the chain after another worker owns the replacement lease.
with parked("park-settlement", "first") as stale:
    try:
        reached(stale, "receipted")
        assert worker("work", "first") == "empty"
        assert worker("work", "second") == "empty"
        make_due("a", "first", 30001)
        with parked("park-settlement", "first") as current:
            try:
                reached(current, "receipted")
                resume(stale)
                finish(stale, "lost")
                assert producer("status", "a") == "leased,dormant,dormant"
                assert worker("work", "second") == "empty"
                resume(current)
                finish(current, "current")
            finally:
                cancel(current)
    finally:
        cancel(stale)
assert producer("status", "a") == "succeeded,waiting,dormant" and count() == "3|3|1"

# A real settlement COMMIT succeeds with its acknowledgement withheld. On a
# fresh connection exactly one successor is visible and the old worker closes.
with owned_gate() as gate:
    with parked("park-settlement", "second", host=socket.parent / "ack") as current:
        try:
            reached(current, "receipted")
            gate.armed.set()
            resume(current)
            assert gate.confirmed.wait(timeout=10)
            try:
                assert producer("status", "a") == "succeeded,succeeded,waiting"
                assert worker("work", "third") == "current"
            finally:
                gate.release.set()
            finish(current, "commit_unknown")
        finally:
            cancel(current)
assert gate.selected == 1 and not gate.errors
assert producer("status", "a") == "succeeded,succeeded,succeeded" and count() == "3|3|3"

# A rejected predecessor stops successors without receipts or claims.
assert producer("submit", "b") == "waiting,dormant,dormant"
assert worker("reject", "first") == "current"
assert producer("status", "b") == "rejected,stopped,stopped"
assert worker("work", "second") == worker("work", "third") == "empty" and count() == "6|6|3"

# Lost enqueue acknowledgement reconciles the entire reserved chain.
with owned_gate() as gate:
    gate.armed.set()
    argv, env = args("producer", "submit", "c" * 24, host=socket.parent / "ack")
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pending:
        try:
            assert gate.confirmed.wait(timeout=10)
            assert producer("status", "c") == "waiting,dormant,dormant"
        finally:
            gate.release.set()
        finish(pending, "commit_unknown")
assert gate.selected == 1 and not gate.errors
assert producer("submit", "c") == "waiting,dormant,dormant" and count() == "9|9|3"

# A failed successor activation must roll back predecessor settlement while
# keeping the already-committed domain receipt. Recovery checks that receipt
# and advances only on a fresh owned settlement.
second = "chain:" + "c" * 24 + "01"
sql(f"ALTER TABLE fw_jobs ADD CONSTRAINT test_block_successor CHECK (op_key<>'{second}' OR NOT active)")
assert worker("work", "first") == "error"
assert producer("status", "c") == "leased,dormant,dormant" and count() == "9|9|4"
sql("ALTER TABLE fw_jobs DROP CONSTRAINT test_block_successor")
make_due("c", "first", 30001)
assert worker("work", "first") == "current"
assert worker("reject", "second") == "current"
assert producer("status", "c") == "succeeded,rejected,stopped" and count() == "9|9|4"

# The original receipts remain the evidence after ordinary worker-safe
# retention cascades only this bounded per-job metadata.
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001 WHERE NOT active")
assert call("maintenance", "prune") == "8"
assert call("maintenance", "prune") == "1"
assert count() == "0|0|4"
assert producer("status", "a") == producer("submit", "a") == "retired"
assert producer("status", "b") == producer("submit", "b") == "retired"
assert count() == "0|0|4"

# Retention can remove a completed prefix while successors remain active.
# Stable plan reconciliation must still reveal the live progress.
assert producer("submit", "2") == "waiting,dormant,dormant"
assert worker("work", "first") == "current"
make_due("2", "first", 604800001)
assert call("maintenance", "prune") == "1"
assert producer("status", "2") == "pruned_receipt,waiting,dormant"
assert producer("conflict", "2") == "conflict"
assert worker("work", "second") == worker("work", "third") == "current"
assert producer("status", "2") == "pruned_receipt,succeeded,succeeded"
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001 WHERE NOT active")
assert call("maintenance", "prune") == "2"
assert producer("status", "2") == "retired"

# Partial capacity cannot create the first part of a chain.
sql("""INSERT INTO fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
       SELECT lpad(to_hex(i),32,'0'),'fixture.capacity',1,'',false,2,1,604800000,0,0,0
       FROM generate_series(1,4094) i;
       UPDATE fw_job_gate SET physical=4094;""")
assert producer("submit", "3") == "full"
assert producer("status", "3") == "not_observed" and count() == "4094|0|7"
sql("""DELETE FROM fw_jobs WHERE job_name='fixture.capacity';
       UPDATE fw_job_gate SET physical=0;""")

# A deferred failure produces an uncertain acknowledgement but no new intent.
sql("""CREATE FUNCTION reject_chain_commit() RETURNS trigger LANGUAGE plpgsql AS $$
       BEGIN RAISE EXCEPTION USING ERRCODE='23514'; END $$;
       CREATE CONSTRAINT TRIGGER reject_chain_commit AFTER INSERT ON fw_job_chain_members_v1
         DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION reject_chain_commit();""")
assert producer("submit", "3") == "commit_unknown"
assert producer("status", "3") == "not_observed" and count() == "0|0|7"
sql("""DROP TRIGGER reject_chain_commit ON fw_job_chain_members_v1;
       DROP FUNCTION reject_chain_commit();""")

assert producer("submit", "4") == "waiting,dormant,dormant"
for delay in [1001, 5001]:
    assert worker("release", "first") == "current"
    assert producer("status", "4") == "waiting,dormant,dormant"
    make_due("4", "first", delay)
assert worker("release", "first") == "current"
assert producer("status", "4") == "exhausted,stopped,stopped"
assert worker("work", "second") == "empty"

assert producer("submit", "5") == "waiting,dormant,dormant"
bad = "chain:" + "5" * 24 + "00"
sql(f"UPDATE fw_jobs SET payload='unregistered' WHERE op_key='{bad}'")
assert worker("work", "first") == "terminalized"
assert producer("status", "5") == "quarantined,stopped,stopped"
assert worker("work", "second") == worker("work", "third") == "empty" and count() == "6|6|7"
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001 WHERE NOT active")
assert call("maintenance", "prune") == "6" and count() == "0|0|7"

print("Ordered chain, populated upgrade, independent leases, both commit outcomes and retained progress verified.")

# Cancellation authority is a separate reviewed operation and login.
catalog.psql("ADMIN", "CREATE ROLE framework_queue_cancel LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_queue_cancel")
sql(cancellation_grants.read_text())
sql("""GRANT SELECT (id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id)
       ON demo_work_items TO framework_queue_cancel;
       GRANT SELECT (work_item_id) ON demo_work_receipts TO framework_queue_cancel;""")
assert sql("""SELECT has_table_privilege('framework_queue_cancel','fw_job_gate','SELECT'),
                     has_column_privilege('framework_queue_cancel','fw_jobs','op_key','INSERT'),
                     has_column_privilege('framework_queue_cancel','demo_work_receipts','work_item_id','INSERT'),
                     has_table_privilege('framework_queue_cancel','fw_job_chain_members_v1','INSERT')""") == "f|f|f|f"


def stop(key, action="cancel"):
    return call("queue_cancel", action, key * 24)


assert producer("submit", "d") == "waiting,dormant,dormant"
assert producer("cancel", "d") == "unavailable"
assert stop("d", "cancel-conflict") == "conflict"
assert stop("d") == "cancelled"
assert stop("d") == "stopped,stopped,stopped"
assert producer("status", "d") == "stopped,stopped,stopped"
assert worker("work", "first") == "empty"

# Preserve the successful prefix and refuse both an open lease and a
# retry-waiting step whose domain receipt already committed.
assert producer("submit", "e") == "waiting,dormant,dormant"
assert worker("work", "first") == "current"
with parked("park-release-receipt", "second") as current:
    try:
        reached(current, "receipted")
        assert stop("e") == "in_flight"
        resume(current)
        finish(current, "current")
    finally:
        cancel(current)
assert producer("status", "e") == "succeeded,waiting,dormant"
assert stop("e") == "receipt_present"
make_due("e", "second", 1001)
assert worker("work", "second") == "current"
make_due("e", "first", 604800001)
assert call("maintenance", "prune") == "1"
assert stop("e") == "cancelled"
assert producer("status", "e") == "pruned_receipt,succeeded,stopped"
assert worker("work", "third") == "empty"

# Even an expired generation cannot be manually stopped before normal
# recovery. If the replacement releases an unreceipted step, cancellation
# fences the earlier process and keeps the entire tail dormant forever.
assert producer("submit", "f") == "waiting,dormant,dormant"
with parked("park-reject", "first") as stale:
    try:
        reached(stale, "leased")
        make_due("f", "first", 30001)
        assert stop("f") == "in_flight"
        assert worker("release", "first") == "current"
        assert stop("f") == "cancelled"
        resume(stale)
        finish(stale, "lost")
    finally:
        cancel(stale)
assert producer("status", "f") == "stopped,stopped,stopped"

# Acknowledgement loss leaves discoverable cancellation and no runnable tail.
assert producer("submit", "1") == "waiting,dormant,dormant"
tail = "chain:" + "1" * 24 + "02"
sql(f"ALTER TABLE fw_jobs ADD CONSTRAINT test_block_cancel CHECK (op_key<>'{tail}' OR state<>6)")
assert stop("1") == "unavailable"
assert producer("status", "1") == "waiting,dormant,dormant"
sql("ALTER TABLE fw_jobs DROP CONSTRAINT test_block_cancel")
with owned_gate() as gate:
    gate.armed.set()
    argv, env = args("queue_cancel", "cancel", "1" * 24, host=socket.parent / "ack")
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as pending:
        try:
            assert gate.confirmed.wait(timeout=10)
            assert producer("status", "1") == "stopped,stopped,stopped"
        finally:
            gate.release.set()
        finish(pending, "commit_unknown")
assert gate.selected == 1 and not gate.errors
assert worker("work", "first") == worker("work", "second") == worker("work", "third") == "empty"
assert count() == "11|11|9"
print("Separate operator cancellation verified, including receipts, recovered generations and real lost acknowledgement.")
