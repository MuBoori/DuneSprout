"""Verify real HTTP-to-queue correlation using separate PostgreSQL roles."""
import http.client
import json
import os
from contextlib import closing
from pathlib import Path
import re
import select
import subprocess
import sys
from urllib.parse import urlencode

consumer, demo, grants, trace_grants = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
operation = "12000000000000000000000000000004"


def sql(query, user="framework_migrator"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-U", user, "-h", socket, "-d", "framework_test"], input=query,
                          text=True, capture_output=True, check=True, timeout=10).stdout.strip()


def role_env(role):
    return dict(os.environ, FRAMEWORK_TEST_TRACE_URI="postgresql:///?" +
                urlencode(dict(dbname="framework_test", user="framework_" + role, host=socket)))


def run(*args, role="worker"):
    return subprocess.check_output([consumer, *args], env=role_env(role), text=True, timeout=15).strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("worker", "maintenance", "producer"):
    sql(f"CREATE ROLE framework_{role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_{role}",
        "framework_admin")
sql(Path(grants).read_text())
sql(run("install") + """
GRANT SELECT, INSERT (operation_key,job_id) ON trace_fixture_intents TO framework_producer;
GRANT SELECT (operation_key,job_id), UPDATE (receipt) ON trace_fixture_intents TO framework_worker;
""")

with subprocess.Popen([consumer, "serve"], env=role_env("producer"), text=True, bufsize=1,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as producer:
    def read():
        assert select.select([producer.stdout], [], [], 8)[0], "producer response timed out"
        return producer.stdout.readline().strip()

    def send(command):
        producer.stdin.write(command + "\n")
        producer.stdin.flush()

    try:
        listening = read()
        assert listening.startswith("LISTENING "), listening
        port = int(listening.removeprefix("LISTENING "))

        def request():
            inbound = {"traceparent": f"00-{operation}-0123456789abcdef-01",
                       "X-Request-ID": operation, "baggage": "session=sentinel",
                       "Cookie": "session=sentinel"}
            with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=6)) as client:
                client.request("GET", "/trace", headers=inbound)
                response = client.getresponse()
                body = response.read().decode()
            assert response.status == 200, response.status
            assert body.startswith("trace_id="), body
            body = body.removeprefix("trace_id=")
            assert re.fullmatch("[0-9a-f]{32}", body) and body not in (operation, "0" * 32), body
            return body

        first = request()
        # Refused correlation INSERT rolls back job, intent and gate together.
        send("SUBMIT")
        assert read() == "UNAVAILABLE"
        assert sql("SELECT physical,(SELECT count(*) FROM fw_jobs),"
                   "(SELECT count(*) FROM trace_fixture_intents) FROM fw_job_gate") == "0|0|0"
        sql(Path(trace_grants).read_text())
        send("ROLLBACK")
        assert read() == "ROLLED_BACK"
        assert sql("SELECT physical,(SELECT count(*) FROM fw_jobs),"
                   "(SELECT count(*) FROM trace_fixture_intents),"
                   "(SELECT count(*) FROM fw_job_trace_v1) FROM fw_job_gate") == "0|0|0|0"
        send("SUBMIT")
        assert read() == "COMMITTED"
        assert sql("SELECT trace_id FROM fw_job_trace_v1") == first
        second = request()
        assert second != first
        send("SUBMIT")
        assert read() == "COMMITTED"
        assert sql("SELECT trace_id FROM fw_job_trace_v1") == first
        send("PLAIN")
        assert read() == "COMMITTED"
        send("FAILJOB")
        assert read() == "COMMITTED"
    finally:
        if producer.poll() is None:
            send("STOP")
            assert producer.wait(timeout=8) == 0
    http_logs = producer.stderr.read().splitlines()

assert http_logs == [f"LOG source=http event={event} trace_id={trace}"
                     for trace in (first, second)
                     for event in ("started", "application level=info marker=checkpoint", "returned")], http_logs


def by_operation(key):
    return f"(SELECT id FROM fw_jobs WHERE op_key='{key}')"


first_job = by_operation(operation)
failed_key = "12000000000000000000000000000007"
sql(f"UPDATE fw_job_trace_v1 SET trace_id='malformed' WHERE job_id={first_job}")
assert run("invalid") == "INVALID"
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE op_key='{operation}'") == "0|0"
sql(f"UPDATE fw_job_trace_v1 SET trace_id='{first}' WHERE job_id={first_job}")


def observed(attempt, trace, outcome, key):
    suffix = "" if trace is None else f" trace_id={trace}"
    marker = "UNTRACED" if trace is None else f"trace_id={trace}"
    # Lifecycle records carry the attempted job ID; application records do not.
    job = f" job={sql(f'SELECT id FROM fw_jobs WHERE op_key={chr(39)}{key}{chr(39)}')}"
    expected = [f"LOG source=queue event=started{job}{suffix}",
                f"LOG source=queue event=application level=info marker=checkpoint{suffix}",
                marker, f"LOG source=queue event={outcome}{job}{suffix}"]
    actual = run(attempt).splitlines()
    assert actual == expected, (attempt, actual, expected)


observed("cancel", first, "cancelled", operation)
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE op_key='{operation}'") == "0|1"
sql(f"UPDATE fw_jobs SET floor_ms=0,next_ms=1000 WHERE id={first_job}")
observed("retry", first, "retry_requested", operation)
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE op_key='{operation}'") == "0|2"
observed("done", None, "returned", "12000000000000000000000000000005")
sql(f"UPDATE fw_jobs SET floor_ms=0,next_ms=5000 WHERE id={first_job}")
observed("done", first, "returned", operation)
assert sql(f"SELECT state,attempt,payload FROM fw_jobs WHERE op_key='{operation}'") == "2|3|"
assert sql("SELECT count(*) FROM trace_fixture_intents WHERE receipt") == "2"
observed("fail", second, "failed", failed_key)
assert sql(f"SELECT state,attempt FROM fw_jobs WHERE op_key='{failed_key}'") == "1|1"
assert run("done") == "EMPTY"
sql("DELETE FROM fw_jobs", "framework_maintenance")
assert sql("SELECT count(*) FROM fw_job_trace_v1") == "0"
print("Fresh HTTP correlation survived durable dispatch and retry with isolated PostgreSQL roles.")
