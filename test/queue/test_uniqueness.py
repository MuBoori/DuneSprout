"""Verify database uniqueness and normal settlement with independent queue processes."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

catalog.require_owned_environment()
args = sys.argv[1:]
bytecode = args[:1] == ["--bytecode"]
if bytecode:
    args = args[1:]
fixture, queue_grants, retry_grants, unique_grants, unique_retry_grants = map(Path.resolve, map(Path, args))
roles = dict(producer="framework_producer", worker="framework_worker",
             retry="framework_queue_retry", maintenance="framework_maintenance")
def provision(role):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")


def invocation(role, *args):
    uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                            dbname="framework_test", user=roles[role]))
    runner = ["ocamlrun"] if bytecode else []
    return [*runner, fixture, *map(str, args)], dict(os.environ, FRAMEWORK_TEST_UNIQUE_URI=uri)


def invoke(role, *args):
    command, env = invocation(role, *args)
    proc = subprocess.run(command, env=env, capture_output=True, text=True, timeout=20)
    assert proc.returncode == 0 and not proc.stderr, (args[0], proc.returncode, len(proc.stderr))
    return proc.stdout.strip()


for role in ("producer", "worker", "maintenance"):
    provision(roles[role])
assert invoke("producer", "migrate") == ""


def sql(statement):
    return catalog.psql("MIGRATION", statement)


assert catalog.psql("ADMIN", "SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname='framework_queue_retry')") == "t"
for grant in (queue_grants, unique_grants):
    sql(grant.read_text())
assert sql("""SELECT has_table_privilege('framework_producer','fw_job_uniqueness_v1','INSERT'),
                     has_table_privilege('framework_worker','fw_job_uniqueness_v1','DELETE')""") == "t|t"
assert sql("""SELECT has_table_privilege('framework_producer','fw_job_uniqueness_v1','DELETE'),
                     has_table_privilege('framework_worker','fw_job_uniqueness_v1','INSERT'),
                     has_table_privilege('framework_maintenance','fw_job_uniqueness_v1','DELETE')""") == "f|f|f"


def key(n):
    return f"{n:032x}"


def submit(n, mode="count", delay=0, version=1):
    return invoke("producer", "submit", version, key(n), mode, delay)


def status(n, mode="count", delay=0):
    return invoke("producer", "status", 1, key(n), mode, delay)


def worker(action):
    return invoke("worker", action, 1)


def active():
    return sql("SELECT count(*) FROM fw_job_uniqueness_v1")


def gate():
    return sql("SELECT physical FROM fw_job_gate")


def race(*calls):
    admin = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
             os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    with subprocess.Popen(admin, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as lock:
        try:
            lock.stdin.write("BEGIN; SELECT physical FROM fw_job_gate FOR UPDATE;\n")
            lock.stdin.flush()
            assert select.select([lock.stdout], [], [], 10)[0] and lock.stdout.readline().strip().isdigit()
            with ThreadPoolExecutor(max_workers=len(calls)) as pool:
                pending = [pool.submit(call) for call in calls]
                try:
                    deadline = time.monotonic() + 7
                    while time.monotonic() < deadline:
                        blocked = catalog.psql("ADMIN", """
                          SELECT count(*) FROM pg_stat_activity
                          WHERE usename IN ('framework_producer','framework_queue_retry')
                            AND wait_event_type = 'Lock' AND query LIKE '%fw_job_gate%'""")
                        if blocked == str(len(calls)):
                            break
                        time.sleep(.02)
                    else:
                        raise AssertionError("both sessions must contend for queue admission")
                finally:
                    lock.stdin.write("ROLLBACK;\n")
                    lock.stdin.flush()
                return [task.result(timeout=20) for task in pending]
        finally:
            lock.stdin.close()
            try:
                lock.wait(timeout=5)
            except subprocess.TimeoutExpired:
                lock.kill()
                lock.wait(timeout=5)


def make_due(job_id, amount):
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-{amount},next_ms=next_ms-{amount}
                   WHERE id={job_id} AND active
                   RETURNING (next_ms<=floor(extract(epoch FROM clock_timestamp())*1000))""") == "t"


assert invoke("producer", "rollback", 1, key(99), "count") == "rollback"
assert status(99) == "not_observed" and active() == gate() == "0"
outcomes = race(lambda: submit(1, "count", 30000), lambda: submit(2, "summary", 30000))
assert sorted(outcomes) == ["duplicate", "waiting"], outcomes
winner, loser = (1, 2) if outcomes[0] == "waiting" else (2, 1)
winner_mode, loser_mode = ("count", "summary") if winner == 1 else ("summary", "count")
assert status(winner, winner_mode, 30000) == "waiting"
assert submit(winner, winner_mode, 30000) == "waiting"
assert submit(winner, loser_mode, 30000) == "conflict"
assert status(loser, loser_mode, 30000) == "not_observed"
assert worker("lease") == "empty"
assert active() == gate() == "1"

# Fail closed when the optional authority is withdrawn. No partial insertion.
sql("REVOKE INSERT ON fw_job_uniqueness_v1 FROM framework_producer")
assert submit(3, "other") == "unavailable" and status(3, "other") == "not_observed"
assert active() == gate() == "1"
sql("GRANT INSERT ON fw_job_uniqueness_v1 TO framework_producer")

assert submit(4, "other", 86400000) == "waiting"
assert submit(5, "count", 86400000, version=2) == "waiting"
assert active() == gate() == "3"
assert submit(6) == "duplicate"

job_id = sql(f"SELECT id FROM fw_jobs WHERE op_key='{key(winner)}'")
make_due(job_id, 30001)
command, env = invocation("worker", "stale", 1)
with subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as first:
    try:
        assert select.select([first.stdout], [], [], 20)[0] and first.stdout.readline().strip() == "leased"
        assert worker("lease") == "empty"
        make_due(job_id, 30001)
        assert worker("release") == "current"
        first.stdin.write("release\n")
        first.stdin.flush()
        reply, diagnostics = first.communicate(timeout=20)
        assert (first.returncode, reply.strip(), len(diagnostics)) == (0, "lost", 0)
    finally:
        if first.poll() is None:
            first.kill()
            first.wait(timeout=5)
assert active() == gate() == "3" and submit(6) == "duplicate"

make_due(job_id, 30001)
assert worker("lease") == "leased"
make_due(job_id, 30001)
assert worker("lease") == "terminalized"
assert status(winner, winner_mode, 30000) == "exhausted"
assert active() == "2" and gate() == "3"


# Only now opt in to the retry login. All ordinary producer and worker
# transitions above ran without it.
provision(roles["retry"])
for grant in (retry_grants, unique_retry_grants):
    sql(grant.read_text())
assert sql("""SELECT has_table_privilege('framework_queue_retry','fw_job_uniqueness_v1','INSERT'),
                     has_table_privilege('framework_queue_retry','fw_job_uniqueness_v1','UPDATE')""") == "t|f"


def retry(n):
    return invoke("retry", "retry", 1, job_id, key(winner), key(n))


# A producer racing the operator retry cannot reserve the same scope.
retry_outcome, submit_outcome = race(lambda: retry(6), lambda: submit(7))
assert (retry_outcome, submit_outcome) in (("committed", "duplicate"), ("conflict", "waiting"))
assert active() == "3" and gate() == "4"
if retry_outcome == "conflict":
    assert status(6, winner_mode) == "not_observed"
    assert worker("reject") == "current"
    assert status(7) == "rejected" and retry(6) == "committed"
else:
    assert status(7) == "not_observed"
assert retry(8) == "conflict"
assert status(6, winner_mode) == "waiting"
assert worker("work") == "current"
assert status(6, winner_mode) == "succeeded"
assert status(winner, winner_mode, 30000) == "exhausted"
assert active() == "2" and sql("SELECT count(*) FROM demo_work_receipts") == "1"
assert submit(9) == "waiting"
sql("REVOKE DELETE ON fw_job_uniqueness_v1 FROM framework_worker")
assert worker("reject-error") == "error"
assert status(9) == "leased" and active() == "3" and submit(10) == "duplicate"
sql("GRANT DELETE ON fw_job_uniqueness_v1 TO framework_worker")
job_id = sql(f"SELECT id FROM fw_jobs WHERE op_key='{key(9)}'")
make_due(job_id, 30001)
assert worker("reject") == "current"
assert status(9) == "rejected" and active() == "2"

print("Scoped queue uniqueness verified across producer, retry and worker PostgreSQL processes.")
