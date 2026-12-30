"""Monitoring on the owned PostgreSQL harness: lifecycle counters in a
loopback listener plus worker fixture, the framework_monitor login's column
grants and exact-privilege refusal, and ops:status exact counts.

Each case is reported, so a red run names every failing case. Sentinels are
generated per run and must never appear in any output.
"""
import json
import os
import re
import secrets
import select
import signal
import socket
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url_once"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
consumer, demo, audit_fixture = (str(Path(arg).resolve()) for arg in sys.argv[1:4])
queue_grants, trace_grants, monitor_grants, audit_grants = (Path(arg).read_text() for arg in sys.argv[4:8])
SCHEMA = DiscoverySchema(json.loads(Path(sys.argv[8]).read_text()))
grant_issuer = str(Path(sys.argv[9]).resolve())
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])

PAYLOAD_SENTINEL = "payloadsentinel" + secrets.token_hex(8)
KEY_SENTINEL = "keysentinel" + secrets.token_hex(10)  # 31 bytes: an operation key column value
TRACE_SENTINEL = "5e" + secrets.token_hex(15)
SENTINELS = (PAYLOAD_SENTINEL, KEY_SENTINEL, TRACE_SENTINEL, "monitoring-sentinel-5d1c")


def uri(user, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname=database, user=user))


BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
MONITOR = dict(BASE, FRAMEWORK_MONITOR_DATABASE_URL=uri("framework_monitor"))
# Counts, privileges and sentinels are checked in the test environment: in
# production ops:status is a granted, audited read (agent-dev-03 Decision 11),
# which the audit case below covers.
READER = dict(MONITOR, FRAMEWORK_ENV="test")


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


def sql(statement, role="MIGRATION", error=None):
    return catalog.psql(role, statement, error=error)


def run(*args, settings=None, executable=None):
    result = subprocess.run([executable or demo, *args], env=settings or MONITOR, cwd=str(root),
                            capture_output=True, timeout=60)
    for value in SENTINELS:
        assert value.encode() not in result.stdout + result.stderr, "sentinel in command output"
    return result


def status(settings=None, code=0):
    result = run("ops:status", "--json", settings=settings or READER)
    assert result.returncode == code, (result.returncode, result.stdout[-300:], result.stderr[-300:])
    assert result.stderr == b"", result.stderr
    reply = json.loads(result.stdout)
    assert SCHEMA.accepts(reply), reply
    return reply


def refused(settings=None, code=4):
    reply = status(settings, code=code)
    return reply["error"]["code"]


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(failure).__name__}: {str(failure)[:400]}", flush=True)
        return function
    return register


catalog.cli("migrate", executable=demo)
sql("""CREATE ROLE framework_worker LOGIN; CREATE ROLE framework_producer LOGIN;
    CREATE ROLE framework_maintenance LOGIN; CREATE ROLE framework_monitor LOGIN;
    CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_worker, framework_producer, framework_maintenance,
      framework_monitor, framework_audit_writer, framework_audit_reader""", role="ADMIN")
sql(queue_grants)
sql(subprocess.check_output([consumer, "trace-schema"], text=True))
sql(trace_grants)


def seed_job(name="monitoring.raise", state=0, active=True, attempt=0, next_ms="0", floor_ms="0", reason=0,
             key=None, payload="summary"):
    key = key or secrets.token_hex(16)
    return sql(f"""INSERT INTO fw_jobs(op_key, job_name, version, payload, active, state, attempt, next_ms,
                     floor_ms, reason, lock_slot)
                   VALUES ('{key}', '{name}', 1, '{payload}', {str(active).lower()}, {state}, {attempt},
                     {next_ms}, {floor_ms}, {reason}, 0) RETURNING id""").splitlines()[0]


def line(child, seconds=10):
    assert select.select([child.stdout], [], [], seconds)[0], "fixture output timed out"
    data = child.stdout.readline()
    assert data, "fixture stopped"
    for value in SENTINELS:
        assert value.encode() not in data, "sentinel in fixture output"
    return data.decode().rstrip("\n")


def request(port, path):
    with socket.create_connection(("127.0.0.1", port), timeout=8) as sock:
        sock.sendall(f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode())
        data = b""
        while chunk := sock.recv(4096):
            data += chunk
    for value in SENTINELS:
        assert value.encode() not in data, "sentinel in response"
    return int(data.split(b" ", 2)[1])


ZERO = {key: 0 for key in ("started", "returned", "retry_requested", "rejected", "failed", "cancelled",
                           "timed_out", "disconnected", "ownership_lost")}


@case("a raising route and a raising job count failed once each; a full buffer drops and counters still count")
def _():
    seed_job()
    with subprocess.Popen([consumer], env=dict(os.environ, FRAMEWORK_ENV="test"), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            ready = re.fullmatch(r"LISTENING (\d+)", line(child))
            assert ready, "listener did not start"
            assert request(int(ready[1]), "/failure") == 500
            child.stdin.write(b"work\n")
            child.stdin.flush()
            assert line(child, 30) == "WORKED selected=1 failed=1"
            child.stdin.write(b"reset\n")
            child.stdin.flush()
            counted = json.loads(line(child))
            assert counted["http"] == dict(ZERO, started=1, failed=1), counted
            assert counted["queue"] == dict(ZERO, started=1, failed=1), counted
            assert counted["levels"] == {"debug": 0, "info": 0, "warn": 0, "error": 0}, counted
            # Capacity 1: the first record is kept and the other three dropped.
            assert counted["buffer"] == {"records": 1, "dropped": 3}, counted
            child.stdin.write(b"snapshot\n")
            child.stdin.flush()
            after = json.loads(line(child))
            assert after["http"] == ZERO and after["queue"] == ZERO, after
            assert request(int(ready[1]), "/success") == 200
            child.stdin.write(b"snapshot\n")
            child.stdin.flush()
            served = json.loads(line(child))
            assert served["http"] == dict(ZERO, started=1, returned=1), served
        finally:
            child.stdin.close()
            child.stdin = None  # Some Python releases flush a closed stdin in communicate() and raise.
            out, errors = child.communicate(timeout=15)
            for value in SENTINELS:
                assert value.encode() not in out + errors, "sentinel in fixture output"
    sql("TRUNCATE fw_jobs CASCADE")


MONITOR_QUEUE = {"fw_jobs": {"state", "next_ms"}, "fw_job_trace_v1": set()}
MONITOR_AUDIT = {"fw_audit_entry": {"position", "phase", "trace"}, "fw_audit_head": {"position", "capacity"}}


def column_grants(tables):
    for table, allowed in tables.items():
        rows = sql(f"""SELECT a.attname, has_column_privilege('framework_monitor', c.oid, a.attnum, 'SELECT'),
                         has_column_privilege('framework_monitor', c.oid, a.attnum, 'INSERT,UPDATE,REFERENCES')
                       FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
                       WHERE c.oid = 'public.{table}'::regclass AND a.attnum > 0 AND NOT a.attisdropped""",
                   role="ADMIN").splitlines()
        assert rows, table
        for row in rows:
            name, select_, write = row.split("|")
            assert (select_, write) == ("t" if name in allowed else "f", "f"), (table, name, select_, write)
        assert sql(f"SELECT has_table_privilege('framework_monitor', 'public.{table}', "
                   "'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')", role="ADMIN") == "f", table


@case("the monitor login is denied queue payload, key and trace columns")
def _():
    sql(monitor_grants)
    column_grants(MONITOR_QUEUE)
    for statement in ("SELECT payload FROM fw_jobs", "SELECT op_key FROM fw_jobs", "SELECT job_name FROM fw_jobs",
                      "SELECT trace_id FROM fw_job_trace_v1",
                      "SELECT count(*) FROM notes", "UPDATE fw_jobs SET state = 0"):
        sql(f"SET ROLE framework_monitor; {statement}", role="ADMIN", error="42501")
    assert sql("SET ROLE framework_monitor; SELECT count(state) FROM fw_jobs", role="ADMIN") == "0"


@case("ops:status reports exact queue counts in database time, needs no --force and writes nothing")
def _():
    now = int(sql("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"))
    later = now + 3_600_000
    for row in [dict(next_ms="1000", floor_ms="1000"), dict(attempt=1, next_ms="2000", floor_ms="2000"),
                dict(next_ms=str(later), floor_ms=str(now)),
                dict(state=1, attempt=1, next_ms=str(later), floor_ms=str(now)),
                dict(state=1, attempt=2, next_ms=str(later), floor_ms=str(now)),
                dict(state=1, attempt=1, next_ms="5000", floor_ms="4000"),
                dict(state=3, active=False, attempt=1, reason=1, next_ms=str(later), floor_ms=str(now)),
                dict(state=4, active=False, attempt=1, reason=3, next_ms=str(later), floor_ms=str(now)),
                dict(state=2, active=False, attempt=1, next_ms=str(later), floor_ms=str(now)),
                dict(state=5, active=False, next_ms="253402300799999", floor_ms=str(now)),
                dict(state=6, active=False, reason=1, next_ms=str(later), floor_ms=str(now))]:
        seed_job(**row)
    before = sql("SELECT md5(string_agg(row_to_json(j)::text, ',' ORDER BY id)) FROM fw_jobs j")
    reply = status()  # no --force
    data = reply["data"]
    assert reply["ok"] and reply["operation"] == "ops:status", reply
    assert data["database_time_ms"] >= now, data
    assert data["queue"] == {"waiting": 3, "leased": 2, "expired_leases": 1, "failed": 2,
                             "oldest_waiting_ms": data["database_time_ms"] - 1000}, data
    assert data["audit"] is None, data
    assert sql("SELECT md5(string_agg(row_to_json(j)::text, ',' ORDER BY id)) FROM fw_jobs j") == before
    # Production (FRAMEWORK_ENV unset or explicit) without an operator grant
    # refuses before any effect.
    for production in (MONITOR, env(MONITOR, FRAMEWORK_ENV="production")):
        assert refused(production, code=3) == "grant_required"
    assert sql("SELECT md5(string_agg(row_to_json(j)::text, ',' ORDER BY id)) FROM fw_jobs j") == before
    plain = run("ops:status", settings=READER)
    assert plain.returncode == 0 and plain.stdout.startswith(b"ops:status\n"), plain
    sql("TRUNCATE fw_jobs CASCADE")
    empty = status()["data"]["queue"]
    assert empty == {"waiting": 0, "leased": 0, "expired_leases": 0, "failed": 0, "oldest_waiting_ms": None}, empty


@case("no payload, key or trace sentinel appears in ops:status output")
def _():
    job = seed_job(key=KEY_SENTINEL.ljust(32, "0")[:32], payload=PAYLOAD_SENTINEL)
    sql(f"INSERT INTO fw_job_trace_v1(job_id, trace_id) VALUES ({job}, '{TRACE_SENTINEL}')")
    assert status()["data"]["queue"]["waiting"] == 1
    for args in (["ops:status"], ["ops:status", "--json"]):
        result = run(*args, settings=READER)
        assert result.returncode == 0, result
    sql("TRUNCATE fw_jobs CASCADE")


def excess(grants):
    accepted = []  # every row runs; all accepted rows are reported together
    for grant, revoke in grants:
        # Each row starts from the exact grants: a table-level REVOKE also
        # revokes that privilege's column grants, so the file is reapplied.
        baseline = run("ops:status", "--json", settings=READER)
        assert baseline.returncode == 0, ("baseline refused before", grant, baseline.stdout[-200:])
        admin = any(word in grant for word in ("ROLE", "SCHEMA", "FUNCTION", "pg_", "LARGE OBJECT", "lo_", "DATABASE",
                                                "FOREIGN"))
        sql(grant, role="ADMIN" if admin else "MIGRATION")
        try:
            result = run("ops:status", "--json", settings=READER)
            reply = json.loads(result.stdout)
            if (result.returncode, reply.get("error", {}).get("code")) != (4, "unsafe_database_role"):
                accepted.append((grant, result.returncode, reply))
        finally:
            sql(revoke, role="ADMIN" if admin else "MIGRATION")
            sql(monitor_grants)
    for grant, code, reply in accepted:
        print(f"ACCEPTED {grant} -> {code} {json.dumps(reply)[:200]}", flush=True)
    assert not accepted, f"{len(accepted)} excess or missing grants accepted"


def inherit_false():
    if int(sql("SHOW server_version_num")) < 160000:
        print("NOTE inherit-false row skipped: server before PostgreSQL 16", flush=True)
        return []
    return [("CREATE ROLE monitor_hidden; GRANT SELECT ON fw_jobs TO monitor_hidden; "
             "GRANT monitor_hidden TO framework_monitor WITH INHERIT FALSE",
             "REVOKE monitor_hidden FROM framework_monitor; REVOKE SELECT ON fw_jobs FROM monitor_hidden; "
             "DROP ROLE monitor_hidden")]


@case("ops:status with a login holding excess or missing grants is refused at checkout")
def _():
    assert status()["ok"]
    excess([
        ("GRANT SELECT ON fw_jobs TO framework_monitor", "REVOKE SELECT ON fw_jobs FROM framework_monitor"),
        ("GRANT SELECT (payload) ON fw_jobs TO framework_monitor",
         "REVOKE SELECT (payload) ON fw_jobs FROM framework_monitor"),
        ("GRANT SELECT (op_key) ON fw_jobs TO framework_monitor",
         "REVOKE SELECT (op_key) ON fw_jobs FROM framework_monitor"),
        ("GRANT SELECT (trace_id) ON fw_job_trace_v1 TO framework_monitor",
         "REVOKE SELECT (trace_id) ON fw_job_trace_v1 FROM framework_monitor"),
        ("GRANT UPDATE (state) ON fw_jobs TO framework_monitor",
         "REVOKE UPDATE (state) ON fw_jobs FROM framework_monitor"),
        ("GRANT SELECT (state) ON fw_jobs TO framework_monitor WITH GRANT OPTION",
         "REVOKE GRANT OPTION FOR SELECT (state) ON fw_jobs FROM framework_monitor"),
        ("GRANT USAGE ON SEQUENCE fw_jobs_id_seq TO framework_monitor",
         "REVOKE USAGE ON SEQUENCE fw_jobs_id_seq FROM framework_monitor"),
        ("GRANT SELECT ON notes TO framework_monitor", "REVOKE SELECT ON notes FROM framework_monitor"),
        ("REVOKE SELECT (next_ms) ON fw_jobs FROM framework_monitor",
         "GRANT SELECT (next_ms) ON fw_jobs TO framework_monitor"),
        ("CREATE ROLE monitor_extra; GRANT monitor_extra TO framework_monitor",
         "REVOKE monitor_extra FROM framework_monitor; DROP ROLE monitor_extra"),
        ("CREATE ROLE monitor_reader; GRANT SELECT ON fw_jobs TO monitor_reader; "
         "ALTER ROLE framework_monitor NOINHERIT; GRANT monitor_reader TO framework_monitor",
         "REVOKE monitor_reader FROM framework_monitor; ALTER ROLE framework_monitor INHERIT; "
         "REVOKE SELECT ON fw_jobs FROM monitor_reader; DROP ROLE monitor_reader"),
        ("GRANT pg_read_all_data TO framework_monitor", "REVOKE pg_read_all_data FROM framework_monitor"),
        ("ALTER ROLE framework_monitor CREATEROLE", "ALTER ROLE framework_monitor NOCREATEROLE"),
        ("ALTER ROLE framework_monitor CREATEDB", "ALTER ROLE framework_monitor NOCREATEDB"),
        ("ALTER ROLE framework_monitor BYPASSRLS", "ALTER ROLE framework_monitor NOBYPASSRLS"),
        ("GRANT CREATE ON DATABASE framework_test TO framework_monitor",
         "REVOKE CREATE ON DATABASE framework_test FROM framework_monitor"),
        ("CREATE SCHEMA monitor_other; CREATE TABLE monitor_other.kept (x int); "
         "GRANT USAGE ON SCHEMA monitor_other TO framework_monitor; "
         "GRANT SELECT ON monitor_other.kept TO framework_monitor", "DROP SCHEMA monitor_other CASCADE"),
        ("CREATE FUNCTION monitor_peek() RETURNS bigint LANGUAGE sql SECURITY DEFINER "
         "AS $$SELECT count(*) FROM fw_jobs$$", "DROP FUNCTION monitor_peek()"),
        ("CREATE SCHEMA monitor_create; GRANT CREATE ON SCHEMA monitor_create TO framework_monitor",
         "DROP SCHEMA monitor_create CASCADE"),
        ("CREATE SCHEMA monitor_owned AUTHORIZATION framework_monitor; "
         "REVOKE ALL ON SCHEMA monitor_owned FROM framework_monitor", "DROP SCHEMA monitor_owned CASCADE"),
        # Privileges outside relations: large objects (ACL, PUBLIC ACL,
        # ownership, lo_compat_privileges) and foreign-data wrapper or server USAGE.
        ("SELECT lo_from_bytea(424221, 'x'); GRANT SELECT ON LARGE OBJECT 424221 TO framework_monitor",
         "SELECT lo_unlink(424221)"),
        ("SELECT lo_from_bytea(424222, 'x'); GRANT UPDATE ON LARGE OBJECT 424222 TO PUBLIC",
         "SELECT lo_unlink(424222)"),
        ("SELECT lo_from_bytea(424223, 'x'); ALTER LARGE OBJECT 424223 OWNER TO framework_monitor",
         "SELECT lo_unlink(424223)"),
        ("ALTER ROLE framework_monitor SET lo_compat_privileges = on", "ALTER ROLE framework_monitor RESET lo_compat_privileges"),
        ("CREATE FOREIGN DATA WRAPPER monitor_fdw; GRANT USAGE ON FOREIGN DATA WRAPPER monitor_fdw TO framework_monitor",
         "DROP FOREIGN DATA WRAPPER monitor_fdw CASCADE"),
        ("CREATE FOREIGN DATA WRAPPER monitor_fdw; CREATE SERVER monitor_server FOREIGN DATA WRAPPER monitor_fdw; "
         "GRANT USAGE ON FOREIGN SERVER monitor_server TO framework_monitor", "DROP FOREIGN DATA WRAPPER monitor_fdw CASCADE"),
    ] + inherit_false())
    # Another login is refused by the binding before any connection.
    other = status(env(READER, FRAMEWORK_MONITOR_DATABASE_URL=uri("framework_worker")), code=2)
    assert other["error"]["code"] == "invalid_configuration", other
    assert status()["ok"]


@case("ops:status reads in one repeatable-read, read-only transaction")
def _():
    statements.enable("framework_monitor")
    try:
        reply, texts = statements.texts(lambda: status())
    finally:
        sql("ALTER ROLE framework_monitor RESET log_statement", role="ADMIN")
    assert reply["ok"], reply
    begins = [t for t in texts if t.upper().startswith(("BEGIN", "START"))]
    assert begins == ["BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"], begins
    assert sum(1 for t in texts if t.upper() == "COMMIT") == 1, texts


@case("missing, invalid and TCP monitor settings are refused")
def _():
    for changes, code in [({"FRAMEWORK_MONITOR_DATABASE_URL": None}, "missing_configuration"),
                          ({"FRAMEWORK_MONITOR_DATABASE_URL": "postgresql://framework_monitor@127.0.0.1/framework_test"},
                           "invalid_configuration"),
                          ({"FRAMEWORK_MONITOR_DATABASE_URL": "not a url"}, "invalid_configuration")]:
        reply = status(env(READER, **changes), code=2)
        assert reply["error"]["code"] == code, (changes, reply)


@case("audit fields match the head, count an intent without an outcome and need the monitor audit grants")
def _():
    keys = root / "audit-keys"
    keys.mkdir(mode=0o700)
    keys.chmod(0o700)
    seed, public = keys / "audit.seed", keys / "audit.pub"
    audit = dict(MONITOR, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
                 FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
                 FRAMEWORK_AUDIT_KEY_FILE=str(seed), FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(public))
    created = run("audit:key-init", "--json", settings=audit)
    assert created.returncode == 0, created
    public.write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
    public.chmod(0o644)
    # audit:install pins an operator key and needs its bootstrap grant.
    operator = dict(MONITOR, FRAMEWORK_OPERATOR_KEY_FILE=str(keys / "operator.seed"))
    issued = subprocess.run([grant_issuer, "grant:key-init", "--json"], env=operator, capture_output=True, timeout=60)
    assert issued.returncode == 0, issued.stderr
    (keys / "operator.pub").write_text(json.loads(issued.stdout)["data"]["public_key"] + "\n")
    audit["FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE"] = str(keys / "operator.pub")
    grant = keys / "bootstrap.txt"
    issued = subprocess.run([grant_issuer, "grant:issue", "--json", "--application", "framework-demo",
                             "--app-version", "0.1.0-dev", "--operation", "audit:install", "--class", "migration",
                             "--installation", "-", "--lifetime-s", "600", "--uses", "1", "--output", str(grant),
                             "--", "--force", "--json"], env=operator, capture_output=True, timeout=60)
    assert issued.returncode == 0, issued.stdout[-300:]
    installed = run("audit:install", "--force", "--grant", str(grant), "--json", settings=audit)
    assert installed.returncode == 0, installed.stdout[-300:]
    installation = json.loads(installed.stdout)["data"]["installation"]

    def granted(operation, grant_class, *args, uses=1):
        """A grant for exactly [operation args] bound to this installation."""
        path = keys / f"grant-{secrets.token_hex(6)}.txt"
        issued = subprocess.run([grant_issuer, "grant:issue", "--json", "--application", "framework-demo",
                                 "--app-version", "0.1.0-dev", "--operation", operation, "--class", grant_class,
                                 "--installation", installation, "--lifetime-s", "600", "--uses", str(uses),
                                 "--output", str(path), "--", *args], env=operator, capture_output=True, timeout=60)
        assert issued.returncode == 0, issued.stdout[-300:]
        return path
    # The store now exists; the monitor needs exactly its audit columns.
    assert refused() == "unsafe_database_role"
    sql(monitor_grants)
    column_grants(MONITOR_AUDIT)
    for statement in ("SELECT signature FROM fw_audit_entry", "SELECT operation FROM fw_audit_entry",
                      "SELECT key_fingerprint FROM fw_audit_head", "SELECT last_signature FROM fw_audit_head"):
        sql(f"SET ROLE framework_monitor; {statement}", role="ADMIN", error="42501")
    entries = lambda: sql("SELECT count(*) FROM fw_audit_entry")
    assert status()["data"]["audit"] == {"head_position": 1, "capacity": 4096, "remaining": 4095,
                                         "unresolved_intents": 0}
    # ops:status writes no audit entry in test. In production it is a
    # granted, audited read (spec Decision 11): it needs no --force, but a
    # read grant, the audit writer binding of a store that admits work, and
    # it records its intent and outcome. A bounded grant serves its uses.
    assert entries() == "1"
    assert refused(audit, code=3) == "grant_required"
    bounded = granted("ops:status", "read", "--json", uses=2)
    # The snapshot runs after its own intent, which it counts as unresolved.
    for position in (2, 4):
        result = run("ops:status", "--json", "--grant", str(bounded), settings=audit)
        assert result.returncode == 0, result.stdout[-300:]
        production = json.loads(result.stdout)
        assert SCHEMA.accepts(production) and production["data"]["audit"] == {
            "head_position": position, "capacity": 4096, "remaining": 4096 - position,
            "unresolved_intents": 1}, production
    assert entries() == "5"
    result = run("ops:status", "--json", "--grant", str(bounded), settings=audit)
    assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_exhausted", result
    assert refused(MONITOR, code=3) == "grant_required"
    sql(catalog.NOTES_GRANTS)
    write = granted("notes:create", "write", "--force", "audited", "--json")
    assert run("notes:create", "--force", "audited", "--json", "--grant", str(write),
               settings=audit).returncode == 0
    # A process killed after its intent leaves an intent without an outcome.
    process = subprocess.Popen([audit_fixture, "fixture:wait", "--force"], env=audit, cwd=str(root),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        assert process.stdout.readline() == b"ready\n"
    finally:
        process.send_signal(signal.SIGKILL)
        process.communicate(timeout=30)
    assert entries() == "8"
    verify = granted("audit:verify", "read", "--json")
    verified = json.loads(run("audit:verify", "--json", "--grant", str(verify), settings=audit).stdout)["data"]
    data = status()["data"]
    assert data["audit"] == {"head_position": verified["head"]["position"], "capacity": verified["head"]["capacity"],
                             "remaining": verified["head"]["capacity"] - verified["head"]["position"],
                             "unresolved_intents": 1}, (data, verified)
    assert data["audit"]["head_position"] == 8 and entries() == "8"
    excess([
        ("GRANT SELECT (signature) ON fw_audit_entry TO framework_monitor",
         "REVOKE SELECT (signature) ON fw_audit_entry FROM framework_monitor"),
        ("GRANT SELECT (key_fingerprint) ON fw_audit_head TO framework_monitor",
         "REVOKE SELECT (key_fingerprint) ON fw_audit_head FROM framework_monitor"),
        ("GRANT SELECT ON fw_audit_entry TO framework_monitor",
         "REVOKE SELECT ON fw_audit_entry FROM framework_monitor"),
        ("REVOKE SELECT (trace) ON fw_audit_entry FROM framework_monitor",
         "GRANT SELECT (trace) ON fw_audit_entry TO framework_monitor"),
        ("GRANT INSERT ON fw_audit_entry TO framework_monitor",
         "REVOKE INSERT ON fw_audit_entry FROM framework_monitor"),
        ("GRANT SELECT ON fw_operator_grant_use TO framework_monitor",
         "REVOKE SELECT ON fw_operator_grant_use FROM framework_monitor"),
        ("GRANT SELECT (installation) ON fw_audit_head TO framework_monitor",
         "REVOKE SELECT (installation) ON fw_audit_head FROM framework_monitor"),
    ])
    assert status()["data"]["audit"]["unresolved_intents"] == 1
    # A head capacity beyond the store maximum (1048576) is refused even when
    # the table owner has dropped the check constraint.
    sql("ALTER TABLE fw_audit_head DROP CONSTRAINT fw_audit_head_capacity; "
        "UPDATE fw_audit_head SET capacity = 1048577")
    try:
        assert status(code=5)["error"]["code"] == "operation_failed"
    finally:
        sql("UPDATE fw_audit_head SET capacity = 4096; ALTER TABLE fw_audit_head ADD CONSTRAINT "
            "fw_audit_head_capacity CHECK (capacity >= 1 AND capacity <= 1048576)")
    assert status()["data"]["audit"]["capacity"] == 4096


@case("inspect lists ops:status as a database read")
def _():
    result = run("inspect", "--json")
    commands = {entry["name"]: entry["effect"] for entry in json.loads(result.stdout)["data"]["commands"]}
    assert commands.get("ops:status") == "database_read", commands.get("ops:status")
    schema = json.loads(run("schema", "--operation", "ops:status", "--json").stdout)
    assert schema["data"]["contract"] == "ops-status-output-v3", schema


if failures:
    raise SystemExit(f"{len(failures)} monitoring case(s) failed: {', '.join(failures)}")
print("Monitoring: counters, monitor column grants, exact-privilege refusal and ops:status counts verified.")
