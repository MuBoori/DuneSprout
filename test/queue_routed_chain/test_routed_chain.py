"""Exercise durable routed steps and callbacks on an owned PostgreSQL server."""

import copy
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
fixture, queue_grants, chain_grants, cancel_grants, route_grants, chain_route_grants, route_cancel_grants, budget_cutover, budget_schema, inspect_schema, trace_grants = [Path(x).resolve() for x in args]
require_owned_environment()
base = (["ocamlrun"] if bytecode else []) + [fixture]
env = os.environ
owner, admin = "framework_migrator", "framework_admin"
producer, worker, maintenance = "framework_producer", "framework_worker", "framework_maintenance"
operator = "framework_queue_cancel"
socket = Path(env["FRAMEWORK_TEST_SOCKET"])


def sql(role, statement, *, denied=False):
    result = subprocess.run([env["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-h", socket, "-U", role, "-d", "framework_test"],
                            input=statement, text=True, capture_output=True, timeout=10)
    if denied:
        assert result.returncode == 3 and "permission denied" in result.stderr
        return None
    assert result.returncode == 0, (role, result.returncode, result.stderr)
    return result.stdout.strip()


def runtime(role, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), user=role, dbname="framework_test"))
    return dict(env, QUEUE_ROUTED_CHAIN_URI=uri)


def run(*args, role=None):
    result = subprocess.run([*base, *args], env=runtime(role) if role else env, capture_output=True,
                            text=True, timeout=15)
    assert result.returncode == 0, (args[0], result.returncode, result.stderr)
    return result.stdout.strip()


def state(id_):
    return sql(owner, f"""SELECT queue_name||':'||state||':'||attempt
        FROM public.fw_jobs WHERE op_key LIKE 'chain:{id_}%' ORDER BY op_key""").splitlines()


def receipts(id_):
    return sql(owner, f"""SELECT count(*) FROM public.fixture_routed_chain_receipts r
        JOIN public.fixture_routed_chain_intents i USING(job_id)
        WHERE i.operation_key LIKE 'chain:{id_}%'""")


def status(id_, mode="success"):
    return run("status", id_, mode, role=producer)


def attempt(job, destination, handler="done"):
    return run("work", job, destination, handler, role=worker)


def key(n):
    return f"{n:024x}"


run("declarations")
projected = json.loads(run("inspect"))
contract = DiscoverySchema(json.loads(inspect_schema.read_text()))
fields = contract.definitions["manifest"]["properties"]
assert projected["manifest_version"] == 24
for field in ("jobs", "chains"):
    assert contract.matches(fields[field], projected[field])
named_plan, = [chain for chain in projected["chains"] if "default_queue" in chain]
assert named_plan["default_queue"] == "default"
assert [step["queue"] for step in named_plan["steps"]] == ["default", "bulk"]
assert named_plan["on_success"]["queue"] == "default"
assert named_plan["on_failure"]["queue"] == "bulk"
assert "payload" not in named_plan["steps"][0]
for invalid in ("missing_queue", "invalid_queue"):
    mutated = copy.deepcopy(named_plan)
    if invalid == "missing_queue":
        del mutated["on_success"]["queue"]
    else:
        mutated["on_success"]["queue"] += "\n"
    assert not contract.matches(contract.definitions["routed-chain-plan"], mutated)
budgets = projected["budget"]
assert DiscoverySchema(json.loads(budget_schema.read_text())).accepts(budgets)
assert budgets["schema_version"] == 3
assert budgets["groups"][0]["jobs"][0]["cohort"] == "routed_chain"
assert run("migrate-base") == "5"
for role in (producer, worker, maintenance, operator):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for script in (queue_grants, chain_grants, cancel_grants, route_grants, chain_route_grants, route_cancel_grants):
    sql(owner, script.read_text())
sql(owner, f"""
GRANT SELECT, INSERT ON public.fixture_routed_chain_intents TO {producer};
GRANT SELECT ON public.fixture_routed_chain_intents TO {worker},{maintenance},{operator};
GRANT UPDATE(pruned_job_id) ON public.fixture_routed_chain_intents TO {maintenance};
GRANT SELECT ON public.fixture_routed_chain_receipts TO {producer},{maintenance},{operator};
GRANT SELECT, INSERT ON public.fixture_routed_chain_receipts TO {worker};
""")

for forbidden in (
    "UPDATE public.fw_jobs SET queue_name='bulk' WHERE false",
    "UPDATE public.fw_job_chain_members_v1 SET plan_identity='other' WHERE false",
    "DELETE FROM public.fixture_routed_chain_receipts WHERE false",
):
    sql(operator, forbidden, denied=True)

history = """SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position"""
before_schema = sql(owner, history)
constraint = sql(owner, """SELECT pg_get_constraintdef(oid) FROM pg_constraint
    WHERE conrelid='public.fw_jobs'::regclass AND conname='fw_jobs_route_identity_v1'""")
# Make a disposable inconsistent legacy table whose old constraint name still
# exists. A fresh routed-chain migration must check the data, not only the name.
sql(owner, """ALTER TABLE public.fw_jobs DROP CONSTRAINT fw_jobs_route_identity_v1;
              ALTER TABLE public.fw_jobs ADD CONSTRAINT fw_jobs_route_identity_v1 CHECK (true);
              INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
              VALUES (repeat('a',32),'fixture.first',131071,'count',true,0,0,1,1,0,0);""")
assert run("migrate-routed") == "migration_refused"
assert sql(owner, history) == before_schema
assert sql(owner, """SELECT count(*) FROM pg_constraint
    WHERE conrelid='public.fw_jobs'::regclass AND conname='fw_jobs_route_identity_v2'""") == "0"
sql(owner, f"""DELETE FROM public.fw_jobs WHERE op_key=repeat('a',32);
    ALTER TABLE public.fw_jobs DROP CONSTRAINT fw_jobs_route_identity_v1;
    ALTER TABLE public.fw_jobs ADD CONSTRAINT fw_jobs_route_identity_v1 {constraint}""")
frozen = env.get("QUEUE_ROUTED_CHAIN_FROZEN")
if frozen:
    # Populate the old cohort before upgrade. The frozen executable must
    # still acquire its old row after widening the constraint.
    sql(owner, """INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
                  VALUES (repeat('b',32),'fixture.first',131070,'count',true,0,0,1,1,0,0)""")
assert run("migrate-routed") == "1"
assert sql(owner, history).splitlines()[:-1] == before_schema.splitlines()
if frozen:
    probe = subprocess.run([Path(frozen).resolve()], env=runtime(worker), input="release\n",
                           capture_output=True, text=True, timeout=10)
    assert probe.returncode == 0 and probe.stdout.strip() == "acquired"
    sql(owner, "DELETE FROM public.fw_jobs WHERE op_key=repeat('b',32)")

rolled = key(1)
assert run("rollback", rolled, "success", role=producer) == "rolled_back"
assert status(rolled) == "not_observed|absent|absent"
assert state(rolled) == []
assert sql(owner, "SELECT physical FROM public.fw_job_gate") == "0"

origin, other_origin = "1" * 32, "2" * 32
sql(owner, "BEGIN; " + run("trace-schema") + "; COMMIT;")
completed = key(2)
assert run("facade", completed, "success", origin, role=producer) == "unavailable"
assert status(completed) == "not_observed|absent|absent" and state(completed) == []
sql(owner, trace_grants.read_text())
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([*base, "facade", completed, "success", origin],
                          env=runtime(producer, socket.parent / "ack"),
                          text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        assert gate.confirmed.wait(timeout=8)
        try:
            assert status(completed) == "waiting,dormant|dormant|dormant"
        finally:
            gate.release.set()
        assert process.communicate(timeout=10)[0].strip() == "commit_unknown"
        assert process.returncode == 0
assert gate.selected == 1 and not gate.errors
assert run("facade", completed, "success", other_origin, role=producer) == "observed"
assert run("facade", completed, "alternate", other_origin, role=producer) == "conflict"
assert sql(owner, f"""SELECT right(j.op_key,2)||':'||t.trace_id FROM fw_jobs j
    JOIN fw_job_trace_v1 t ON j.id=t.job_id WHERE j.op_key LIKE 'chain:{completed}%'
    ORDER BY j.op_key""").splitlines() == [slot + ":" + origin for slot in ["00","01","08","09"]]

assert state(completed) == ["default:0:0", "bulk:5:0", "default:5:0", "bulk:5:0"]
assert sql(owner, f"""SELECT count(DISTINCT plan_digest) FROM public.fixture_routed_chain_intents
    WHERE operation_key LIKE 'chain:{completed}%'""") == "1"
assert sql(owner, f"""SELECT min(version),max(version) FROM public.fw_jobs
    WHERE op_key LIKE 'chain:{completed}%'""") == "196605|196605"
assert status(completed, "alternate") == "conflict|absent|absent"

if frozen:
    probe = subprocess.run([Path(frozen).resolve()], env=runtime(worker),
                           capture_output=True, text=True, timeout=10)
    assert probe.returncode == 0 and probe.stdout.strip() == "empty"
    print("Frozen standalone named worker ignored the same logical routed chain job.")

assert attempt("first", "priority") == "empty"
assert attempt("second", "bulk") == "empty"
assert attempt("success", "default") == "empty"
assert attempt("first", "default", "retry") == "current"
assert state(completed)[0] == "default:0:1" and receipts(completed) == "0"
sql(owner, f"""UPDATE public.fw_jobs SET next_ms=floor_ms
    WHERE op_key='chain:{completed}00'""")
# The old destination of a dormant successor is independently pinned.
sql(owner, f"""UPDATE public.fw_jobs SET queue_name='default'
    WHERE op_key='chain:{completed}01'""")
assert status(completed) == "indeterminate|absent|absent"
assert attempt("first", "default") == "settlement_refused"
assert state(completed)[:2] == ["default:1:2", "default:5:0"]
assert receipts(completed) == "1"
sql(owner, f"""UPDATE public.fw_jobs SET queue_name='bulk' WHERE op_key='chain:{completed}01';
    UPDATE public.fw_jobs SET floor_ms=1,next_ms=30001 WHERE op_key='chain:{completed}00'""")
assert attempt("first", "default") == "current"
assert receipts(completed) == "1"
assert attempt("second", "default") == "empty"
with owned_gate() as gate:
    with subprocess.Popen([*base, "work", "second", "bulk", "pause_before_settlement"],
                          env=runtime(worker, socket.parent / "ack"),
                          text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as process:
        try:
            assert select.select([process.stdout], [], [], 8)[0]
            assert process.stdout.readline().strip() == "receipt_committed"
            assert run("cancel", completed, "success", role=operator) == "in_flight"
            gate.armed.set()
            process.stdin.write("settle\n")
            process.stdin.flush()
            assert gate.confirmed.wait(timeout=8)
            assert status(completed) == "succeeded,succeeded|waiting|stopped"
        finally:
            gate.release.set()
            if not gate.confirmed.is_set() and process.poll() is None:
                process.kill()
        assert process.communicate(timeout=10)[0].strip() == "commit_unknown"
        assert process.returncode == 0
assert gate.selected == 1 and not gate.errors
assert attempt("second", "bulk") == "empty"
assert status(completed) == "succeeded,succeeded|waiting|stopped"

# Archive only ordered members while the selected success callback is still live.
sql(owner, f"""UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001
              WHERE op_key IN ('chain:{completed}00','chain:{completed}01')""")
assert run("prune", role=maintenance) == "2|empty"
assert status(completed) == "pruned,pruned|waiting|stopped"
receipt = sql(owner, f"""DELETE FROM public.fixture_routed_chain_receipts
    WHERE job_id=(SELECT job_id FROM public.fixture_routed_chain_intents
                 WHERE operation_key='chain:{completed}01') RETURNING job_id""")
assert receipt.isdecimal()
assert status(completed) == "indeterminate|absent|absent"
sql(owner, f"INSERT INTO public.fixture_routed_chain_receipts(job_id) VALUES ({receipt})")
assert status(completed) == "pruned,pruned|waiting|stopped"

assert attempt("success", "default") == "current"
assert attempt("failure", "bulk") == "empty"
assert receipts(completed) == "3"

failed = key(3)
assert run("submit", failed, "fail", role=producer) == "waiting,dormant|dormant|dormant"
assert attempt("first", "default") == "current"
assert attempt("second", "bulk") == "current"
assert status(failed, "fail") == "succeeded,failed|stopped|waiting"
assert attempt("success", "default") == "empty"
assert attempt("failure", "bulk") == "current"
assert receipts(failed) == "2"

cancelled = key(4)
assert run("submit", cancelled, "success", role=producer) == "waiting,dormant|dormant|dormant"
assert run("cancel", cancelled, "success", role=operator) == "cancelled"
assert status(cancelled) == "stopped,stopped|stopped|stopped"
assert receipts(cancelled) == "0"

sql(owner, "UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001 WHERE NOT active")
sql(owner, """INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
                  VALUES (repeat('b',32),'fixture.first',131070,'',false,2,1,604800001,1,0,0);
              UPDATE public.fw_job_gate SET physical=physical+1""")
assert run("prune", role=maintenance) == "11|empty"
assert sql(owner, "SELECT physical FROM public.fw_job_gate") == "0"
assert status(completed) == "retired|absent|absent"
# A valid rejected step without a receipt and its selected failure callback
# remain reconcilable. A receipt cannot skip a missing ordered predecessor,
# and a success callback needs receipts for all steps.
assert status(failed, "fail") == "retired|absent|absent"
for slot in ("00", "01"):
    job_id = sql(owner, f"""DELETE FROM public.fixture_routed_chain_receipts
        WHERE job_id=(SELECT job_id FROM public.fixture_routed_chain_intents
                     WHERE operation_key='chain:{completed}{slot}') RETURNING job_id""")
    assert job_id.isdecimal()
    assert status(completed) == "indeterminate|absent|absent"
    sql(owner, f"INSERT INTO public.fixture_routed_chain_receipts(job_id) VALUES ({job_id})")
    assert status(completed) == "retired|absent|absent"
# Both callback receipts on one archived plan are impossible even though each
# individual marker has the exact destination and plan digest.
sql(owner, f"""INSERT INTO public.fixture_routed_chain_receipts(job_id)
    SELECT job_id FROM public.fixture_routed_chain_intents WHERE operation_key='chain:{completed}09'""")
assert status(completed) == "indeterminate|absent|absent"
sql(owner, f"""DELETE FROM public.fixture_routed_chain_receipts
    WHERE job_id=(SELECT job_id FROM public.fixture_routed_chain_intents
                 WHERE operation_key='chain:{completed}09')""")
assert status(completed, "alternate") == "conflict|absent|absent"
assert run("submit", completed, "success", role=producer) == "retired|absent|absent"
assert run("facade", completed, "success", other_origin, role=producer) == "retired"
assert sql(owner, "SELECT count(*) FROM fw_job_trace_v1") == "0"
sql(owner, f"""UPDATE public.fixture_routed_chain_intents SET queue_name='priority'
    WHERE operation_key='chain:{completed}08'""")
assert status(completed) == "conflict|absent|absent"
assert run("submit", completed, "success", role=producer) == "conflict|absent|absent"
assert state(completed) == [] and receipts(completed) == "3"
assert run("migrate-budget") == "1"
managed = "framework_budget_worker"
sql(admin, f"CREATE ROLE {managed} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {managed}")
sql(owner, budget_cutover.read_text())
sql(owner, f"""GRANT SELECT ON public.fw_job_chain_members_v1, public.fixture_routed_chain_intents TO {managed};
              GRANT SELECT, INSERT ON public.fixture_routed_chain_receipts TO {managed}""")
first_managed, next_managed = key(5), key(6)
for id_ in (first_managed, next_managed):
    assert run("submit", id_, "success", role=producer) == "waiting,dormant|dormant|dormant"
assert run("work", "first", "default", "stale_budget", role=managed) == "invalid_config"
assert run("work", "first", "default", "managed_hold", role=managed) == "acquired"
assert run("work", "first", "default", "managed_done", role=managed) == "empty"
assert sum(status(id_).startswith("leased") for id_ in (first_managed, next_managed)) == 1
leased = next(id_ for id_ in (first_managed, next_managed) if status(id_).startswith("leased"))
sql(owner, f"""UPDATE public.fw_jobs SET floor_ms=1,next_ms=30001
              WHERE op_key='chain:{leased}00'""")
assert run("work", "first", "default", "managed_done", role=managed) == "current"
assert status(leased) == "succeeded,waiting|dormant|dormant"
assert receipts(leased) == "1"
assert run("work", "first", "default", "managed_hold", role=managed) == "acquired"
print("Routed chain publication, callback selection, rollback, retry, exact pruning and reconciliation passed.")
