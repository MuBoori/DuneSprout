"""Qualify optional trace metadata across the transactional report outbox."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from test_account_catalog import cli, psql, require_owned_environment

demo, service, worker, queue_grants, event_grants, trace_grants = sys.argv[1:]
service, worker = (str(Path(name).resolve()) for name in (service, worker))
require_owned_environment()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
old, traced, rejected, cancelled, uncertain = [letter * 24 for letter in "abcde"]
empty_plan = "0/0/demo.index_report/1/false,1/1/demo.audit_report/1/false"
done_plan = empty_plan.replace("false", "true")


def env(host=socket_dir):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test",
                                             user="framework_producer"))
    return dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri)


def call(operation, event=traced, mode="summary"):
    return subprocess.check_output([service, operation, event, mode], env=env(),
                                   text=True, timeout=12).strip()


def listen(*args):
    return subprocess.check_output([worker, *args], text=True, timeout=12).strip().splitlines()


def sql(statement):
    return psql("MIGRATION", statement)


def trace_rows(event=traced):
    return sql(f"""SELECT slot, trace_id
      FROM fw_event_occurrences o JOIN fw_event_deliveries d ON d.occurrence_id=o.id
      JOIN fw_job_trace_v1 t ON t.job_id=d.original_job_id
      WHERE o.event_key='{event}' ORDER BY slot""").splitlines()


def same_trace(event=traced):
    rows = trace_rows(event)
    assert len(rows) == 2, rows
    trace = rows[0].removeprefix("0|")
    assert re.fullmatch(r"[0-9a-f]{32}", trace) and trace not in ("0" * 32, event), rows
    assert rows == [f"0|{trace}", f"1|{trace}"], rows
    return trace


def counts():
    return sql("""SELECT (SELECT physical FROM fw_job_gate), (SELECT retained FROM fw_event_gate),
                  (SELECT count(*) FROM fw_jobs), (SELECT count(*) FROM fw_event_deliveries),
                  (SELECT count(*) FROM fw_event_occurrences), (SELECT count(*) FROM demo_report_requests),
                  (SELECT count(*) FROM fw_job_trace_v1)""")


cli("migrate", executable=demo)
for role in ("producer", "worker", "maintenance"):
    psql("ADMIN", f"CREATE ROLE framework_{role} LOGIN; "
                  f"GRANT CONNECT ON DATABASE framework_test TO framework_{role}")
for path in (queue_grants, event_grants):
    sql(Path(path).read_text())
assert call("publish", old) == empty_plan
assert call("publish-traced", old) == empty_plan  # Legacy replay requires no trace table.
assert call("alternate") == "invalid_plan"
assert call("publish-traced") == "unavailable"
assert call("status") == "absent"

sql(call("trace-install"))
sql(Path(trace_grants).read_text())
assert counts() == "2|1|2|2|1|1|0"
assert call("publish-traced", old) == empty_plan and trace_rows(old) == []
assert listen("trace-work", "index") == ["UNTRACED", "DONE"]
assert listen("trace-work", "audit") == ["UNTRACED", "DONE"]
assert call("publish-traced", old) == done_plan and trace_rows(old) == []

with ThreadPoolExecutor(max_workers=3) as publishers:
    assert list(publishers.map(lambda _: call("publish-traced"), range(3))) == [empty_plan] * 3
trace = same_trace()
assert call("publish-traced") == empty_plan and same_trace() == trace
assert call("publish-traced", mode="count") == "conflict" and same_trace() == trace
assert counts() == "4|2|4|4|2|2|2"

# Fail after both trace rows were inserted and the first delivery recorded.
sql("ALTER TABLE fw_event_deliveries ADD CONSTRAINT trace_reject_second "
    "CHECK (occurrence_id <= 2 OR slot <> 1)")
assert call("publish-traced", rejected) in ("unavailable", "indeterminate")
assert call("status", rejected) == "absent" and trace_rows(rejected) == []
assert counts() == "4|2|4|4|2|2|2"
sql("ALTER TABLE fw_event_deliveries DROP CONSTRAINT trace_reject_second")

# Park in the second trace insert after the earlier job and trace are provisional.
# An independent session observes the actual lock wait before cancelling.
lock = 18429271
sql(f"""CREATE FUNCTION trace_pause_second() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.fw_jobs WHERE id=NEW.job_id AND job_name='demo.audit_report')
  THEN PERFORM pg_advisory_xact_lock({lock}); END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER trace_pause_second BEFORE INSERT ON fw_job_trace_v1
FOR EACH ROW EXECUTE FUNCTION trace_pause_second();""")
with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                       os.environ["FRAMEWORK_TEST_MIGRATION_URI"]], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, text=True) as holder:
    holder.stdin.write(f"BEGIN; SELECT 'locked' FROM pg_advisory_xact_lock({lock});\n")
    holder.stdin.flush()
    assert select.select([holder.stdout], [], [], 8)[0] and holder.stdout.readline().strip() == "locked"
    try:
        with subprocess.Popen([service, "publish-cancel", cancelled, "summary"], env=env(),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as publisher:
            try:
                deadline = time.monotonic() + 8
                while psql("ADMIN", """SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a
                    ON a.pid=l.pid WHERE l.locktype='advisory' AND NOT l.granted
                    AND a.usename='framework_producer'""") != "1":
                    assert time.monotonic() < deadline, "second trace insert did not block"
                    time.sleep(0.05)
                assert counts() == "4|2|4|4|2|2|2"
                assert publisher.communicate("CANCEL\n", timeout=12)[0].strip() == "cancelled"
                assert publisher.returncode == 0
            finally:
                if publisher.poll() is None:
                    publisher.kill()
                    publisher.wait(timeout=5)
    finally:
        holder.communicate("ROLLBACK;\n\\q\n", timeout=5)
sql("DROP TRIGGER trace_pause_second ON fw_job_trace_v1; DROP FUNCTION trace_pause_second()")
assert call("status", cancelled) == "absent" and counts() == "4|2|4|4|2|2|2"

line = f"trace_id={trace}"
assert listen("trace-retry", "index") == [line, "RETRY"]
assert listen("trace-work", "audit") == [line, "DONE"]
sql(f"UPDATE fw_jobs SET floor_ms=0,next_ms=1000 WHERE op_key='event:{traced}00'")
assert listen("trace-work", "index") == [line, "DONE"]
assert same_trace() == trace and call("status") == done_plan
assert sql("SELECT count(*) FROM fw_event_receipts") == "4"

# Real grouped pruning removes metadata but retains the already confirmed effects.
sql("UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE NOT active")
assert listen("prune") == ["2 LIMIT"] and listen("prune") == ["2 LIMIT"]
assert trace_rows() == [] and counts() == "0|2|0|4|2|2|0"
assert call("publish-traced") == done_plan and trace_rows() == []

with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([service, "publish-traced", uncertain, "summary"],
                          env=env(socket_dir.parent / "ack"), stdout=subprocess.PIPE,
                          text=True) as publisher:
        try:
            assert gate.confirmed.wait(timeout=7)
            confirmed_trace = same_trace(uncertain)
            assert call("status", uncertain) == empty_plan
        finally:
            gate.release.set()
        assert publisher.communicate(timeout=10)[0].strip() == "unknown" and publisher.returncode == 0
assert gate.selected == 1 and not gate.errors
assert call("publish-traced", uncertain) == empty_plan and same_trace(uncertain) == confirmed_trace
assert confirmed_trace != trace
with ThreadPoolExecutor(max_workers=2) as listeners:
    logs = list(listeners.map(lambda name: listen("trace-work", name), ["index", "audit"]))
assert logs == [[f"trace_id={confirmed_trace}", "DONE"]] * 2, logs
assert call("status", uncertain) == done_plan
print("Verified one trace across both real listeners, rollback, cancellation, retry, replay, uncertain commit and pruning.")
