"""Run the composed cache routes and queue bindings as separate real processes."""
from contextlib import closing
import http.client
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
from urllib.parse import urlencode

consumer, demo, grants = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(statement, role="migrator"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-U", "framework_" + role, "-h", socket, "-d", "framework_test"],
                          input=statement, text=True, capture_output=True, check=True, timeout=10).stdout.strip()


def env(role):
    return dict(os.environ, FRAMEWORK_TEST_STORAGE_ROOT=str(local), FRAMEWORK_TEST_STORAGE_HANDLER_URI="postgresql:///?" +
                urlencode(dict(dbname="framework_test", user="framework_" + role, host=socket)))


def run(command, role):
    return subprocess.check_output([consumer, command], env=env(role), text=True, timeout=15).strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("worker", "maintenance", "producer"):
    sql(f"CREATE ROLE framework_{role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_{role}",
        "admin")
sql(Path(grants).read_text())
local_root = tempfile.TemporaryDirectory(prefix="handler-storage-", dir="/tmp")
local = Path(local_root.name).resolve()
for scope in ("first", "second", "queue"):
    (local / scope).mkdir(mode=0o700)

with subprocess.Popen([consumer, "serve"], env=env("app"), text=True,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as listener:
    try:
        assert select.select([listener.stdout], [], [], 10)[0]
        port = int(listener.stdout.readline().strip())

        def request(path):
            with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=5)) as connection:
                connection.request("GET", path)
                response = connection.getresponse()
                return response.status, response.read().decode()

        assert request("/first") == (200, "1")
        assert request("/check") == (200, "closed")
        assert request("/second") == (200, "1")
        assert request("/first") == (200, "2")
        assert request("/refused") == (503, "Service unavailable")
        assert request("/failure") == (500, "Internal server error")
        assert request("/check") == (200, "closed")
        assert request("/timeout")[0] == 408
        assert request("/check") == (200, "closed")
        _, errors = listener.communicate("stop\n", timeout=8)
        assert listener.returncode == 0, errors
    finally:
        if listener.poll() is None:
            listener.kill()
            listener.wait(timeout=5)

assert run("submit", "producer") == ""
assert run("work", "worker") == "Queue storage caller revoked on retry, failure, cancellation and success"
assert {name: sorted(p.read_text() for p in (local / name).iterdir())
        for name in ("first", "second", "queue")} == {
            "first": ["1", "2"], "second": ["1"], "queue": ["1", "2", "3", "4"],
        }
assert sql("SELECT job_name,state,attempt FROM fw_jobs ORDER BY job_name") == (
    "fixture.storage.cancellation|0|1\nfixture.storage.failure|1|1\n"
    "fixture.storage.refusal|3|1\nfixture.storage.sequence|2|2"
)
print("Scoped HTTP and queue storage injection verified through real handler lifetimes and filesystem")
