"""Exercise independent routed members and callbacks on an owned PostgreSQL server."""

from concurrent.futures import ThreadPoolExecutor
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
fixture, queue_grants, batch_grants, cancel_grants, retire_grants, route_grants, batch_route_grants, route_cancel_grants, budget_cutover, budget_schema, trace_grants = [Path(x).resolve() for x in args]
require_owned_environment()
base = (["ocamlrun"] if bytecode else []) + [fixture]
env = os.environ
owner, admin = "framework_migrator", "framework_admin"
producer, worker, maintenance = "framework_producer", "framework_worker", "framework_maintenance"
operator, retirer = "framework_queue_batch_cancel", "framework_queue_batch_retire"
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
    return dict(env, QUEUE_ROUTED_BATCH_URI=uri)


def run(*args, role=None):
    result = subprocess.run([*base, *args], env=runtime(role) if role else env, capture_output=True,
                            text=True, timeout=15)
    assert result.returncode == 0, (args[0], result.returncode, result.stderr)
    return result.stdout.strip()


def state(id_):
    return sql(owner, f"""SELECT queue_name||':'||state||':'||attempt
        FROM public.fw_jobs WHERE op_key LIKE 'batch:{id_}%' ORDER BY op_key""").splitlines()


def receipts(id_):
    return sql(owner, f"""SELECT count(*) FROM public.fixture_routed_batch_receipts r
        JOIN public.fixture_routed_batch_intents i USING(job_id)
        WHERE i.operation_key LIKE 'batch:{id_}%'""")


def status(id_, mode="success"):
    return run("status", id_, mode, role=producer)


def attempt(job, destination, handler="done"):
    return run("work", job, destination, handler, role=worker)


def key(n):
    return f"{n:024x}"


def receipt(id_, slot, *, add):
    key = f"batch:{id_}{slot:02d}"
    internal = f"SELECT job_id FROM public.fixture_routed_batch_intents WHERE operation_key='{key}'"
    if add:
        sql(owner, f"INSERT INTO public.fixture_routed_batch_receipts(job_id) {internal}")
    else:
        sql(owner, f"DELETE FROM public.fixture_routed_batch_receipts WHERE job_id=({internal})")


budget_doc = json.loads(run("inspect"))
assert DiscoverySchema(json.loads(budget_schema.read_text())).accepts(budget_doc)
assert {job["cohort"] for job in budget_doc["groups"][0]["jobs"]} == {"routed_batch"}
assert run("migrate-base") == "5"
for role in (producer, worker, maintenance, operator, retirer):
    sql(admin, f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for script in (queue_grants, batch_grants, cancel_grants, retire_grants, route_grants, batch_route_grants, route_cancel_grants):
    sql(owner, script.read_text())
sql(owner, f"""
GRANT SELECT, INSERT ON public.fixture_routed_batch_intents TO {producer};
GRANT SELECT ON public.fixture_routed_batch_intents TO {worker},{maintenance},{operator},{retirer};
GRANT UPDATE(pruned_job_id,archived_phase) ON public.fixture_routed_batch_intents TO {maintenance};
GRANT SELECT ON public.fixture_routed_batch_receipts TO {producer},{maintenance},{operator},{retirer};
GRANT SELECT, INSERT ON public.fixture_routed_batch_receipts TO {worker};
GRANT SELECT ON public.fw_job_chain_members_v1 TO {worker};
""")
for forbidden in (
    "UPDATE public.fw_jobs SET queue_name='bulk' WHERE false",
    "UPDATE public.fw_job_batches_v1 SET plan_identity='other' WHERE false",
    "DELETE FROM public.fixture_routed_batch_receipts WHERE false",
):
    sql(operator, forbidden, denied=True)
sql(retirer, "SELECT queue_name FROM public.fw_jobs", denied=True)

history = "SELECT version,checksum FROM framework_internal.framework_migrations ORDER BY position"
prior = sql(owner, history)
constraint = sql(owner, """SELECT pg_get_constraintdef(oid) FROM pg_constraint
    WHERE conrelid='public.fw_jobs'::regclass AND conname='fw_jobs_route_identity_v2'""")
sql(owner, """ALTER TABLE public.fw_jobs DROP CONSTRAINT fw_jobs_route_identity_v2;
              ALTER TABLE public.fw_jobs ADD CONSTRAINT fw_jobs_route_identity_v2 CHECK(true);
              INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
              VALUES (repeat('a',32),'fixture.first',196606,'count',true,0,0,1,1,0,0)""")
assert run("migrate-routed") == "migration_refused"
assert sql(owner, history) == prior
assert sql(owner, "SELECT count(*) FROM pg_constraint WHERE conname='fw_jobs_route_identity_v3'") == "0"
sql(owner, f"""DELETE FROM public.fw_jobs WHERE op_key=repeat('a',32);
              ALTER TABLE public.fw_jobs DROP CONSTRAINT fw_jobs_route_identity_v2;
              ALTER TABLE public.fw_jobs ADD CONSTRAINT fw_jobs_route_identity_v2 {constraint}""")
frozen = env.get("QUEUE_ROUTED_BATCH_FROZEN")
if frozen:
    sql(owner, """WITH inserted AS (
        INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
        VALUES ('chain:'||repeat('a',24)||'00','fixture.first',196605,'count',true,0,0,1,1,0,0)
        RETURNING id)
      INSERT INTO public.fw_job_chain_members_v1(job_id,step_count,plan_identity)
      SELECT id,2,'rq1:'||repeat('c',64)||':default' FROM inserted""")
assert run("migrate-routed") == "1"
assert sql(owner, history).splitlines()[:-1] == prior.splitlines()
if frozen:
    probe = subprocess.run([Path(frozen).resolve()], env=runtime(worker), input="release\n",
                           capture_output=True, text=True, timeout=10)
    assert probe.returncode == 0 and probe.stdout.strip() == "acquired"
    sql(owner, "DELETE FROM public.fw_jobs WHERE op_key='chain:'||repeat('a',24)||'00'")


origin, other_origin = "1" * 32, "2" * 32
sql(owner, "BEGIN; " + run("trace-schema") + "; COMMIT;")


def origins(id_):
    return sql(owner, f"""SELECT right(j.op_key,2)||':'||t.trace_id FROM fw_jobs j
        JOIN fw_job_trace_v1 t ON t.job_id=j.id WHERE j.op_key LIKE 'batch:{id_}%'
        ORDER BY j.op_key""").splitlines()


rolled = key(1)
assert run("trace-enqueue", rolled, "success", origin, role=producer) == "error"
assert status(rolled) == "not_observed" and state(rolled) == [] and origins(rolled) == []
sql(owner, trace_grants.read_text())
assert run("trace-rollback", rolled, "success", origin, role=producer) == "rolled_back"
assert status(rolled) == "not_observed" and state(rolled) == [] and origins(rolled) == []
# The first slot has a deliberately absent audit parent. PostgreSQL checks
# it at COMMIT, after all publication writes and both capacity changes.
aborted = key(7)
sql(owner, """CREATE TABLE public.fixture_commit_admission(version bigint PRIMARY KEY);
              INSERT INTO public.fixture_commit_admission VALUES (1);
              ALTER TABLE public.fixture_routed_batch_intents
                ADD CONSTRAINT fixture_commit_admission
                FOREIGN KEY (job_version) REFERENCES public.fixture_commit_admission(version)
                DEFERRABLE INITIALLY DEFERRED""")
assert run("facade", aborted, "success", origin, role=producer) == "commit_unknown"
assert status(aborted) == "not_observed" and state(aborted) == [] and receipts(aborted) == "0"
assert sql(owner, "SELECT count(*) FROM public.fw_job_trace_v1") == "0"
assert sql(owner, "SELECT physical FROM public.fw_job_gate") == "0"
assert sql(owner, "SELECT retained FROM public.fw_job_batch_gate_v1") == "0"
assert sql(owner, "SELECT count(*) FROM public.fixture_routed_batch_intents") == "0"
sql(owner, "ALTER TABLE public.fixture_routed_batch_intents DROP CONSTRAINT fixture_commit_admission")
completed = key(2)
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([*base, "facade", completed, "success", origin], env=runtime(producer, socket.parent / "ack"),
                          text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            assert gate.confirmed.wait(timeout=8)
            assert status(completed) == "2,0,0,0,none"
            assert origins(completed) == [slot + ":" + origin for slot in ["00", "01", "08", "09"]]
        finally:
            gate.release.set()
        assert process.communicate(timeout=10)[0].strip() == "commit_unknown"
        assert process.returncode == 0
assert gate.selected == 1 and not gate.errors
assert run("facade", completed, "success", other_origin, role=producer) == "observed"
assert run("facade", completed, "alternate", other_origin, role=producer) == "conflict"
assert run("trace-submit", completed, "success", other_origin, role=producer) == "2,0,0,0,none"
assert run("trace-enqueue", completed, "success", other_origin, role=producer) == "conflict"
assert origins(completed) == [slot + ":" + origin for slot in ["00", "01", "08", "09"]]
assert status(completed, "alternate") == "conflict"
intruder = key(8)
assert run("nested_status", completed, intruder, role=producer) == "unavailable|unavailable"
assert status(intruder) == "not_observed" and state(intruder) == []
assert state(completed) == ["default:0:0", "bulk:0:0", "priority:5:0", "bulk:5:0"]
sql(owner, f"""UPDATE public.fw_jobs SET active=false,state=5,next_ms=253402300799999
              WHERE op_key='batch:{completed}00'""")
assert status(completed) == "indeterminate"
sql(owner, f"""UPDATE public.fw_jobs SET active=true,state=0,next_ms=floor_ms
              WHERE op_key='batch:{completed}00'""")
if frozen:
    probe = subprocess.run([Path(frozen).resolve()], env=runtime(worker), capture_output=True, text=True, timeout=10)
    assert probe.returncode == 0 and probe.stdout.strip() == "empty"
    print("Frozen named chain worker ignored the same logical routed batch job.")

# The second member runs before the first; slot order constrains the plan,
# while any live member can settle in any order.
assert attempt("first", "priority") == "empty"
sql(owner, f"REVOKE SELECT (trace_id) ON public.fw_job_trace_v1 FROM {worker}")
assert run("work-origin", "second", "bulk", "done", role=worker) == "unavailable"
assert state(completed)[1] == "bulk:0:0" and receipts(completed) == "0"
sql(owner, trace_grants.read_text())
assert run("work-origin", "second", "bulk", "done", role=worker) == origin + "\ncurrent"
assert status(completed) == "1,1,0,0,none"
assert attempt("success", "priority") == "empty"
assert attempt("first", "default", "retry") == "current"
assert state(completed)[0] == "default:0:1"
sql(owner, f"UPDATE public.fw_jobs SET next_ms=floor_ms WHERE op_key='batch:{completed}00'")
# A staged callback's immutable destination is checked before activation.
sql(owner, f"UPDATE public.fw_jobs SET queue_name='default' WHERE op_key='batch:{completed}08'")
assert status(completed) == "indeterminate"
assert attempt("first", "default") == "settlement_refused"
assert run("cancel", completed, "success", role=operator) == "indeterminate"
assert receipts(completed) == "2"
sql(owner, f"""UPDATE public.fw_jobs SET queue_name='priority' WHERE op_key='batch:{completed}08';
               UPDATE public.fw_jobs SET floor_ms=1,next_ms=30001 WHERE op_key='batch:{completed}00'""")
with owned_gate() as gate:
    with subprocess.Popen([*base, "work", "first", "default", "pause_before_settlement"],
                          env=runtime(worker, socket.parent / "ack"), text=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            assert select.select([process.stdout], [], [], 8)[0]
            assert process.stdout.readline().strip() == "receipt_committed"
            assert run("cancel", completed, "success", role=operator) == "in_flight"
            gate.armed.set()
            process.stdin.write("settle\n")
            process.stdin.flush()
            assert gate.confirmed.wait(timeout=8)
            assert status(completed) == "0,2,0,0,success"
        finally:
            gate.release.set()
            if not gate.confirmed.is_set() and process.poll() is None:
                process.kill()
        assert process.communicate(timeout=10)[0].strip() == "commit_unknown"
        assert process.returncode == 0
assert gate.selected == 1 and not gate.errors
assert status(completed) == "0,2,0,0,success" and receipts(completed) == "2"
sql(owner, f"""UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001
    WHERE op_key IN ('batch:{completed}00','batch:{completed}01')""")
assert run("prune", role=maintenance) == "2|empty"
assert run("retire", completed, "success", role=retirer) == "retention_pending"
receipt(completed, 0, add=False)
assert status(completed) == "indeterminate"
receipt(completed, 0, add=True)
assert status(completed) == "0,2,0,0,success"
# A different registered logical identity on the same admitted queue cannot
# acquire the selected callback's original header slot.
sql(owner, f"""UPDATE public.fw_jobs SET job_name='fixture.first',version=262140
              WHERE op_key='batch:{completed}08'""")
assert attempt("first", "priority") == "repair"
assert state(completed)[0] == "priority:0:0"
sql(owner, f"""UPDATE public.fw_jobs SET job_name='fixture.success',version=196606
              WHERE op_key='batch:{completed}08'""")
assert attempt("success", "priority") == "current"
assert attempt("failure", "bulk") == "empty"

failed = key(3)
assert run("trace-enqueue", failed, "fail", other_origin, role=producer) == "2,0,0,0,none"
with ThreadPoolExecutor(max_workers=2) as workers:
    first_result = workers.submit(attempt, "first", "default")
    second_result = workers.submit(attempt, "second", "bulk")
    assert first_result.result(timeout=15) == second_result.result(timeout=15) == "current"
assert status(failed, "fail") == "0,1,1,0,failure"
sql(owner, f"""UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001
              WHERE op_key='batch:{failed}00'""")
assert run("prune", role=maintenance) == "1|empty"
# A failed member can have a receipt. It cannot mask a missing receipt
# on a different, archived succeeded member.
receipt(failed, 1, add=True)
receipt(failed, 0, add=False)
assert status(failed, "fail") == "indeterminate"
receipt(failed, 0, add=True)
assert status(failed, "fail") == "0,1,1,0,failure"
assert attempt("success", "priority") == "empty"
assert run("work-origin", "failure", "bulk", "done", role=worker) == other_origin + "\ncurrent"

cancelled = key(4)
assert run("submit", cancelled, "success", role=producer) == "2,0,0,0,none"
assert run("cancel", cancelled, "success", role=operator) == "cancelled:0,0,0,2,none"
assert receipts(cancelled) == "0"
sql(owner, "UPDATE public.fw_jobs SET floor_ms=1,next_ms=604800001 WHERE NOT active")
assert run("prune", role=maintenance) == "9|empty"
assert status(completed) == "0,2,0,0,success"
receipt(completed, 9, add=True)
assert status(completed) == "indeterminate"
assert run("retire", completed, "success", role=retirer) == "indeterminate"
receipt(completed, 9, add=False)
sql(owner, f"""UPDATE public.fixture_routed_batch_intents SET queue_name='default'
    WHERE operation_key='batch:{completed}08'""")
assert status(completed) == "indeterminate"
assert run("retire", completed, "success", role=retirer) == "indeterminate"
sql(owner, f"""UPDATE public.fixture_routed_batch_intents SET queue_name='priority'
    WHERE operation_key='batch:{completed}08'""")
assert run("retire", completed, "success", role=retirer) == "deleted"
assert status(completed) == "retired"
assert run("facade", completed, "success", other_origin, role=producer) == "retired"
assert run("trace-submit", completed, "success", other_origin, role=producer) == "retired"
assert run("trace-enqueue", completed, "success", other_origin, role=producer) == "conflict"
assert origins(completed) == [] and sql(owner, "SELECT count(*) FROM fw_job_trace_v1") == "0"
assert status(completed, "alternate") == "conflict"
first_job, second_job = [int(value) for value in sql(owner, f"""SELECT job_id
    FROM public.fixture_routed_batch_intents
    WHERE operation_key IN ('batch:{completed}00','batch:{completed}01') ORDER BY operation_key""").splitlines()]
sql(owner, f"""UPDATE public.fixture_routed_batch_intents SET job_id={first_job},pruned_job_id={first_job}
              WHERE operation_key='batch:{completed}01'""")
assert status(completed) == "indeterminate"
sql(owner, f"""UPDATE public.fixture_routed_batch_intents SET job_id={second_job},pruned_job_id={second_job}
              WHERE operation_key='batch:{completed}01'""")
receipt(completed, 1, add=False)
assert status(completed) == "indeterminate"
receipt(completed, 1, add=True)
assert run("retire", failed, "fail", role=retirer) == "deleted"
assert status(failed, "fail") == "retired"
receipt(failed, 0, add=False)
assert status(failed, "fail") == "indeterminate"
receipt(failed, 0, add=True)
assert status(failed, "fail") == "retired"
assert run("retire", cancelled, "success", role=retirer) == "deleted"
assert status(cancelled) == "retired"
assert sql(owner, "SELECT physical FROM public.fw_job_gate") == "0"
assert sql(owner, "SELECT retained FROM public.fw_job_batch_gate_v1") == "0"

assert run("migrate-budget") == "1"
managed = "framework_budget_worker"
sql(admin, f"CREATE ROLE {managed} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {managed}")
sql(owner, budget_cutover.read_text())
sql(owner, f"""GRANT SELECT ON public.fw_job_batches_v1,public.fixture_routed_batch_intents TO {managed};
              GRANT UPDATE(succeeded,failed) ON public.fw_job_batches_v1 TO {managed};
              GRANT SELECT,INSERT ON public.fixture_routed_batch_receipts TO {managed}""")
managed_id = key(5)
assert run("submit", managed_id, "success", role=producer) == "2,0,0,0,none"
assert run("work", "first", "default", "stale_budget", role=managed) == "invalid_config"
assert run("work", "first", "default", "managed_hold", role=managed) == "acquired"
assert run("work", "second", "bulk", "managed_done", role=managed) == "empty"
assert run("cancel", managed_id, "success", role=operator) == "in_flight"
sql(owner, f"UPDATE public.fw_jobs SET floor_ms=1,next_ms=30001 WHERE op_key='batch:{managed_id}00'")
assert run("work", "first", "default", "managed_done", role=managed) == "current"
assert run("work", "second", "bulk", "managed_done", role=managed) == "current"
assert status(managed_id) == "0,2,0,0,success"
print("Named batch migration, concurrent completion, callbacks, cancellation, receipts and shared lease budget passed.")
