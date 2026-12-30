"""Exercise per-attempt provider ownership through the real durable dispatcher."""
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from test_account_catalog import cli, psql, require_owned_environment

fixture, demo, grants = map(lambda name: str(Path(name).resolve()), sys.argv[1:])
require_owned_environment()
cli("migrate", executable=demo)
psql("ADMIN", """CREATE ROLE framework_worker LOGIN;
    CREATE ROLE framework_producer LOGIN;
    CREATE ROLE framework_maintenance LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_worker,framework_producer,framework_maintenance""")
psql("MIGRATION", Path(grants).read_text())
psql("MIGRATION", """CREATE TABLE public.provider_fixture_receipts(job_id bigint PRIMARY KEY);
    GRANT SELECT, INSERT ON public.provider_fixture_receipts TO framework_worker""")

def worker_env(socket_path):
    return dict(os.environ, FRAMEWORK_TEST_PROVIDER_URI="postgresql:///?" + urlencode({
        "host": str(socket_path), "dbname": "framework_test", "user": "framework_worker",
    }))


def sql(statement):
    return psql("MIGRATION", statement)


def seed(*payloads):
    assert all(payload in {"alpha", "beta", "invalid"} for payload in payloads)
    sql("TRUNCATE provider_fixture_receipts,demo_work_retries,demo_work_receipts,demo_work_items,fw_jobs")
    for suffix, payload in enumerate(payloads, 1):
        sql(f"""INSERT INTO fw_jobs (op_key,job_name,version,payload,active,state,attempt,
                    next_ms,floor_ms,reason,lock_slot)
            VALUES ('{suffix:032x}','providers.fixture',1,'{payload}',true,0,0,0,0,0,0)""")


def call(mode, *, park=False, gate=None):
    socket_path = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    if gate:
        socket_path = socket_path.parent / "ack"
    with subprocess.Popen([fixture, mode], env=worker_env(socket_path), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as process:
        try:
            if gate:
                assert select.select([process.stdout], [], [], 10)[0], "receipt did not reach the barrier"
                assert process.stdout.readline().strip() == b"RECORDING"
                gate.armed.set()
                process.stdin.write(b"GO\n")
                process.stdin.flush()
                try:
                    assert gate.confirmed.wait(timeout=5), "receipt COMMIT did not arrive"
                    state("alpha|1|1", 1)
                finally:
                    gate.release.set()
            if park:
                markers = set()
                for _ in range(2):
                    assert select.select([process.stdout], [], [], 10)[0], "owned dispatch did not park"
                    markers.add(process.stdout.readline().strip())
                assert markers == {b"PARKED", b"ACQUIRING"}
                process.send_signal(signal.SIGTERM)
            output, error = process.communicate(timeout=18)
            assert (process.returncode, error) == (0, b""), (process.returncode, error[-1024:])
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=3)
    rows = output.decode("ascii").splitlines()
    if mode == "cancel":
        assert not any(row in {"PARKED", "ACQUIRING"} for row in rows)
    return rows[0], [tuple(row.split()[2].split(",")) for row in rows[1:]]


def state(expected, receipts):
    observed = sql("SELECT payload,state,attempt FROM fw_jobs ORDER BY op_key")
    receipt_count = sql("SELECT count(*) FROM provider_fixture_receipts")
    assert (observed, receipt_count) == (expected, str(receipts)), (observed, receipt_count)


entered = ("acquire_base", "acquire_dependent", "entered_handler", "joined_child",
           "release_dependent", "release_base")
partial = ("acquire_base", "acquire_dependent", "joined_child", "release_base")


def partial_cleanup():
    seed("alpha")
    assert call("refuse_cleanup") == ("END 1 0 0 0 0 0 0 1", [("alpha", *partial)])
    state("alpha|1|1", 0)


def abandoned_acquisition():
    seed("alpha")
    full = ("acquire_base", "acquire_dependent", "joined_child", "release_dependent", "release_base")
    assert call("abandon") == ("LOST", [("alpha", *full)])
    state("alpha|1|1", 0)


seed("alpha")
assert call("success") == ("END 1 1 0 0 0 0 1 0", [("alpha", *entered)])
state("|2|1", 1)

seed("alpha", "beta")
summary, order = call("mixed")
assert summary == "END 3 2 1 0 0 0 3 0"
assert sorted(order) == [("alpha", *entered), ("alpha", *entered), ("beta", *entered)]
state("|2|2\n|2|1", 2)

seed("alpha")
assert call("refuse") == ("END 1 0 1 0 0 0 0 0", [("alpha", *partial)])
state("alpha|0|1", 0)

seed("alpha")
assert call("duplicate") == ("END 1 0 0 0 0 0 0 1", [("alpha", "acquire_base", "joined_child", "release_base")])
state("alpha|1|1", 0)

seed("alpha")
assert call("exception") == ("END 1 0 0 0 0 0 1 1", [("alpha", *entered)])
state("alpha|1|1", 0)

seed("alpha")
assert call("cleanup") == ("END 1 0 0 0 0 0 1 1", [("alpha", *entered)])
state("alpha|1|1", 1)

seed("alpha")
with owned_gate() as gate:
    summary, order = call("cleanup_ack", gate=gate)
    assert gate.selected == 1 and not gate.errors
    assert summary == "END 1 0 0 0 1 0 1 0", summary
    assert order == [("alpha", *entered)]
state("alpha|1|1", 1)

seed("invalid")
assert call("invalid") == ("END 1 0 0 1 0 0 0 0", [])
state("|4|0", 0)

partial_cleanup()
abandoned_acquisition()

seed("alpha", "beta")
summary, order = call("cancel", park=True)
selected, succeeded, released, terminalized, unknown, errors, logged, failed = map(int, summary.split()[1:])
assert (selected, succeeded, terminalized, errors, logged, failed) == (2, 0, 0, 0, 1, 0), summary
assert released + unknown == selected, summary
assert sorted(order) == [("alpha", *entered), ("beta", *partial)]
# A heartbeat interrupted inside its owned transaction leaves a held lease.
# A quiesced lease gets a fenced release. Both paths must close every provider.
rows = sql("SELECT state,attempt FROM fw_jobs ORDER BY state,op_key").splitlines()
assert rows == ["0|1"] * released + ["1|1"] * unknown, (summary, rows)
assert sql("SELECT count(*) FROM provider_fixture_receipts") == "0"

print("Durable workers scoped providers through success, retry, refused startup, exceptions and signal cancellation.")
print("Concurrent and repeated attempts rejected escaped services, receipts and loggers; cleanup preserved confirmed evidence.")
