"""Verify durable chain callback activation, recovery and worker rollover."""
import os
from pathlib import Path
import select
import subprocess
import sys
from contextlib import nullcontext
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
import test_account_catalog as catalog

catalog.require_owned_environment()
fixture, queue_grants, chain_grants, cancellation_grants = map(Path.resolve, map(Path, sys.argv[1:]))
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
for name in ("producer", "worker", "maintenance"):
    role = "framework_" + name
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")


def args(role, *command, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=host, dbname="framework_test", user="framework_" + role))
    return [fixture, *command], dict(os.environ, FRAMEWORK_TEST_CHAIN_URI=uri)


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


def callback_action(action, key, mode="both", role="producer"):
    return call(role, action + "-callbacks", key * 24, mode)


def snapshot():
    return sql("""SELECT physical, (SELECT count(*) FROM fw_job_chain_members_v1),
                        (SELECT count(*) FROM demo_work_receipts) FROM fw_job_gate""")


def make_due(key, position, shift):
    operation_id = f"chain:{key * 24}{position:02x}"
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-{shift},next_ms=next_ms-{shift}
                   WHERE op_key='{operation_id}' RETURNING id""").isdigit()


def receipts(key):
    return sql(f"""SELECT coalesce(string_agg(right(items.op_key,2), ',' ORDER BY items.op_key),'none')
                  FROM demo_work_receipts receipt JOIN demo_work_items items ON items.id=receipt.work_item_id
                  WHERE items.op_key LIKE 'chain:{key * 24}%'""")


old_worker = os.environ.get("QUEUE_CHAIN_LEGACY_WORKER")


def old_call(role, *command, refused=False):
    argv, env = args(role, *command)
    proc = subprocess.run([old_worker, *argv[1:]], env=env, capture_output=True, text=True, timeout=20)
    if refused:
        assert proc.returncode == 2 and not proc.stdout and len(proc.stderr) < 500, (
            command[0], proc.returncode, len(proc.stdout), len(proc.stderr))
    else:
        assert proc.returncode == 0 and not proc.stderr, (command[0], proc.returncode, len(proc.stderr))
    return proc.stdout.strip()


assert call("producer", "migrate") == ""
catalog.psql("ADMIN", "CREATE ROLE framework_queue_cancel LOGIN; "
                    "GRANT CONNECT ON DATABASE framework_test TO framework_queue_cancel")
for grants in (queue_grants, chain_grants, cancellation_grants):
    sql(grants.read_text())
sql("""GRANT SELECT (id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id)
       ON demo_work_items TO framework_queue_cancel;
       GRANT SELECT (work_item_id) ON demo_work_receipts TO framework_queue_cancel""")
legacy_ledger = sql("SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position")
acl = sql("SELECT relacl::text FROM pg_class WHERE oid='public.fw_job_chain_members_v1'::regclass")

if old_worker:
    assert old_call("producer", "submit", "a" * 24) == "waiting,dormant,dormant"
else:
    assert producer("submit", "a") == "waiting,dormant,dormant"
assert callback_action("submit", "b") == "unavailable"
assert callback_action("status", "b") == "not_observed|absent|absent"
assert snapshot() == "3|3|0"
argv, env = args("worker", "park-settlement", "first")
crossing_worker = (subprocess.Popen([old_worker, *argv[1:]], env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                   if old_worker else nullcontext())
with crossing_worker as old_lease:
    try:
        if old_lease:
            reached(old_lease, "receipted")
        assert call("producer", "migrate-callbacks") == ""
        assert sql("SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position").startswith(legacy_ledger + "\n")
        assert sql("SELECT relacl::text FROM pg_class WHERE oid='public.fw_job_chain_members_v1'::regclass") == acl
        assert sql("SELECT string_agg(DISTINCT step_count::text, ',') FROM fw_job_chain_members_v1") == "3"
        legacy_id = sql("SELECT min(job_id) FROM fw_job_chain_members_v1")
        assert call("worker", "probe-legacy-reader", legacy_id) == "3"
        if old_lease:
            resume(old_lease)
            finish(old_lease, "current")
        else:
            assert worker("work", "first") == "current"
    finally:
        if old_lease:
            cancel(old_lease)
assert worker("work", "second") == worker("work", "third") == "current"
assert producer("status", "a") == "succeeded,succeeded,succeeded"
assert receipts("a") == "00,01,02"

assert callback_action("rollback", "b") == "rollback"
assert callback_action("submit", "b") == "waiting,dormant,dormant"
assert callback_action("status", "b") == "waiting,dormant,dormant|dormant|dormant"
assert callback_action("submit", "b", "different") == "conflict"
assert producer("status", "b") == "conflict"
assert worker("work", "success") == worker("work", "failure") == "empty"
callback_first = "chain:" + "b" * 24 + "00"
callback_id = sql(f"SELECT id FROM fw_jobs WHERE op_key='{callback_first}'")
assert call("worker", "probe-legacy-reader", callback_id) == "unsupported_layout"

if old_worker:
    # The old installed worker inspects the real first job, but must refuse
    # the expanded membership before a claim, settlement or quarantine.
    key = "chain:" + "b" * 24 + "00"
    state_query = f"SELECT active,state,attempt,reason,payload,floor_ms,next_ms FROM fw_jobs WHERE op_key='{key}'"
    original = sql(state_query)
    old_call("worker", "work", "first", refused=True)
    old_call("worker", "reject", "first", refused=True)
    assert sql(state_query) == original and receipts("b") == "none"
    sql(f"UPDATE fw_jobs SET payload='invalid-fixture-code' WHERE op_key='{key}'")
    malformed = sql(state_query)
    old_call("worker", "work", "first", refused=True)
    assert sql(state_query) == malformed and receipts("b") == "none"
    sql(f"UPDATE fw_jobs SET payload='count' WHERE op_key='{key}'")
    assert sql(state_query) == original
    print("Frozen installed worker refused callback plans before claim or quarantine after advancing a legacy chain.")

assert worker("work", "first") == "current"
assert worker("release", "second") == "current"
assert callback_action("status", "b") == "succeeded,waiting,dormant|dormant|dormant"
make_due("b", 1, 1001)
assert worker("work", "second") == "current"

# The final settlement attempts to activate success, but a deferred failure
# aborts both the predecessor state and callback transition during COMMIT.
success_key = "chain:" + "b" * 24 + "08"
sql(f"""CREATE FUNCTION reject_callback_commit() RETURNS trigger LANGUAGE plpgsql AS $$
       BEGIN RAISE EXCEPTION USING ERRCODE='23514'; END $$;
       CREATE CONSTRAINT TRIGGER reject_callback_commit AFTER UPDATE ON fw_jobs
       DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.op_key='{success_key}' AND NEW.active)
       EXECUTE FUNCTION reject_callback_commit();""")
assert worker("work", "third") == "commit_unknown"
assert callback_action("status", "b") == "succeeded,succeeded,leased|dormant|dormant"
assert worker("work", "success") == worker("work", "failure") == "empty"
assert receipts("b") == "00,01,02"
sql("DROP TRIGGER reject_callback_commit ON fw_jobs; DROP FUNCTION reject_callback_commit()")

# Repeat the same checked receipt in a new lease. PostgreSQL commits while
# the fixture withholds the response from the owner.
make_due("b", 2, 30001)
with owned_gate() as gate:
    with parked("park-settlement", "third", host=socket.parent / "ack") as current:
        try:
            reached(current, "receipted")
            gate.armed.set()
            resume(current)
            assert gate.confirmed.wait(timeout=10)
            try:
                assert callback_action("status", "b") == "succeeded,succeeded,succeeded|waiting|stopped"
                assert callback_action("cancel", "b", role="queue_cancel") == "succeeded,succeeded,succeeded"
                with parked("park-release-receipt", "success") as callback:
                    try:
                        reached(callback, "receipted")
                        resume(callback)
                        finish(callback, "current")
                    finally:
                        cancel(callback)
                assert callback_action("status", "b") == "succeeded,succeeded,succeeded|waiting|stopped"
                assert receipts("b") == "00,01,02,08"
                make_due("b", 8, 1001)
                assert worker("work", "success") == "current"
                assert worker("work", "success") == worker("work", "failure") == "empty"
            finally:
                gate.release.set()
            finish(current, "commit_unknown")
        finally:
            cancel(current)
assert gate.selected == 1 and not gate.errors
assert callback_action("status", "b") == "succeeded,succeeded,succeeded|succeeded|stopped"
assert receipts("b") == "00,01,02,08"

assert callback_action("submit", "c") == "waiting,dormant,dormant"
assert worker("reject", "first") == "current"
assert callback_action("status", "c") == "rejected,stopped,stopped|stopped|waiting"
assert worker("work", "failure") == "current" and worker("work", "failure") == "empty"
assert callback_action("status", "c") == "rejected,stopped,stopped|stopped|succeeded"
assert receipts("c") == "09"

assert callback_action("submit", "d") == "waiting,dormant,dormant"
assert callback_action("cancel", "d", role="queue_cancel") == "cancelled"
assert callback_action("status", "d") == "stopped,stopped,stopped|stopped|stopped"
assert worker("work", "success") == worker("work", "failure") == "empty"
assert receipts("d") == "none"

assert callback_action("submit", "e", "success") == "waiting,dormant,dormant"
assert worker("reject", "first") == "current"
assert callback_action("status", "e", "success") == "rejected,stopped,stopped|stopped|absent"
assert sql("SELECT count(*) FROM fw_jobs WHERE op_key LIKE 'chain:" + "e" * 24 + "%'") == "4"

assert callback_action("submit", "f") == "waiting,dormant,dormant"
for delta in (1001,5001):
    assert worker("release", "first") == "current"
    assert callback_action("status", "f") == "waiting,dormant,dormant|dormant|dormant"
    make_due("f", 0, delta)
assert worker("release", "first") == "current"
assert callback_action("status", "f") == "exhausted,stopped,stopped|stopped|waiting"
assert worker("work", "failure") == "current" and receipts("f") == "09"

assert callback_action("submit", "1") == "waiting,dormant,dormant"
sql("UPDATE fw_jobs SET payload='invalid-fixture-code' WHERE op_key='chain:" + "1"*24 + "00'")
assert worker("work", "first") == "terminalized"
assert callback_action("status", "1") == "quarantined,stopped,stopped|stopped|waiting"
assert worker("work", "failure") == "current" and receipts("1") == "09"

assert callback_action("submit", "2", "failure") == "waiting,dormant,dormant"
assert worker("reject", "first") == "current"
assert callback_action("status", "2", "failure") == "rejected,stopped,stopped|absent|waiting"
assert worker("work", "failure") == "current" and receipts("2") == "09"

# Exercise the full exact-identity storage limit without truncation.
assert callback_action("submit", "3", "max") == "waiting," + ",".join(["dormant"] * 7)
assert sql("SELECT max(octet_length(plan_identity)) FROM fw_job_chain_members_v1") == "1023"
assert callback_action("cancel", "3", "max", role="queue_cancel") == "cancelled"
assert callback_action("status", "3", "max") == ",".join(["stopped"] * 8) + "|stopped|stopped"

# A surviving callback keeps exact plan status even after all ordered steps
# are pruned. Ordinary retained receipts protect retired operation IDs.
for position in (0,1,2):
    make_due("b", position, 604800001)
assert call("maintenance", "prune") == "3"
assert callback_action("status", "b") == "pruned_receipt,pruned_receipt,pruned_receipt|succeeded|stopped"
assert callback_action("submit", "b", "different") == "conflict"
assert producer("status", "b") == "conflict"
sql("UPDATE fw_jobs SET floor_ms=floor_ms-604800001,next_ms=next_ms-604800001 WHERE NOT active")
for _ in range(8):
    if call("maintenance", "prune") == "0":
        break
else:
    raise AssertionError("chain callback retention exceeded the bounded fixture rounds")
assert snapshot() == "0|0|11"
assert callback_action("status", "b") == "retired|absent|absent"
assert callback_action("submit", "b", "different") == "retired"
assert receipts("b") == "00,01,02,08"

print("Ordered chain callbacks verified through rollback, rollover, restart, terminal failures, explicit cancellation and retention.")
