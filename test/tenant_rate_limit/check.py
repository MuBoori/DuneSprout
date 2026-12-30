"""Exercise two verified tenant authorities sharing one real quota store."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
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
import test_account_catalog as catalog
import test_account_wire as wire
from discovery_schema import DiscoverySchema

setup, fixture, grants, schema = map(str, sys.argv[1:])
catalog.require_owned_environment()
catalog.SETUP = setup
primary, second = "framework_test", "second_tenant_authority"
limiter = "framework_tenant_limiter"
data, issuer = "framework_tenant_shared", "framework_tenant_issuer"
secrets_by_role = {role: secrets.token_hex(24) for role in (data, issuer)}
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
window = 12


def uri(database, role, *, host=socket):
    fields = dict(host=str(host), dbname=database, user=role)
    if role in secrets_by_role:
        fields["password"] = secrets_by_role[role]
    return "postgresql:///?" + urlencode(fields)


@contextmanager
def role_environment(database):
    roles = {"ADMIN":"framework_admin", "MIGRATION":"framework_migrator",
             "ACCOUNT":"framework_account", "SETUP":"framework_account_setup"}
    previous = {name: os.environ["FRAMEWORK_TEST_" + name + "_URI"] for name in roles}
    try:
        for name,role in roles.items():
            os.environ["FRAMEWORK_TEST_" + name + "_URI"] = uri(database,role)
        yield
    finally:
        for name,value in previous.items():
            os.environ["FRAMEWORK_TEST_" + name + "_URI"] = value


def sql(database, role, statement):
    with role_environment(database):
        return catalog.psql(role, statement)


def configure_authority(database, people):
    env = wire.environment("test", FRAMEWORK_TEST_MIGRATION_URI=uri(database,"framework_migrator"))
    subprocess.run([fixture, "migrate-colocated" if database == primary else "migrate"],
                   env=env, check=True, capture_output=True, timeout=30)
    proof_grants = subprocess.check_output([fixture, "grants"], env=env, text=True, timeout=8)
    with role_environment(database):
        catalog.psql("MIGRATION", proof_grants)
        catalog.install_accounts()
        for email,password in people:
            assert catalog.setup(email,password.encode())[0] == 0
        catalog.psql("ADMIN", """INSERT INTO fw_tenants DEFAULT VALUES;
          INSERT INTO fw_tenants DEFAULT VALUES;
          INSERT INTO fw_shared.members VALUES (1,1,false),(1,2,false);
        """)
        if len(people) == 2:
            catalog.psql("ADMIN", "INSERT INTO fw_shared.members VALUES (2,1,false)")
        deployment = catalog.psql("ADMIN", "SELECT instance::text FROM fw_shared.deployment")
        catalog.psql("ADMIN", f"""INSERT INTO demo_shared_tenant_notes(tenant_id,body)
          VALUES (1,'{database}-first-tenant'),(2,'{database}-second-tenant')""")
    return deployment, wire.environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL=uri(database, "framework_account"),
        FRAMEWORK_TENANT_DATA_URL=uri(database,data), FRAMEWORK_TENANT_ISSUER_URL=uri(database,issuer),
        FRAMEWORK_TENANT_LIMIT_DATABASE_URL=uri(primary,limiter))


def login(port, person):
    email,password = person
    pair = wire.pair_redirect(wire.request(port,"GET","/login"), "/login")
    assert wire.request(port,"GET","/login",pair=pair)[0] == 200
    return wire.pair_redirect(wire.request(port,"POST","/login",pair=pair,
        form={"email":email,"password":password,"_token":pair["csrf"]}), "/account")


def get(port, pair, target="1", *, claimed="2"):
    headers = {"Connection":"close", "X-Tenant-Id":claimed, "X-Forwarded-Tenant":claimed}
    if pair:
        headers["Cookie"] = "; ".join(f"fw-dev-{name}={value}" for name,value in pair.items())
    with closing(HTTPConnection("127.0.0.1", port, timeout=8)) as client:
        client.request("GET", "/account/tenant-notes/" + target, headers=headers)
        response = client.getresponse()
        return response.status, response.headers, response.read(16384)


def assert_private(result, database, tenant):
    code,headers,body = result
    assert code == 200 and headers.get_all("Cache-Control") == ["no-store"], (code,headers.get_all("Cache-Control"))
    wanted = f"{database}-{tenant}-tenant".encode()
    assert wanted in body
    other = "second" if tenant == "first" else "first"
    other_db = second if database == primary else primary
    assert f"{database}-{other}-tenant".encode() not in body
    assert f"{other_db}-{tenant}-tenant".encode() not in body


def clock_ms():
    return int(sql(primary,"ADMIN","SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint"))


def await_until(check, seconds=5):
    until = time.monotonic() + seconds
    while not check():
        assert time.monotonic() < until, "owned tenant quota barrier expired"
        time.sleep(.025)


def rows():
    return sql(primary,"ADMIN","SELECT tenant_key,attempts FROM fw_tenant_limit_buckets ORDER BY tenant_key").splitlines()


def limited(result, expiry, before, after):
    code,headers,body = result
    assert code == 429 and body == b"Too many requests"
    assert headers.get_all("Cache-Control") == ["no-store"] and not headers.get_all("Set-Cookie")
    [value] = headers.get_all("Retry-After")
    delay = int(value)
    assert 1 <= delay <= window
    assert (expiry-after+999)//1000 <= delay <= (expiry-before+999)//1000


def assert_unavailable(result):
    code,headers,body = result
    assert code == 503 and body == b"Service unavailable"
    assert headers.get_all("Cache-Control") == ["no-store"]
    assert headers.get_all("Retry-After") is None and headers.get_all("Set-Cookie") is None


def compete(lhs,rhs):
    args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as gate:
        try:
            gate.stdin.write("BEGIN; SELECT 1 FROM fw_tenant_limit_gate FOR UPDATE;\n")
            gate.stdin.flush()
            assert select.select([gate.stdout], [], [], 5)[0] and gate.stdout.readline().strip() == "1"
            with ThreadPoolExecutor(max_workers=2) as workers:
                pending = [workers.submit(get,*endpoint) for endpoint in (lhs,rhs)]
                try:
                    await_until(lambda: int(sql(primary,"ADMIN",f"""SELECT count(*) FROM pg_stat_activity
                        WHERE usename='{limiter}' AND wait_event_type='Lock'""")) == 2, seconds=2)
                finally:
                    gate.stdin.write("COMMIT;\n")
                    gate.stdin.flush()
                return [result.result(timeout=8) for result in pending]
        finally:
            if gate.poll() is None:
                gate.terminate()
                gate.wait(timeout=5)


catalog.psql("ADMIN", f"CREATE DATABASE {second} OWNER framework_migrator")
for role,password in secrets_by_role.items():
    catalog.psql("ADMIN", f"SET password_encryption='scram-sha-256'; CREATE ROLE {role} LOGIN PASSWORD '{password}'")
catalog.psql("ADMIN", f"CREATE ROLE {limiter} LOGIN; GRANT CONNECT ON DATABASE {primary} TO {limiter}")
catalog.psql("ADMIN", f"""REVOKE ALL ON DATABASE {second} FROM PUBLIC;
  GRANT CONNECT ON DATABASE {second} TO framework_migrator,framework_account,framework_account_setup,{data},{issuer}""")
catalog.psql("ADMIN", f"GRANT CONNECT ON DATABASE {primary} TO {data},{issuer}")
hba = socket.parent / "data/pg_hba.conf"
hba.write_text(f"local all {data},{issuer} scram-sha-256\n" + hba.read_text())
assert catalog.psql("ADMIN", "SELECT pg_reload_conf()") == "t"
role_test = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-h", str(socket), "-p", "5432",
             "-d", primary, "-U", issuer, "-c", "SELECT 1"]
await_until(lambda: subprocess.run(role_test, env=dict(os.environ, PGPASSWORD=secrets_by_role[data]),
            capture_output=True, timeout=4).returncode != 0)

alice = "rate-tenant-a@example.test", secrets.token_urlsafe(32)
colleague = "rate-tenant-b@example.test", secrets.token_urlsafe(32)
foreign = "rate-tenant-c@example.test", secrets.token_urlsafe(32)
uuid_a, env_a = configure_authority(primary, [alice,colleague])
uuid_b, env_b = configure_authority(second, [foreign])
assert uuid_a != uuid_b
catalog.psql("MIGRATION", Path(grants).read_text())
assert catalog.psql("ADMIN", f"""SELECT NOT has_any_column_privilege('{limiter}','demo_shared_tenant_notes','SELECT')
  AND NOT has_schema_privilege('{limiter}','fw_shared','USAGE')
  AND NOT has_table_privilege('{data}','fw_tenant_limit_buckets','SELECT')
  AND NOT has_any_column_privilege('{data}','demo_shared_tenant_notes','INSERT,UPDATE')
  AND NOT has_table_privilege('{data}','demo_shared_tenant_notes','DELETE')
  AND NOT has_table_privilege('{issuer}','fw_tenant_limit_buckets','UPDATE')
  AND NOT has_column_privilege('{limiter}','fw_tenant_limit_buckets','tenant_key','UPDATE')
  AND current_setting('fsync')='on'""") == "t"

document = json.loads(subprocess.check_output([fixture,"routes","--limited"],
    env=wire.environment("test"), timeout=8))
contract = DiscoverySchema(json.loads(Path(schema).read_text()))
assert contract.accepts(document)
item, = [r for r in document["data"]["routes"] if "rate_limit" in r]
assert item["path"] == "/account/tenant-notes/{tenant}"
assert item["access"] == {"kind":"protected","policy":"accounts.tenant_member"}
assert item["rate_limit"]["key"] == "verified_tenant"
assert "deployment" not in json.dumps(item)

with wire.server(env=env_a, exe=fixture) as unthrottled:
    a = login(unthrottled,alice)
    for _ in range(2):
        assert_private(get(unthrottled,a),primary,"first")
    assert rows() == []

with wire.server("--limited",env=env_a,exe=fixture) as first, wire.server("--limited",env=env_a,exe=fixture) as replica, \
     wire.server("--limited",env=env_b,exe=fixture) as outsider:
    b = login(replica,colleague)
    c = login(outsider,foreign)
    assert get(first,None)[0] == 403
    assert get(first,a,"01")[0] == 404
    assert get(replica,b,target="2",claimed="1")[0] == 403
    assert get(first,dict(a,csrf=secrets.token_urlsafe(32)))[0] == 403
    assert rows() == []
    left = window * 1000 - clock_ms() % (window*1000)
    if left < 8000:
        time.sleep((left + 50) / 1000)

    found_a, found_b = compete((first,a), (outsider,c))
    assert_private(found_a,primary,"first")
    assert_private(found_b,second,"first")
    first_buckets = sorted([f"{uuid_a}:1|1", f"{uuid_b}:1|1"])
    assert rows() == first_buckets
    expiry = int(catalog.psql("ADMIN", f"SELECT expires_ms FROM fw_tenant_limit_buckets WHERE tenant_key='{uuid_a}:1'"))
    catalog.psql("MIGRATION", f"REVOKE SELECT (body) ON demo_shared_tenant_notes FROM {data}")
    try:
        before = clock_ms()
        denial = get(replica,b)
        limited(denial,expiry,before,clock_ms())
        assert rows() == first_buckets
    finally:
        catalog.psql("MIGRATION", f"GRANT SELECT (body) ON demo_shared_tenant_notes TO {data}")
    assert_private(get(replica,a,"2",claimed="1"),primary,"second")

    seen = rows()
    catalog.psql("MIGRATION", f"REVOKE SELECT ON fw_tenant_limit_policies FROM {limiter}")
    try:
        assert_unavailable(get(outsider,c))
        assert rows() == seen
    finally:
        catalog.psql("MIGRATION", Path(grants).read_text())

    catalog.psql("MIGRATION", "DELETE FROM fw_shared.members WHERE account_id=2 AND tenant_id=1")
    assert get(replica,b)[0] == 403 and rows() == seen
    await_until(lambda: clock_ms() >= expiry, seconds=window + 2)
    assert_private(get(first,a),primary,"first")
    assert rows() == [f"{uuid_a}:1|1"]

    proxy = socket.parent / "ack"
    proxied = dict(env_a, FRAMEWORK_TENANT_LIMIT_DATABASE_URL=uri(primary,limiter,host=proxy))
    with owned_gate() as gate, wire.server("--limited",env=proxied,exe=fixture) as interrupted:
        gate.armed.set()
        with ThreadPoolExecutor(max_workers=1) as clients:
            observed = clients.submit(get,interrupted,a,"2")
            try:
                assert gate.confirmed.wait(5), "missing confirmed tenant quota commit"
                assert rows() == [f"{uuid_a}:1|1",f"{uuid_a}:2|1"]
            finally:
                gate.release.set()
            assert_unavailable(observed.result(timeout=8))
        assert gate.selected == 1 and not gate.errors
        expiry_two = int(catalog.psql("ADMIN", f"SELECT expires_ms FROM fw_tenant_limit_buckets WHERE tenant_key='{uuid_a}:2'"))
        before = clock_ms()
        denial = get(replica,a,"2")
        limited(denial,expiry_two,before,clock_ms())

print("Independent verified tenants used a shared PostgreSQL quota store with isolated deployment keys.")
