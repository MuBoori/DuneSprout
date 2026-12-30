"""Run only under with_postgres.py, with a fresh cluster and the compiled demo."""
import json
import os
from pathlib import Path
import subprocess
import sys

demo, grants = sys.argv[1:]
env = os.environ


def sql(role, statement, denied=False):
    process = subprocess.run(
        [env["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         "-v", "VERBOSITY=sqlstate", "-h", env["FRAMEWORK_TEST_SOCKET"],
         "-U", role, "-d", "framework_test"],
        input=statement, text=True, capture_output=True, timeout=10)
    if denied:
        assert process.returncode and "42501" in process.stderr, (role, process.stderr)
    else:
        assert process.returncode == 0, (role, process.stderr)
    return process.stdout.strip()


migration = json.loads(subprocess.check_output([demo, "migrate", "--json"], timeout=20))
assert migration["ok"] and len(migration["data"]) == 9
producer, worker, maintenance = "framework_producer", "framework_worker", "framework_maintenance"
for role in [producer, worker, maintenance]:
    sql("framework_admin", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql("framework_migrator", Path(grants).read_text())

# Query effective privileges through each actual connection. This catches inherited
# or PUBLIC grants even when the table ACL alone appears sufficiently narrow.
updates = {
    producer: {"fw_job_gate": {"physical", "floor_ms"}, "fw_jobs": {"lock_slot"}},
    worker: {"fw_jobs": {"state", "active", "attempt", "next_ms", "floor_ms", "payload", "reason"}},
    maintenance: {"fw_job_gate": {"physical", "floor_ms"}, "fw_jobs": {"lock_slot"},
                  "demo_work_items": {"pruned_job_id"}},
}
sequences = {
    producer: {"fw_jobs_id_seq", "demo_work_items_id_seq"},
    worker: {"demo_work_receipts_id_seq"}, maintenance: set(),
}
for role, expected in updates.items():
    for table in ["fw_job_gate", "fw_jobs", "demo_work_items", "demo_work_receipts"]:
        actual = sql(role, f"""SELECT attname FROM pg_attribute
            WHERE attrelid='public.{table}'::regclass AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(current_user,attrelid,attnum,'UPDATE')""")
        assert set(actual.splitlines()) == expected.get(table, set()), (role, table)
        assert sql(role, f"""SELECT count(*) FROM pg_attribute
            WHERE attrelid='public.{table}'::regclass AND attnum>0 AND NOT attisdropped
            AND has_column_privilege(current_user,attrelid,attnum,'UPDATE WITH GRANT OPTION')""") == "0"
    actual = sql(role, """SELECT relname FROM pg_class WHERE relkind='S'
        AND relnamespace='public'::regnamespace AND has_sequence_privilege(current_user,oid,'USAGE')""")
    assert set(actual.splitlines()) == sequences[role]

assert sql(producer, "SELECT * FROM public.fw_job_gate FOR UPDATE") == "1|0|0"
sql(producer, """BEGIN;
INSERT INTO public.fw_jobs(op_key,job_name,version,payload,active,state,attempt,next_ms,floor_ms,reason,lock_slot)
VALUES(repeat('a',32),'demo',1,'run',true,0,0,0,0,0,7);
INSERT INTO public.demo_work_items(op_key,original_job_id,mode,requested_delay_ms)
VALUES(repeat('a',32),1,'run',0);
UPDATE public.fw_job_gate SET physical=1 WHERE gate_key=1; COMMIT;""")
assert sql(producer, "SELECT lock_slot FROM public.fw_jobs WHERE id=1 FOR UPDATE") == "7"
sql(worker, """BEGIN;
SELECT id FROM public.fw_jobs WHERE active ORDER BY next_ms,id LIMIT 1 FOR UPDATE SKIP LOCKED;
UPDATE public.fw_jobs SET active=false,state=2,attempt=1,payload='',floor_ms=1,next_ms=604800001,reason=0 WHERE id=1;
INSERT INTO public.demo_work_receipts(work_item_id) VALUES (1);
COMMIT;""")
assert sql(producer, "SELECT work_item_id FROM public.demo_work_receipts") == "1"
for role in [producer, worker, maintenance]:
    sql(role, "SELECT * FROM public.fw_accounts", denied=True)
    sql(role, "CREATE TABLE public.unwanted(id bigint)", denied=True)
    sql(role, "UPDATE public.fw_jobs SET op_key='different'", denied=True)
for role in [producer, maintenance]:
    sql(role, "UPDATE public.fw_jobs SET state=0", denied=True)
    sql(role, "INSERT INTO public.demo_work_receipts(work_item_id) VALUES (1)", denied=True)
for role in [worker, maintenance]:
    sql(role, "INSERT INTO public.fw_jobs DEFAULT VALUES", denied=True)
for role in [producer, worker]:
    sql(role, "DELETE FROM public.fw_jobs", denied=True)
    sql(role, "UPDATE public.demo_work_items SET pruned_job_id=original_job_id", denied=True)
sql(worker, "UPDATE public.fw_job_gate SET physical=0", denied=True)
sql(maintenance, """BEGIN; SELECT id FROM public.fw_jobs WHERE id=1 FOR UPDATE;
UPDATE public.demo_work_items SET pruned_job_id=original_job_id WHERE original_job_id=1;
DELETE FROM public.fw_jobs WHERE id=1;
UPDATE public.fw_job_gate SET physical=0 WHERE gate_key=1; COMMIT;""")
assert sql(producer, "SELECT original_job_id,pruned_job_id FROM public.demo_work_items") == "1|1"
print("Queue role grants verified with three independent logins")
