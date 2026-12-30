"""Exercise one immutable catalog across overlapping wire requests and durable jobs."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import os
from pathlib import Path
import selectors
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

catalog.require_owned_environment()
fixture, grants = map(lambda value: Path(value).resolve(), sys.argv[1:3])


def environment(role):
    uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                            dbname="framework_test", user=role))
    return dict(os.environ, FRAMEWORK_TEST_LOCALIZATION_URI=uri)


def stage(action, role):
    result = subprocess.run([fixture, action], env=environment(role),
                            capture_output=True, timeout=20)
    assert (result.returncode, len(result.stdout), len(result.stderr)) == (0, 0, 0), action


def request(port, path):
    conn = HTTPConnection("127.0.0.1", port, timeout=12)
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        return response.status, response.read().decode("utf-8")
    finally:
        conn.close()


def read_lines(stream, count, stage_name):
    deadline = time.monotonic() + 15
    received = bytearray()
    with selectors.DefaultSelector() as ready:
        ready.register(stream, selectors.EVENT_READ)
        while received.count(b"\n") < count:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and ready.select(timeout=remaining), stage_name
            chunk = os.read(stream.fileno(), 256)
            assert chunk and len(received) + len(chunk) <= 1024, stage_name
            received.extend(chunk)
    lines = received.decode("utf-8").splitlines()
    assert len(lines) == count, stage_name
    return lines


for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
stage("migrate", "framework_producer")
catalog.psql("MIGRATION", grants.read_text())
stage("submit", "framework_producer")

with subprocess.Popen([fixture, "serve"], env=environment("framework_worker"),
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as server:
    try:
        ready = read_lines(server.stdout, 1, "no listener readiness")[0].split()
        assert ready[:1] == ["READY"] and len(ready) == 2 and ready[1].isdigit(), "listener exited"
        port = int(ready[1])
        with ThreadPoolExecutor(max_workers=2) as requests:
            french = requests.submit(request, port, "/fr")
            fallback = requests.submit(request, port, "/fallback")
            for pending, expected in [(french, "fr:Bonjour"), (fallback, "en:Hello")]:
                status, body = pending.result(timeout=15)
                assert status == 200 and f"<p>{expected} &lt;request&gt;</p>" in body
                assert "<request>" not in body
        outputs = read_lines(server.stdout, 3, "incomplete worker settlements")
        assert outputs[2] == "SETTLED"
        assert sorted(outputs[:2]) == ["JOB ar-eg ar:مرحبًا <job>", "JOB de-at en:Hello <job>"]
        durable = catalog.psql("MIGRATION", """
          SELECT i.mode, j.state=2 AND NOT j.active, count(r.id)
          FROM demo_work_items i JOIN fw_jobs j ON j.id=i.original_job_id
          LEFT JOIN demo_work_receipts r ON r.work_item_id=i.id
          GROUP BY i.mode,j.state,j.active ORDER BY i.mode
        """)
        assert durable.splitlines() == ["ar-eg|t|1", "de-at|t|1"]
    finally:
        server.terminate()
        try:
            server.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.communicate(timeout=5)

print("Two HTTP requests and two durable queue handlers shared a catalog with explicit locale isolation.")
