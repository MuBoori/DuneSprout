"""Qualify optional durable trace correlation across ordered jobs and callbacks."""
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
import test_account_catalog as catalog

catalog.require_owned_environment()
arguments = sys.argv[1:]
bytecode = arguments[:1] == ["--bytecode"]
fixture, queue_grants, chain_grants, cancel_grants, trace_grants = map(Path, arguments[1:] if bytecode else arguments)
fixture = fixture.resolve()
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
trace_a = "1" * 32
trace_b = "2" * 32
for role in ("producer", "worker", "maintenance", "queue_cancel"):
    catalog.psql("ADMIN", f"CREATE ROLE framework_{role} LOGIN; "
                          f"GRANT CONNECT ON DATABASE framework_test TO framework_{role}")


def sql(statement):
    return catalog.psql("MIGRATION", statement)


def args(role, action, *params, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=host, dbname="framework_test", user="framework_" + role))
    return [*(["ocamlrun"] if bytecode else []), fixture, action, *params], dict(os.environ, FRAMEWORK_TEST_CHAIN_URI=uri)


def call(role, action, *params):
    command, env = args(role, action, *params)
    result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=20)
    assert result.returncode == 0 and not result.stderr, (action, result.returncode, len(result.stderr))
    return result.stdout.splitlines()


def traced(action, key, trace=trace_a, mode="both"):
    return call("producer", "trace-" + action, key * 24, mode, trace)


def callback_action(action, key, *, mode="both", role="producer"):
    return call(role, action + "-callbacks", key * 24, mode)


def trace_rows(key):
    return sql(f"""SELECT coalesce(string_agg(right(job.op_key,2) || ':' || coalesce(trace.trace_id, 'absent'),
                        ',' ORDER BY job.op_key), 'none')
        FROM fw_jobs job LEFT JOIN fw_job_trace_v1 trace ON trace.job_id=job.id
        WHERE job.op_key LIKE 'chain:{key * 24}%'""")


def rows(trace, *slots):
    return ",".join(f"{slot:02x}:{trace}" for slot in slots)


def work(action, stage, trace):
    assert call("worker", "trace-worker", action, stage) == [trace, "current"]


def make_due(key, position):
    operation_id = f"chain:{key * 24}{position:02x}"
    assert sql(f"""UPDATE fw_jobs SET floor_ms=floor_ms-1001,next_ms=next_ms-1001
                   WHERE op_key='{operation_id}' RETURNING id""").isdigit()


def stored_counts():
    return sql("""SELECT physical,(SELECT count(*) FROM fw_jobs),
        (SELECT count(*) FROM fw_job_chain_members_v1),(SELECT count(*) FROM demo_work_items),
        (SELECT count(*) FROM fw_job_trace_v1) FROM fw_job_gate""")


assert call("producer", "migrate-callbacks") == []
for grant in (queue_grants, chain_grants, cancel_grants):
    sql(grant.read_text())
sql("""GRANT SELECT (id,op_key,original_job_id,mode,requested_delay_ms,pruned_job_id)
       ON demo_work_items TO framework_queue_cancel;
       GRANT SELECT (work_item_id) ON demo_work_receipts TO framework_queue_cancel""")

assert callback_action("submit", "a") == ["waiting,dormant,dormant"]
assert call("producer", "migrate-traces") == []
assert trace_rows("a") == rows("absent", 0, 1, 2, 8, 9)
baseline = stored_counts()
assert call("producer", "facade", "b"*24, "both", trace_a) == ["unavailable"]
assert traced("enqueue", "b") == ["error"]  # optional trace write grant is absent
assert stored_counts() == baseline
assert callback_action("status", "b") == ["not_observed|absent|absent"]
sql(trace_grants.read_text())
assert traced("submit", "a") == ["waiting,dormant,dormant"]
assert trace_rows("a") == rows("absent", 0, 1, 2, 8, 9)
work("reject", "first", "untraced")
work("done", "failure", "untraced")

assert traced("rollback", "b") == ["rollback"]
assert stored_counts() == baseline
assert traced("enqueue", "b") == ["3"]
assert trace_rows("b") == rows(trace_a, 0, 1, 2, 8, 9)
assert traced("enqueue", "b", trace_b) == ["conflict"]
assert traced("submit", "b", trace_b) == ["waiting,dormant,dormant"]
assert trace_rows("b") == rows(trace_a, 0, 1, 2, 8, 9)
work("retry", "first", trace_a)
make_due("b", 0)
work("done", "first", trace_a)
work("done", "second", trace_a)
work("done", "third", trace_a)
work("done", "success", trace_a)
assert call("worker", "trace-worker", "done", "failure") == ["empty"]
assert callback_action("status", "b") == ["succeeded,succeeded,succeeded|succeeded|stopped"]

# PostgreSQL commits all reserved jobs and their traces while the producer
# has yet to receive acknowledgement. Reconcile on a separate connection.
with owned_gate() as gate:
    command, env = args("producer", "facade", "c" * 24, "both", trace_b, host=socket.parent / "ack")
    gate.armed.set()
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as client:
        try:
            assert gate.confirmed.wait(timeout=10)
            assert callback_action("status", "c") == ["waiting,dormant,dormant|dormant|dormant"]
            assert trace_rows("c") == rows(trace_b, 0, 1, 2, 8, 9)
            gate.release.set()
            output, diagnostic = client.communicate(timeout=10)
            assert (client.returncode, output, diagnostic) == (0, "commit_unknown\n", "")
        finally:
            if client.poll() is None:
                client.kill()
                client.wait(timeout=5)

assert call("producer", "facade", "c"*24, "both", trace_a) == ["observed"]
assert traced("submit", "c") == ["waiting,dormant,dormant"]
work("reject", "first", trace_b)
work("done", "failure", trace_b)
assert call("worker", "trace-worker", "done", "success") == ["empty"]
assert callback_action("status", "c") == ["rejected,stopped,stopped|stopped|succeeded"]
assert trace_rows("c") == rows(trace_b, 0, 1, 2, 8, 9)

assert traced("submit", "d", mode="max") == [",".join(["waiting"] + ["dormant"] * 7)]
assert trace_rows("d") == rows(trace_a, *range(10))
assert callback_action("cancel", "d", mode="max", role="queue_cancel") == ["cancelled"]
assert trace_rows("d") == rows(trace_a, *range(10))
assert callback_action("status", "d", mode="max") == [",".join(["stopped"] * 8) + "|stopped|stopped"]

print("Ordered steps and callbacks kept their original trace through retries, rollback and commit reconciliation.")
