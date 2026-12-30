"""Owned two-listener quota, capacity and failure proof for the public limiter."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog
import test_account_wire as wire

example, grants, routes_schema, inspect_schema = (Path(arg).resolve() for arg in sys.argv[1:])
catalog.require_owned_environment()


def cli(*args, schema=None):
    env = wire.environment(None) if schema is not None else None
    run = subprocess.run([example, *args, "--json"], env=env, capture_output=True, text=True, timeout=12)
    assert run.returncode == 0 and not run.stderr, "limiter example command failed"
    report = json.loads(run.stdout)
    assert report["schema_version"] == 1 and report["ok"]
    if schema is not None:
        assert DiscoverySchema(json.loads(schema.read_text())).accepts(report), "compiled declaration differs from schema"
    return report["data"]


def admin(sql, *, error=None):
    return catalog.psql("ADMIN", sql, error=error)


def request(port, target, claimed="203.0.113.1"):
    c = HTTPConnection("127.0.0.1", port, timeout=8)
    try:
        c.request("GET", target, headers={"Forwarded": f"for={claimed}",
                                         "X-Forwarded-For": claimed, "X-Real-IP": claimed})
        reply = c.getresponse()
        return reply.status, reply.headers, reply.read()
    finally:
        c.close()


def backend_waiters():
    return int(admin("""SELECT count(*) FROM pg_stat_activity
      WHERE usename='framework_public_limiter' AND wait_event_type='Lock'"""))


def until(check, seconds=5):
    deadline = time.monotonic() + seconds
    while not check():
        assert time.monotonic() < deadline, "owned limiter observation deadline"
        time.sleep(0.02)


def before_boundary():
    current = int(admin("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"))
    remaining = 5000 - current % 5000
    if remaining < 3800:
        time.sleep((remaining + 50) / 1000)


def concurrent_requests(ports):
    arguments = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                 "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-U", "framework_admin", "-d", "framework_test"]
    with subprocess.Popen(arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as lock:
        try:
            lock.stdin.write("BEGIN; SELECT 1 FROM fw_public_limit_gate FOR UPDATE;\n")
            lock.stdin.flush()
            assert select.select([lock.stdout], [], [], 5)[0] and lock.stdout.readline().strip() == "1"
            with ThreadPoolExecutor(max_workers=6) as clients:
                pending = [clients.submit(request, ports[i % 2], "/limited", f"203.0.113.{i+1}") for i in range(6)]
                try:
                    until(lambda: backend_waiters() >= 2)
                    assert admin("SELECT count(*) FROM fw_public_limit_buckets") == "0"
                finally:
                    lock.communicate("ROLLBACK;\n", timeout=5)
                return [call.result(timeout=8) for call in pending]
        finally:
            if lock.poll() is None:
                lock.terminate()
                lock.wait(timeout=4)


def denied(reply, status, body, retry=False):
    observed, headers, content = reply
    assert observed == status and content == body
    assert headers.get_all("Cache-Control") == ["no-store"] and not headers.get_all("Set-Cookie")
    values = headers.get_all("Retry-After", [])
    if retry:
        assert len(values) == 1 and values[0].isdecimal() and 1 <= int(values[0]) <= 5
    else:
        assert not values


routes = cli("routes", schema=routes_schema)
inspection = cli("inspect", schema=inspect_schema)
assert routes["manifest_version"] == 13 and inspection["manifest_version"] == 22
assert inspection["routes"] == routes["routes"]
assert {entry["name"]:entry["effect"] for entry in inspection["commands"]} == {
    "inspect":"offline_read", "migrate":"database_write", "routes":"offline_read", "serve":"listener",
}
entries = {entry["name"]: entry for entry in routes["routes"]}
expected = {"policy": "baseline", "backend": "postgresql", "key": "direct_ipv4",
            "window_seconds": 5, "limit": 3, "on_unavailable": 503, "on_exhausted": 429}
assert entries["limited"]["rate_limit"] == expected and "rate_limit" not in entries["health"]
assert admin("SELECT to_regclass('public.fw_public_limit_gate') IS NULL") == "t"
assert [step["version"] for step in cli("migrate")] == ["20261205040000"]
admin("""CREATE ROLE framework_public_limiter LOGIN;
  GRANT CONNECT ON DATABASE framework_test TO framework_public_limiter""")
catalog.psql("MIGRATION", grants.read_text())
assert admin("""SELECT NOT has_table_privilege('framework_public_limiter','fw_public_limit_policies','INSERT')
 AND NOT has_column_privilege('framework_public_limiter','fw_public_limit_buckets','slot','UPDATE')""") == "t"
admin("""INSERT INTO fw_public_limit_buckets(slot, policy, peer, attempts, expires_ms)
         VALUES (3,'baseline','7f000001',1,0)""", error="23514")

env = wire.environment("test", FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL="postgresql:///?"+urlencode(
    {"host": os.environ["FRAMEWORK_TEST_SOCKET"], "dbname": "framework_test", "user": "framework_public_limiter"}))
with wire.server(env=env, exe=example) as a, wire.server(env=env, exe=example) as b:
    before_boundary()
    results = concurrent_requests((a,b))
    assert sum(result[0] == 200 and result[2] == b"handler ran" for result in results) == 3
    blocked = [result for result in results if result[0] == 429]
    assert len(blocked) == 3
    for result in blocked:
        denied(result, 429, b"Too many requests", retry=True)
    assert admin("SELECT policy, peer, attempts FROM fw_public_limit_buckets") == "baseline|7f000001|3"
    assert request(b, "/independent")[2] == b"handler ran"
    denied(request(a, "/overflow"), 503, b"Service unavailable")
    assert admin("SELECT count(*) FROM fw_public_limit_buckets") == "2"

    expiry = int(admin("SELECT max(expires_ms) FROM fw_public_limit_buckets"))
    until(lambda: int(admin("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")) >= expiry, seconds=6)
    assert request(b, "/overflow")[2] == b"handler ran"
    assert admin("SELECT policy, attempts FROM fw_public_limit_buckets") == "overflow|1"

    catalog.psql("MIGRATION", "REVOKE SELECT ON fw_public_limit_policies FROM framework_public_limiter")
    try:
        denied(request(a, "/limited"), 503, b"Service unavailable")
        assert request(b, "/health")[2] == b"healthy"
        assert admin("SELECT policy, attempts FROM fw_public_limit_buckets") == "overflow|1"
    finally:
        catalog.psql("MIGRATION", "GRANT SELECT ON fw_public_limit_policies TO framework_public_limiter")
    assert request(a, "/limited")[2] == b"handler ran"

    admin("REVOKE CONNECT ON DATABASE framework_test FROM framework_public_limiter")
    try:
        admin("""SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                   WHERE usename='framework_public_limiter'""")
        until(lambda: admin("""SELECT count(*) FROM pg_stat_activity
                                WHERE usename='framework_public_limiter'""") == "0")
        denied(request(a, "/limited"), 503, b"Service unavailable")
        denied(request(b, "/limited"), 503, b"Service unavailable")
        assert request(a, "/health")[2] == b"healthy"
    finally:
        admin("GRANT CONNECT ON DATABASE framework_test TO framework_public_limiter")
    def recovered():
        result = request(b, "/limited")
        if result[0] == 200:
            assert result[2] == b"handler ran"
            return True
        denied(result, 503, b"Service unavailable")
        return False

    # Each checkout may first discover a different terminated idle backend.
    until(recovered)

    proxy = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
    proxied_uri = "postgresql:///?"+urlencode(
        {"host": str(proxy), "dbname": "framework_test", "user": "framework_public_limiter"})
    with owned_gate() as gate, wire.server(
            env=dict(env, FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL=proxied_uri), exe=example) as interrupted:
        before_boundary()
        active_count = int(admin("""SELECT COALESCE(sum(attempts),0) FROM fw_public_limit_buckets
             WHERE policy='baseline' AND expires_ms>floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"""))
        assert active_count <= 2
        gate.armed.set()
        with ThreadPoolExecutor(max_workers=1) as worker:
            received = worker.submit(request, interrupted, "/limited")
            try:
                assert gate.confirmed.wait(timeout=5), "missing independent admission acknowledgment"
                assert admin("SELECT attempts FROM fw_public_limit_buckets WHERE policy='baseline'") == str(active_count+1)
            finally:
                gate.release.set()
            denied(received.result(timeout=8), 503, b"Service unavailable")
        assert gate.selected == 1 and not gate.errors
print("Two listeners enforced one PostgreSQL quota, canonical peer, bounded storage and fail-closed admission.")
