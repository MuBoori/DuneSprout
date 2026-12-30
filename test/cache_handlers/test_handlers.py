"""Run the composed cache routes and queue bindings as separate real processes."""
from contextlib import closing
import http.client
import json
import os
from pathlib import Path
import select
import subprocess
import sys
from urllib.parse import urlencode

consumer, demo, grants = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(statement, role="migrator"):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           "-U", "framework_" + role, "-h", socket, "-d", "framework_test"],
                          input=statement, text=True, capture_output=True, check=True, timeout=10).stdout.strip()


def env(role):
    return dict(os.environ, FRAMEWORK_TEST_CACHE_HANDLER_URI="postgresql:///?" +
                urlencode(dict(dbname="framework_test", user="framework_" + role, host=socket)))


def run(command, role):
    return subprocess.check_output([consumer, command], env=env(role), text=True, timeout=15).strip()


assert json.loads(subprocess.check_output([demo, "migrate", "--json"]))["ok"]
for role in ("worker", "maintenance", "producer"):
    sql(f"CREATE ROLE framework_{role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_{role}",
        "admin")
sql(Path(grants).read_text())
sql(run("install", "migrator"))
sql("""
GRANT SELECT ON public.fw_cache_gate TO framework_app, framework_worker;
GRANT UPDATE (entries,bytes,owner_serial,floor_ms) ON public.fw_cache_gate TO framework_app, framework_worker;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.fw_cache_entries TO framework_app, framework_worker;
""")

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
assert run("work", "worker") == "Queue cache caller revoked on retry, failure, cancellation and success"
assert sql("SELECT address,payload FROM fw_cache_entries ORDER BY address") == (
    "http-first:i:visits|2\nhttp-second:i:visits|1\nqueue:i:visits|4"
)
assert sql("SELECT job_name,state,attempt FROM fw_jobs ORDER BY job_name") == (
    "fixture.cache.cancellation|0|1\nfixture.cache.failure|1|1\n"
    "fixture.cache.refusal|3|1\nfixture.cache.sequence|2|2"
)
print("Scoped HTTP and queue cache injection verified through real handler lifetimes and PostgreSQL")
