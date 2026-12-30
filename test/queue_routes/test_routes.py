"""Real PostgreSQL routing with owned worker, producer and migration roles."""

from copy import deepcopy
import json
import os
from pathlib import Path
import select
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from discovery_schema import DiscoverySchema
from test_account_catalog import require_owned_environment

args = sys.argv[1:]
bytecode = args[:1] == ["--bytecode"]
if bytecode:
    args = args[1:]
(binary, queue_grants, route_grants, unique_grants, budget_grants,
 route_schema, budget_schema, old_budget_schema) = [Path(value).resolve() for value in args]
require_owned_environment()
env = os.environ
base = (["ocamlrun"] if bytecode else []) + [binary]
admin, owner = "framework_admin", "framework_migrator"
producer, worker, keeper = "framework_producer", "framework_worker", "framework_maintenance"
budget = "framework_budget_worker"
socket = Path(env["FRAMEWORK_TEST_SOCKET"])
frozen = env.get("QUEUE_ROUTE_FROZEN_PROBE")


def sql(login, statement, denied=False):
    result = subprocess.run([env["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-v", "VERBOSITY=sqlstate", "-h", socket,
                             "-U", login, "-d", "framework_test"],
                            input=statement, text=True, capture_output=True, timeout=10)
    if denied:
        assert result.returncode != 0, (login, result.returncode)
    else:
        assert result.returncode == 0, (login, result.returncode, result.stderr)
    return result.stdout.strip()


def runtime(login, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), user=login, dbname="framework_test"))
    return dict(env, QUEUE_ROUTE_URI=uri)


def run(*args, login=None, environment=None):
    result = subprocess.run([*base, *args], env=environment or (env if login is None else runtime(login)),
                            text=True, capture_output=True, timeout=20)
    assert result.returncode == 0, (args[0], result.returncode, result.stderr)
    return result.stdout.strip()


def key(operation):
    return f"{operation:032x}"


def produce(action, name, route, operation):
    return run("producer", action, name, route, key(operation), login=producer)


def receive(process, expected):
    assert select.select([process.stdout], [], [], 5)[0]
    observed = process.stdout.readline().strip()
    assert observed == expected, (observed, expected)


def job(operation):
    return sql(owner, f"""SELECT version,queue_name,state,attempt FROM public.fw_jobs
        WHERE op_key='{key(operation)}'""")


def receipt_order():
    return sql(owner, """SELECT i.operation_key
        FROM public.fixture_queue_route_receipts r
        JOIN public.fixture_queue_route_intents i USING(job_id) ORDER BY r.id""").splitlines()


offline_env = {name: val for name, val in env.items() if name in ("PATH", "CAML_LD_LIBRARY_PATH")}
route_doc, budget_doc, old_doc = map(json.loads, run("inspect", environment=offline_env).splitlines())
for schema, doc in [(route_schema, route_doc), (budget_schema, budget_doc), (old_budget_schema, old_doc)]:
    assert DiscoverySchema(json.loads(schema.read_text())).accepts(doc), doc
assert route_doc["worker_order"] == ["priority", "default"]
assert route_doc["jobs"][0] == {"name":"fixture.route","version":65535,"default":"default",
                               "destinations":["default","priority"]}
assert budget_doc["groups"][0]["jobs"][0] == {"name":"fixture.route","version":65535,"cohort":"routed"}
assert old_doc["groups"][0]["jobs"][0] == {"name":"fixture.route","version":65535}
invalid_route = deepcopy(route_doc)
invalid_route["worker_order"][0] += "\n"
assert not DiscoverySchema(json.loads(route_schema.read_text())).accepts(invalid_route)
invalid_budget = deepcopy(budget_doc)
invalid_budget["groups"][0]["jobs"][0]["name"] += "\n"
assert not DiscoverySchema(json.loads(budget_schema.read_text())).accepts(invalid_budget)

assert run("migrate-base") == "3"
history = "SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position"
original_history = sql(owner, history).splitlines()
for role in (producer, worker, keeper, budget):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(owner, queue_grants.read_text())
sql(owner, f"""
GRANT SELECT, INSERT ON public.fixture_queue_route_intents TO {producer};
GRANT SELECT, UPDATE (pruned) ON public.fixture_queue_route_intents TO {keeper};
GRANT SELECT ON public.fixture_queue_route_intents TO {worker}, {budget};
GRANT SELECT, INSERT ON public.fixture_queue_route_receipts TO {worker}, {budget};
GRANT USAGE ON SEQUENCE public.fixture_queue_route_receipts_id_seq TO {worker}, {budget};
""")
assert produce("submit", "legacy", "implicit", 1) == "committed"

# Populated rollout fails atomically if any previously stored row occupies
# either invalid end of the legacy range.
for invalid in (0, 65536):
    sql(owner, f"UPDATE public.fw_jobs SET version={invalid} WHERE op_key='{key(1)}'")
    assert run("migrate-routes") == "migration_refused"
    assert sql(owner, history).splitlines() == original_history
    assert sql(owner, """SELECT count(*) FROM pg_attribute WHERE
        attrelid='public.fw_jobs'::regclass AND attname='queue_name' AND NOT attisdropped""") == "0"
# Historical corruption outside both ranges is never claimed or passed
# to an application retention adapter.
sql(owner, f"""UPDATE public.fw_jobs SET version=131071,active=false,state=3,attempt=3,
     reason=2,payload='',floor_ms=1,next_ms=604800001 WHERE op_key='{key(1)}'""")
assert run("claim", "legacy", "legacy", "default", login=worker) == "empty"
assert run("failed", login=keeper) == "unknown"
assert run("prune", login=keeper) == "0 repair"
sql(owner, f"""UPDATE public.fw_jobs SET version=65535,active=true,state=0,attempt=0,
     reason=0,payload='count',floor_ms=1,next_ms=1 WHERE op_key='{key(1)}'""")
assert run("migrate-routes") == "1"
assert sql(owner, history).splitlines()[:3] == original_history
assert job(1) == "65535|default|0|0"
sql(owner, route_grants.read_text())
sql(owner, unique_grants.read_text())
sql(owner, f"""
GRANT SELECT, INSERT ON public.fw_job_trace_v1 TO {producer};
GRANT SELECT ON public.fw_job_trace_v1 TO {worker}, {budget};
GRANT SELECT ON public.fixture_queue_route_receipts TO {producer}, {keeper};
""")
sql(owner, "UPDATE public.fw_jobs SET version=131071", denied=True)
sql(owner, "UPDATE public.fw_jobs SET queue_name='priority' WHERE version=65535", denied=True)
sql(worker, "UPDATE public.fw_jobs SET queue_name='priority'", denied=True)
sql(producer, "UPDATE public.fw_jobs SET queue_name='priority'", denied=True)

assert produce("submit", "named", "not_registered", 99) == "denied"
assert run("enqueue-rollback", key(98), login=producer) == "rolled_back"
assert job(98) == "" and produce("status", "named", "priority", 98) == "unobserved"
assert produce("injected", "named", "implicit", 2) == "accepted"
assert produce("injected", "named", "implicit", 2) == "accepted"
assert produce("injected", "named", "priority", 2) == "conflict"
for name, op in [("named",3), ("named",4), ("other",5)]:
    assert produce("submit", name, "priority", op) == "committed"
assert job(2) == "131070|default|0|0"
assert job(5) == "65536|priority|0|0"
assert produce("status", "named", "priority", 2) == "conflict"
assert produce("status", "named", "default", 2) == "committed"
assert produce("submit", "named", "priority", 2) == "conflict"
assert run("implicit-claim", login=worker) == "invalid_config"
assert job(1) == "65535|default|0|0"
if frozen:
    with subprocess.Popen([Path(frozen).resolve()], env=runtime(worker), text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as old:
        try:
            receive(old, "acquired")
            assert job(1) == "65535|default|1|1" and job(2) == "131070|default|0|0"
            old.stdin.write("release\n")
            old.stdin.flush()
            receive(old, "released")
            assert old.wait(timeout=5) == 0
        finally:
            if old.poll() is None:
                old.kill()
                old.wait(timeout=5)
assert run("run", "legacy", "1", login=worker) == "1 0 0"
if frozen:
    old = subprocess.run([Path(frozen).resolve()], env=runtime(worker), text=True,
                         capture_output=True, timeout=10)
    assert old.returncode == 0 and old.stdout.strip() == "empty"
    print("Frozen legacy worker passed identical logical identity isolation.")
assert receipt_order() == [key(1)] and job(2) == "131070|default|0|0"
# Two equal due timestamps preserve the physical id tiebreak. Within the
# highest priority queue the eligible logical job types rotate.
sql(owner, f"""UPDATE public.fw_jobs SET next_ms=1,floor_ms=1
    WHERE op_key IN ('{key(3)}','{key(4)}')""")
assert run("run", "order", "3", login=worker) == "3 0 0"
assert receipt_order() == list(map(key, [1,3,5,4])) and job(2) == "131070|default|0|0"

# An independently lost commit acknowledgement must be reconciled on the
# original destination and conflict on a different one.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([*base, "producer", "injected", "named", "priority", key(6)],
                          env=runtime(producer, socket.parent / "ack"),
                          text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        assert gate.confirmed.wait(timeout=5)
        try:
            assert produce("status", "named", "priority", 6) == "committed"
            assert produce("status", "named", "default", 6) == "conflict"
        finally:
            gate.release.set()
        assert child.communicate(timeout=10)[0].strip() == "commit_unknown" and child.returncode == 0
assert gate.selected == 1 and not gate.errors

assert run("run", "reverse", "1", login=worker) == "1 0 0"
assert receipt_order()[-1] == key(2)
assert job(6) == "131070|priority|0|0"
assert run("run", "order", "1", login=worker) == "1 0 0"

# Preserve an exact route through local retry and retained reconciliation.
assert produce("submit", "named", "priority", 7) == "committed"
sql(owner, f"""UPDATE public.fw_jobs SET active=true,state=1,attempt=3,reason=0,
                  floor_ms=1,next_ms=30001 WHERE op_key='{key(7)}'""")
assert run("run", "terminal", "1", login=worker) == "1 1 0"
assert job(7) == "131070|priority|3|3"
# Move only the disposable terminal horizon to verify retention below.
sql(owner, f"""UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001 WHERE op_key='{key(7)}'""")
row = sql(owner, f"SELECT id FROM public.fw_jobs WHERE op_key='{key(7)}'")
assert run("failed", login=keeper) == "fixture.route:65535"
assert run("legacy-prune", login=keeper) == "blocked"
assert run("retry", "default", key(7), key(8), row, login=producer) == "conflict"
sql(owner, f"""UPDATE public.fixture_queue_route_intents SET destination='default'
    WHERE operation_key='{key(7)}'""")
assert produce("status", "named", "priority", 7) == "indeterminate"
assert run("retry", "default", key(7), key(8), row, login=producer) == "indeterminate"
assert job(8) == "" and produce("status", "named", "priority", 8) == "unobserved"
sql(owner, f"""UPDATE public.fixture_queue_route_intents SET destination='priority'
    WHERE operation_key='{key(7)}'""")
assert run("retry", "priority", key(7), key(8), row, login=producer) == "retried"
assert job(8) == "131070|priority|0|0"
assert run("run", "order", "1", login=worker) == "1 0 0"

assert produce("trace", "unique", "priority", 9) == "committed"
assert produce("trace", "unique", "default", 10) == "duplicate"
assert produce("injected", "unique", "default", 10) == "duplicate"
assert sql(owner, "SELECT version FROM public.fw_job_uniqueness_v1") == "1"
assert run("run", "order", "1", login=worker) == "1 0 0"
assert sql(owner, "SELECT count(*) FROM public.fw_job_uniqueness_v1") == "0"
# Move only the disposable retention timestamps. Existing typed pruning
# removes job and trace rows, preserves routes in durable domain evidence.
sql(owner, "UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001 WHERE NOT active")
assert run("prune", login=keeper) == "9 empty"
assert sql(owner, "SELECT count(*) FROM public.fw_job_trace_v1") == "0"
assert produce("status", "named", "priority", 7) == "pruned"
assert produce("injected", "named", "priority", 7) == "accepted"
assert produce("status", "named", "default", 7) == "conflict"
assert produce("status", "other", "priority", 7) == "conflict"
assert produce("submit", "other", "priority", 7) == "conflict"
assert run("retry", "priority", key(7), key(97), row, login=producer) == "conflict"
assert job(97) == "" and produce("status", "named", "priority", 97) == "unobserved"
assert produce("status", "legacy", "implicit", 1) == "pruned"

# Keep the queue-local identity rotation across two one-job invocations.
for name, operation in [("named",13), ("named",14), ("other",15)]:
    assert produce("submit", name, "priority", operation) == "committed"
assert run("run", "repeat", "1", login=worker).splitlines() == ["1 0 0", "1 0 0"]
assert receipt_order()[-2:] == [key(13), key(15)]
assert job(14) == "131070|priority|0|0"
assert run("run", "order", "1", login=worker) == "1 0 0"

# A routed budget counts the cohort's leases across two durable destinations.
assert run("migrate-budgets") == "1"
sql(owner, budget_grants.read_text())
assert produce("submit", "named", "priority", 11) == "committed"
assert produce("submit", "other", "default", 12) == "committed"
assert run("claim", "old_budget", "legacy", "default", login=budget) == "invalid_config"
with subprocess.Popen([*base, "claim", "budget", "named", "priority"],
                      env=runtime(budget), text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as holding:
    try:
        receive(holding, "acquired")
        assert run("claim", "budget", "other", "default", login=budget) == "empty"
        assert job(12) == "65536|default|0|0"
        holding.stdin.write("finish\n")
        holding.stdin.flush()
        receive(holding, "finished")
        assert holding.wait(timeout=5) == 0
    finally:
        if holding.poll() is None:
            holding.kill()
            holding.wait(timeout=5)
print("Named queue migration, mixed cohorts, FIFO, receipts, commit recovery, pruning and shared budgets verified.")
