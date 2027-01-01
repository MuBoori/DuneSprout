"""Two independent installed or in-tree listeners share account-scoped admission."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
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

demo, setup, fixture, bytecode_fixture, owner_grants, limiter_grants, schema = sys.argv[1:]
path = "/account/notes"
window = 15


def admin(query):
    return catalog.psql("ADMIN", query)


def uri(user, socket=None, *, database="framework_test"):
    return "postgresql:///?" + urlencode({"host": str(socket or os.environ["FRAMEWORK_TEST_SOCKET"]),
                                          "dbname": database, "user": user})


def sql_at(user, database, query):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        uri(user, database=database)], input=query, text=True, capture_output=True,
        check=True, timeout=10).stdout.strip()


def login(port, email, password):
    pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    assert wire.request(port, "GET", "/login", pair=pair)[0] == 200
    return wire.pair_redirect(wire.request(port, "POST", "/login", pair=pair, form={
        "email": email, "password": password, "_token": pair["csrf"]}), "/account")


def get(port, pair=None, *, claimed=None):
    headers = {"Connection": "close"}
    if pair:
        headers["Cookie"] = "; ".join(f"fw-dev-{key}={value}" for key, value in pair.items())
    if claimed is not None:
        headers["X-Account-Id"] = claimed
        headers["X-Forwarded-User"] = claimed
    with closing(HTTPConnection("127.0.0.1", port, timeout=8)) as request:
        request.request("GET", path, headers=headers)
        result = request.getresponse()
        return result.status, result.headers, result.read(16384)


def precise(status, response, *, retry=None):
    code, headers, body = response
    assert code == status and headers.get_all("Cache-Control") == ["no-store"]
    assert body == (b"Too many requests" if status == 429 else b"Service unavailable")
    assert not headers.get_all("Set-Cookie")
    values = headers.get_all("Retry-After")
    if retry is None:
        assert values is None
    else:
        assert len(values) == 1 and values[0].isascii() and values[0].isdecimal()
        observed = int(values[0])
        assert 1 <= observed <= window
        assert retry[0] <= observed <= retry[1], (observed, retry)


def clock_ms():
    return int(admin("SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint"))


def await_until(predicate, seconds=6):
    end = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < end, "owned fixture did not reach its barrier"
        time.sleep(.025)


def fresh_window():
    left = window * 1000 - clock_ms() % (window * 1000)
    if left < 9500:
        time.sleep((left + 50) / 1000)


def bucket_rows(database="framework_test"):
    return sql_at("framework_admin", database,
                  "SELECT account_id, attempts FROM fw_account_limit_buckets ORDER BY account_id")


def different_account_authority(env, first_pair, alice_id, log_path):
    database = "account_quota_other"
    sql_at("framework_admin", "postgres", "CREATE DATABASE account_quota_other OWNER framework_migrator")
    sql_at("framework_admin", database, """
        REVOKE ALL ON DATABASE account_quota_other FROM PUBLIC;
        GRANT CONNECT ON DATABASE account_quota_other
          TO framework_account, framework_account_setup, framework_owner_notes, framework_account_limiter;
        REVOKE ALL ON SCHEMA public FROM PUBLIC;
        ALTER SCHEMA public OWNER TO framework_migrator;
        GRANT USAGE ON SCHEMA public TO framework_account, framework_account_setup;
    """)
    subprocess.run([fixture, "migrate"], env=env | {
        "FRAMEWORK_TEST_MIGRATION_URI": uri("framework_migrator", database=database)},
        check=True, capture_output=True, timeout=25)
    sql_at("framework_migrator", database, catalog.account_grants())
    sql_at("framework_migrator", database, Path(owner_grants).read_text())
    sql_at("framework_migrator", database, Path(limiter_grants).read_text())
    sql_at("framework_migrator", database, f"ALTER SEQUENCE fw_accounts_id_seq RESTART WITH {alice_id}")
    email, password = "rate-other-authority@example.test", secrets.token_urlsafe(32)
    subprocess.run([setup, email], env=env | {"FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL":
        uri("framework_account_setup", database=database)}, input=password.encode(),
        check=True, capture_output=True, timeout=15)
    assert sql_at("framework_admin", database, "SELECT id FROM fw_accounts") == alice_id
    sql_at("framework_migrator", database, f"""
        INSERT INTO fw_owner_notes(owner_id,revision,body) VALUES ({alice_id},1,'other-authority-note')
    """)
    limiter_uri = uri("framework_account_limiter", database=database)
    other_env = dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account", database=database),
                     FRAMEWORK_TEST_OWNER_NOTES_URI=uri("framework_owner_notes", database=database),
                     FRAMEWORK_ACCOUNT_LIMIT_DATABASE_URL=limiter_uri)
    wrong_env = dict(env, FRAMEWORK_ACCOUNT_LIMIT_DATABASE_URL=limiter_uri)
    with wire.server("--limited", env=other_env, exe=fixture) as other, \
            wire.server("--limited", env=wrong_env, exe=fixture) as wrong:
        pair = login(other, email, password)
        fresh_window()
        response = get(other, pair)
        assert response[0] == 200 and b"other-authority-note" in response[2]
        before = bucket_rows(database)
        assert before == f"{alice_id}|1" and bucket_rows() == ""
        log_offset = log_path.stat().st_size
        result = get(wrong, first_pair)
        observations = result[0], bucket_rows(), bucket_rows(database), notes_read_since(log_path, log_offset)
        assert observations == (503, "", before, False), observations
        precise(503, result)


def notes_read_since(log_path, offset):
    with log_path.open("rb") as log:
        log.seek(offset)
        return b'FROM "public"."fw_owner_notes"' in log.read()


def competing(ports, pair, claimed):
    args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as gate:
        try:
            gate.stdin.write("BEGIN; SELECT 1 FROM fw_account_limit_gate FOR UPDATE;\n")
            gate.stdin.flush()
            assert select.select([gate.stdout], [], [], 5)[0] and gate.stdout.readline().strip() == "1"
            with ThreadPoolExecutor(max_workers=4) as clients:
                pending = [clients.submit(get, ports[i % 2], pair, claimed=claimed) for i in range(4)]
                try:
                    await_until(lambda: int(admin("""SELECT count(*) FROM pg_stat_activity
                        WHERE usename='framework_account_limiter' AND wait_event_type='Lock'""")) >= 2,
                                seconds=2)
                finally:
                    gate.stdin.write("COMMIT;\n")
                    gate.stdin.flush()
                return [request.result(timeout=8) for request in pending]
        finally:
            if gate.poll() is None:
                gate.terminate()
                gate.wait(timeout=5)


env, alice, password = wire.owned_setup(demo, setup, "rate-first@example.test")
bob, bob_password = "rate-second@example.test", secrets.token_urlsafe(32)
# Exercise the native bigint key beyond a peer key's 32-bit range.
admin("ALTER SEQUENCE fw_accounts_id_seq RESTART WITH 4294967301")
assert catalog.setup(bob, bob_password.encode())[0] == 0
charlie, charlie_password = "rate-third@example.test", secrets.token_urlsafe(32)
assert catalog.setup(charlie, charlie_password.encode())[0] == 0
subprocess.run([fixture, "migrate"], env=env | {
    "FRAMEWORK_TEST_MIGRATION_URI": os.environ["FRAMEWORK_TEST_MIGRATION_URI"]},
    check=True, capture_output=True, timeout=25)
admin("""CREATE ROLE framework_owner_notes LOGIN; CREATE ROLE framework_account_limiter LOGIN;
         GRANT CONNECT ON DATABASE framework_test TO framework_owner_notes, framework_account_limiter""")
catalog.psql("MIGRATION", Path(owner_grants).read_text())
catalog.psql("MIGRATION", Path(limiter_grants).read_text())
roles = ("framework_account_limiter", "framework_account")
assert admin(f"""SELECT NOT has_column_privilege('{roles[0]}','fw_accounts','verifier','SELECT')
   AND NOT has_any_column_privilege('{roles[0]}','fw_owner_notes','SELECT,INSERT,UPDATE')
   AND NOT has_table_privilege('{roles[0]}','fw_owner_notes','DELETE')
   AND NOT has_any_column_privilege('{roles[0]}','fw_sessions','SELECT,INSERT,UPDATE')
   AND NOT has_table_privilege('{roles[1]}','fw_account_limit_buckets','SELECT')
   AND NOT has_column_privilege('{roles[0]}','fw_account_limit_buckets','account_id','UPDATE')
   AND NOT has_column_privilege('{roles[0]}','fw_account_limit_policies','quota','UPDATE')
   AND current_setting('fsync')='on'""") == "t"
alice_id,bob_id,charlie_id = admin("SELECT id FROM fw_accounts ORDER BY id").splitlines()
assert bob_id == "4294967301"
catalog.psql("MIGRATION", f"""INSERT INTO fw_owner_notes(owner_id,revision,body) VALUES
   ({alice_id},1,'first-private-note'),({bob_id},1,'second-private-note')""")
env |= {"FRAMEWORK_TEST_OWNER_NOTES_URI": uri("framework_owner_notes"),
        "FRAMEWORK_ACCOUNT_LIMIT_DATABASE_URL": uri("framework_account_limiter")}

manifest = json.loads(subprocess.check_output([fixture, "routes", "--limited"],
    env=wire.environment("test"), timeout=8))
contract = DiscoverySchema(json.loads(Path(schema).read_text()))
assert contract.accepts(manifest)
assert manifest["data"]["manifest_version"] == 14
routes = manifest["data"]["routes"]
limited, = [route for route in routes if "rate_limit" in route]
assert (limited["method"], limited["path"], limited["access"], limited["csrf"]) == (
    "GET", path, {"kind":"protected","policy":"accounts.authenticated"}, "safe_method")
assert limited["rate_limit"] == {"backend":"postgresql", "key":"verified_account",
    "policy":"account.notes.read", "window_seconds":window, "limit":2, "on_exhausted":429, "on_unavailable":503}
limited["rate_limit"]["key"] = "direct_ipv4"
assert not contract.accepts(manifest)
baseline = json.loads(subprocess.check_output([fixture, "routes"], env=wire.environment("test"), timeout=8))
assert all("rate_limit" not in route for route in baseline["data"]["routes"])

admin("""ALTER ROLE framework_owner_notes IN DATABASE framework_test SET log_parameter_max_length=0;
         ALTER ROLE framework_owner_notes IN DATABASE framework_test SET log_statement='all'""")
log_path = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
with wire.server(env=env, exe=fixture) as plain:
    a = login(plain, alice, password)
    log_offset = log_path.stat().st_size
    for _ in range(3):
        assert get(plain, a)[0] == 200
    assert notes_read_since(log_path, log_offset), "positive control did not observe the real protected notes SELECT"
    assert bucket_rows() == ""

different_account_authority(env, a, alice_id, log_path)
admin("""ALTER ROLE framework_owner_notes IN DATABASE framework_test RESET log_statement;
         ALTER ROLE framework_owner_notes IN DATABASE framework_test RESET log_parameter_max_length""")

with wire.server("--limited", env=env, exe=fixture) as first, ExitStack() as bytecode:
    second = bytecode.enter_context(wire.server("--limited", env=env, exe=bytecode_fixture))
    b = login(second, bob, bob_password)
    c = login(first, charlie, charlie_password)
    forged = dict(a, csrf=secrets.token_urlsafe(32))
    assert get(first, claimed=bob_id)[0] == 403 and get(first, forged, claimed=bob_id)[0] == 403
    assert bucket_rows() == ""
    fresh_window()
    before = clock_ms()
    results = competing((first, second), a, bob_id)
    after = clock_ms()
    admitted = [body for code,_,body in results if code == 200]
    blocked = [result for result in results if result[0] == 429]
    assert len(admitted) == len(blocked) == 2
    assert all(b"first-private-note" in body and b"second-private-note" not in body for body in admitted)
    expiry = int(admin(f"SELECT expires_ms FROM fw_account_limit_buckets WHERE account_id={alice_id}"))
    for result in blocked:
        precise(429, result, retry=((expiry-after+999)//1000, (expiry-before+999)//1000))
    assert bucket_rows() == f"{alice_id}|2"

    bob_read = get(second, b, claimed=alice_id)
    assert bob_read[0] == 200 and b"second-private-note" in bob_read[2] and b"first-private-note" not in bob_read[2]
    assert bucket_rows() == f"{alice_id}|2\n{bob_id}|1"
    precise(503, get(first, c, claimed=alice_id))
    assert bucket_rows() == f"{alice_id}|2\n{bob_id}|1"
    # An exhausted request must refuse before trying the protected notes read.
    catalog.psql("MIGRATION", "REVOKE SELECT (id,owner_id,revision,body) ON fw_owner_notes FROM framework_owner_notes")
    try:
        precise(429, get(second, a, claimed=bob_id), retry=(1,window))
    finally:
        catalog.psql("MIGRATION", Path(owner_grants).read_text())

    catalog.psql("MIGRATION", "REVOKE SELECT ON fw_account_limit_policies FROM framework_account_limiter")
    try:
        precise(503, get(second, b, claimed=alice_id))
        assert bucket_rows() == f"{alice_id}|2\n{bob_id}|1"
        assert wire.request(first, "GET", "/account", pair=a)[0] == 200
    finally:
        catalog.psql("MIGRATION", Path(limiter_grants).read_text())

    await_until(lambda: clock_ms() >= expiry, seconds=window + 2)
    assert get(second, a, claimed=bob_id)[0] == 200
    assert bucket_rows() == f"{alice_id}|1"
    assert get(first, c)[0] == 200
    assert bucket_rows() == f"{alice_id}|1\n{charlie_id}|1"

    # The race and expiry checks have finished. Keep the original native
    # observer alive, but reap the idle bytecode listener before starting
    # the listener that loses its commit confirmation.
    bytecode.close()
    proxy = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
    # The first COMMIT confirms the verified account grant. Withhold the second
    # confirmation only after PostgreSQL has committed the quota.
    ack_env = dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account", proxy),
                   FRAMEWORK_TEST_OWNER_NOTES_URI=uri("framework_owner_notes", proxy),
                   FRAMEWORK_ACCOUNT_LIMIT_DATABASE_URL=uri("framework_account_limiter", proxy))
    with owned_gate(connections=2, commit_number=2) as gate, \
            wire.server("--limited", env=ack_env, exe=fixture) as interrupted:
        gate.armed.set()
        with ThreadPoolExecutor(max_workers=1) as clients:
            pending = clients.submit(get, interrupted, a)
            try:
                assert gate.confirmed.wait(5), "no confirmed PostgreSQL charge"
                assert bucket_rows() == f"{alice_id}|2\n{charlie_id}|1"
            finally:
                gate.release.set()
            precise(503, pending.result(timeout=8))
        assert gate.selected == 1 and not gate.errors
        precise(429, get(first, a), retry=(1,window))
print("Verified-account notes quotas isolated independent listeners and databases, including aggregate capacity and uncertain commit.")
