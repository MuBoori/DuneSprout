"""Real PostgreSQL leases shared by separate reviewed worker processes."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema
from test_account_catalog import require_owned_environment

options = sys.argv[1:]
bytecode = options[:1] == ["--bytecode"]
fixture, grants, cutover, contract, *operator_grants = [
    Path(path).resolve() for path in options[int(bytecode):]
]
operators = ("framework_queue_cancel", "framework_queue_batch_cancel", "framework_queue_batch_retire")
fixture_command = (["ocamlrun"] if bytecode else []) + [fixture]
require_owned_environment()
environ = os.environ
admin = "framework_admin"
owner = "framework_migrator"
legacy = "framework_worker"
managed = "framework_budget_worker"
producer = "framework_producer"


def sql(role, statement, expected_error=None):
    result = subprocess.run([environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-v", "VERBOSITY=sqlstate", "-h", environ["FRAMEWORK_TEST_SOCKET"],
                             "-U", role, "-d", "framework_test"], input=statement, text=True,
                            capture_output=True, timeout=10)
    if expected_error:
        assert result.returncode and expected_error in result.stderr, (role, result.returncode, result.stderr)
    else:
        assert result.returncode == 0, (role, result.returncode, result.stderr)
    return result.stdout.strip()


def uri(role):
    return "postgresql:///?" + urlencode(dict(host=environ["FRAMEWORK_TEST_SOCKET"],
                                                user=role, dbname="framework_test"))


def run(*args, env=None):
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, (Path(args[0]).name, result.returncode, result.stderr)
    return result.stdout.strip()


def enqueue(name, operation):
    assert run(*fixture_command, "enqueue", "fixture." + name, f"{operation:032x}",
               env=dict(environ, QUEUE_BUDGET_PRODUCER_URI=uri(producer))) == "enqueued"


def say(process, text):
    process.stdin.write(text + "\n")
    process.stdin.flush()


def hear(process, expected=None):
    assert select.select([process.stdout], [], [], 10)[0], (process.pid, process.poll())
    value = process.stdout.readline().strip()
    if expected is not None:
        assert value == expected, (process.pid, value, expected)
    return value


@contextmanager
def worker(name, *, login=managed, kind="matched"):
    with subprocess.Popen([*fixture_command, "worker", kind, "fixture." + name], text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(environ, QUEUE_BUDGET_WORKER_URI=uri(login))) as child:
        try:
            hear(child, "ready")
            yield child
            if child.poll() is None:
                assert child.wait(timeout=5) == 0, (child.returncode, child.stderr.read())
            else:
                assert child.returncode in (0, -9), (child.returncode, child.stderr.read())
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


@contextmanager
def hold_gate(slot):
    command = [environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
               "-h", environ["FRAMEWORK_TEST_SOCKET"], "-U", owner, "-d", "framework_test"]
    with subprocess.Popen(command, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            say(child, "BEGIN;")
            say(child, f"SELECT slot FROM public.fw_job_budget_v1 WHERE slot={slot} FOR UPDATE;")
            hear(child, str(slot))
            yield
            say(child, "COMMIT;")
            say(child, "SELECT 'released';")
            hear(child, "released")
            child.stdin.close()
            assert child.wait(timeout=5) == 0
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def await_shared_waiters():
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        count = sql(admin, f"""SELECT count(*) FROM pg_catalog.pg_stat_activity
            WHERE usename='{managed}' AND wait_event_type='Lock'
              AND query LIKE '%fw_job_budget_v1%'
              AND cardinality(pg_catalog.pg_blocking_pids(pid)) > 0""")
        if count == "2":
            return
        time.sleep(.01)
    raise AssertionError("both independent queue workers must wait on the held group row")


def poll(name, response, *, kind="matched", login=managed, finish=False):
    with worker(name, kind=kind, login=login) as candidate:
        say(candidate, "claim")
        hear(candidate, response)
        if finish:
            say(candidate, "finish")
            hear(candidate, "finished")


def job(operation):
    return sql(owner, f"""SELECT state,attempt,reason FROM public.fw_jobs
        WHERE op_key='{operation:032x}'""")


def receipts():
    return sql(owner, "SELECT count(*) FROM public.fixture_budget_receipts")


report = json.loads(run(*fixture_command, "inspect", env={key: value for key, value in environ.items()
                                                if key in ("PATH", "CAML_LD_LIBRARY_PATH")}))
definition = DiscoverySchema(json.loads(contract.read_text()))
assert definition.accepts(report)
assert report == {"schema_version": 1, "kind": "postgresql_job_lease_budget", "groups": [
    {"slot": 1, "name": "shared", "max_leases": 1, "jobs": [
        {"name": "fixture.fast", "version": 1}, {"name": "fixture.slow", "version": 1}]},
    {"slot": 2, "name": "independent", "max_leases": 2, "jobs": [
        {"name": "fixture.additional", "version": 1}, {"name": "fixture.other", "version": 1}]}
]}

assert run(*fixture_command, "install-default") == "2"
history_query = "SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position"
old_history = sql(owner, history_query).splitlines()
assert len(old_history) == 2
for role in (producer, legacy, managed, "framework_maintenance", *operators):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(owner, grants.read_text())
sql(owner, "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT UPDATE ON TABLES TO PUBLIC")
assert run(*fixture_command, "install") == "1"
history = sql(owner, history_query).splitlines()
assert len(history) == 3 and history[:2] == old_history
assert run(*fixture_command, "install") == "0"
for grant in operator_grants:
    sql(owner, grant.read_text())
sql(owner, f"""
GRANT SELECT, INSERT ON public.fixture_budget_intents TO {producer};
GRANT SELECT ON public.fixture_budget_receipts TO {producer};
GRANT SELECT ON public.fixture_budget_intents TO {legacy}, {managed};
GRANT SELECT, INSERT ON public.fixture_budget_receipts TO {legacy}, {managed};
""")

# The dedicated role is optional. A retained, already populated ordinary queue
# continues before the cutover and its migration remains unchanged.
enqueue("ordinary", 1)
poll("ordinary", "acquired", login=legacy, kind="stock", finish=True)
assert job(1) == "2|1|0" and receipts() == "1"

def expect_atomic_refusal():
    sql(owner, cutover.read_text(), expected_error="P0001")
    sql(legacy, "SELECT id FROM public.fw_jobs")
    sql(managed, "SELECT id FROM public.fw_jobs", expected_error="42501")


expect_atomic_refusal()
sql(owner, """ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE UPDATE ON TABLES FROM PUBLIC;
              REVOKE UPDATE ON ALL TABLES IN SCHEMA public FROM PUBLIC""")
sql(owner, f"GRANT UPDATE (pin_a) ON public.fw_job_budget_v1 TO {managed}")
expect_atomic_refusal()
sql(owner, f"REVOKE UPDATE (pin_a) ON public.fw_job_budget_v1 FROM {managed}")
sql(owner, f"GRANT UPDATE (lock_slot) ON public.fw_jobs TO {managed}")
expect_atomic_refusal()
sql(owner, f"REVOKE UPDATE (lock_slot) ON public.fw_jobs FROM {managed}")
if int(sql(admin, "SHOW server_version_num")) >= 170000:
    for grantee in (managed, "PUBLIC"):
        sql(owner, f"GRANT MAINTAIN ON public.fw_jobs TO {grantee}")
        expect_atomic_refusal()
        sql(owner, f"REVOKE MAINTAIN ON public.fw_jobs FROM {grantee}")
    sql(admin, f"GRANT pg_maintain TO {legacy}")
    expect_atomic_refusal()
    sql(admin, f"REVOKE pg_maintain FROM {legacy}")
sql(owner, "ALTER TABLE public.fw_jobs ENABLE ROW LEVEL SECURITY")
expect_atomic_refusal()
sql(owner, "ALTER TABLE public.fw_jobs DISABLE ROW LEVEL SECURITY")

sql(admin, f"CREATE ROLE inherited_queue_read; GRANT inherited_queue_read TO {legacy}")
sql(owner, "GRANT SELECT ON public.fw_jobs TO inherited_queue_read")
expect_atomic_refusal()
sql(admin, f"REVOKE inherited_queue_read FROM {legacy}")
sql(admin, """CREATE ROLE alternate_worker LOGIN; CREATE ROLE alternate_worker_grants;
              GRANT CONNECT ON DATABASE framework_test TO alternate_worker;
              GRANT alternate_worker_grants TO alternate_worker""")
sql(owner, "GRANT UPDATE (attempt) ON public.fw_jobs TO alternate_worker_grants")
expect_atomic_refusal()
sql(owner, "REVOKE UPDATE (attempt) ON public.fw_jobs FROM alternate_worker_grants")
sql(owner, cutover.read_text())
for cancellation in operators[:2]:
    sql(cancellation, "UPDATE public.fw_jobs SET state=state WHERE false")
    sql(cancellation, "UPDATE public.fw_jobs SET attempt=attempt WHERE false", expected_error="42501")
sql(operators[2], "SELECT id FROM public.fw_jobs WHERE false")
sql(operators[2], "DELETE FROM public.fw_jobs WHERE false", expected_error="42501")
sql("framework_maintenance", "DELETE FROM public.fw_jobs WHERE false")
sql("framework_maintenance", "UPDATE public.fw_jobs SET attempt=attempt WHERE false", expected_error="42501")
sql(legacy, "SELECT id FROM public.fw_jobs", expected_error="42501")
sql(managed, "UPDATE public.fw_job_budget_v1 SET pin_a=0", expected_error="42501")
sql(managed, "UPDATE public.fw_jobs SET job_name='fixture.other'", expected_error="42501")
sql(producer, "UPDATE public.fw_jobs SET state=1", expected_error="42501")
sql(owner, cutover.read_text())  # exact repeat is harmless
sql(admin, f"ALTER ROLE {managed} SET default_transaction_isolation TO 'repeatable read'")
assert sql(managed, "SHOW default_transaction_isolation") == "repeatable read"

for name, operation in [("fast", 2), ("slow", 3), ("other", 4), ("ordinary", 5)]:
    enqueue(name, operation)
poll("fast", "database", login=legacy, kind="stock")
poll("fast", "invalid_config", kind="stock")
poll("fast", "invalid_config", kind="mismatch")
poll("ordinary", "invalid_config", kind="mismatch")
assert all(job(operation) == "0|0|0" for operation in (2, 3, 4, 5))

with worker("fast") as fast, worker("slow") as slow:
    with hold_gate(1):
        say(fast, "claim")
        say(slow, "claim")
        await_shared_waiters()
        # A worker whose pin uses another gate can make business progress
        # while both shared-group claim transactions are actually blocked.
        poll("other", "acquired", finish=True)
        assert receipts() == "2"
    results = [hear(fast), hear(slow)]
    assert sorted(results) == ["acquired", "empty"], results
    first = results.index("acquired")
    winner = [fast, slow][first]
    pair = [2, 3]
    assert job(pair[first]) == "1|1|0" and job(pair[1 - first]) == "0|0|0"
    say(winner, "renew")
    hear(winner, "renewed")
    poll("ordinary", "acquired", finish=True)
    assert receipts() == "3"
    say(winner, "finish")
    hear(winner, "finished")
poll(["fast", "slow"][1-first], "acquired", finish=True)
assert receipts() == "5"

# A known-dead independent process leaves its original generation durably
# held. Await the actual database lease boundary, then select that recovery
# even though another job of the same key has been due longer.
enqueue("slow", 6)
with worker("slow") as crashed:
    say(crashed, "claim")
    hear(crashed, "acquired")
    crashed.kill()
    assert crashed.wait(timeout=5) == -9
enqueue("slow", 7)
poll("slow", "empty")
assert job(6) == "1|1|0" and job(7) == "0|0|0"
assert sql(owner, f"""SELECT first.next_ms > second.next_ms
    FROM public.fw_jobs first, public.fw_jobs second
    WHERE first.op_key='{6:032x}' AND second.op_key='{7:032x}'""") == "t"
remaining = int(sql(owner, f"""SELECT greatest(0,next_ms -
    floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint)
    FROM public.fw_jobs WHERE op_key='{6:032x}'"""))
assert 0 <= remaining <= 30_000
time.sleep((remaining + 100) / 1000)
with worker("slow") as repaired:
    say(repaired, "claim")
    hear(repaired, "acquired")
    assert job(6) == "1|2|0" and job(7) == "0|0|0"
    say(repaired, "finish")
    hear(repaired, "finished")
poll("slow", "acquired", finish=True)
assert receipts() == "7"

# Seed an earlier valid expiration under the disposable migration owner to
# exercise an independently still-live stale process losing its generation.
enqueue("fast", 8)
with worker("fast") as stale:
    say(stale, "claim")
    hear(stale, "acquired")
    sql(owner, f"""WITH stamp AS
     (SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint - 10 AS expired)
     UPDATE public.fw_jobs SET next_ms=stamp.expired, floor_ms=stamp.expired-30000
     FROM stamp WHERE op_key='{8:032x}'""")
    with worker("fast") as recovered:
        say(recovered, "claim")
        hear(recovered, "acquired")
        say(stale, "stale")
        hear(stale, "lost")
        assert receipts() == "7" and job(8) == "1|2|0"
        say(recovered, "release")
        hear(recovered, "released")
    assert job(8) == "0|2|0"

# A limit of two admits jobs with different registered identities and blocks
# a third until a real worker releases one current lease.
for name, operation in [("other", 9), ("additional", 10), ("additional", 11)]:
    enqueue(name, operation)
with worker("other") as first, worker("additional") as second:
    say(first, "claim")
    hear(first, "acquired")
    say(second, "claim")
    hear(second, "acquired")
    assert job(9) == job(10) == "1|1|0" and job(11) == "0|0|0"
    poll("additional", "empty")
    say(first, "release")
    hear(first, "released")
    poll("additional", "acquired", finish=True)
    say(second, "finish")
    hear(second, "finished")
assert job(9) == "0|1|0" and job(10) == job(11) == "2|1|0" and receipts() == "9"

print("Queue budget catalog, dedicated role cutover, competing workers, receipts and real lease recovery passed.")
