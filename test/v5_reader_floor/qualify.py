"""Qualify the installed v5 reader floor against an owned PostgreSQL authority."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from authority_standby import authority_standby
from test_account_catalog import require_owned_environment

require_owned_environment()
client, schema, helper = map(lambda path: Path(path).resolve(), sys.argv[1:])
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).resolve()
parent = socket.parent / "v5-reader"
parent.mkdir(mode=0o700)
database = "v5_floor"
other_database = "fw_v5_floor_other"
reader = "v5_floor_reader"
writer = "v5_floor_writer"
table = "public.fw_v5_reader_floor"
reader_view = table + "_read"
writer_view = table + "_raise"
CLIENT_TIMEOUT = 12


def sql(statement, *, db=database, login="framework_admin", refused=False, variables=()):
    result = subprocess.run(
        [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         *[arg for binding in variables for arg in ("-v", binding)],
         "-h", socket, "-U", login, "-d", db], text=True, input=statement,
        capture_output=True, timeout=8)
    if refused:
        assert result.returncode != 0, "Unauthorized authority statement succeeded"
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout.strip()


def digest(variant="approved"):
    value = subprocess.check_output([client, "digest", variant], text=True, timeout=8).strip()
    assert re.fullmatch(r"[a-f0-9]{96}", value)
    return value


def provision(db):
    sql(f"""
        REVOKE ALL ON DATABASE {db} FROM PUBLIC;
        REVOKE ALL ON SCHEMA public FROM PUBLIC;
        GRANT CONNECT ON DATABASE {db} TO {reader}, {writer};
        GRANT USAGE ON SCHEMA public TO {reader}, {writer};
        GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO {reader}, {writer};
        INSERT INTO {table} VALUES ('{enrollment}', 4,
            '{reader}', '{reader}'::regrole::oid, '{writer}', '{writer}'::regrole::oid);
        GRANT SELECT(enrollment_sha384,floor,reader,reader_oid) ON {table} TO {reader};
        GRANT SELECT(enrollment_sha384,floor,writer,writer_oid) ON {table} TO {writer};
        GRANT SELECT ON {table}_authority TO {reader}, {writer};
        GRANT SELECT ON {reader_view} TO {reader};
        GRANT SELECT ON {writer_view} TO {writer};
        GRANT UPDATE(floor) ON {table} TO {writer};
    """, db=db)


def environment(login, *, host=socket, db=database, system=None, oid=None):
    uri = "postgresql:///?" + urlencode(dict(host=host, dbname=db, user=login))
    return dict(os.environ, FW_V5_FLOOR_URI=uri, FW_V5_FLOOR_LOGIN=login,
                FW_V5_FLOOR_SYSTEM=system or authority_system,
                FW_V5_FLOOR_DATABASE_OID=oid or authority_oid,
                FW_V5_HELPER=str(helper), FW_V5_HELPER_PARENT=str(parent))


def invoke(operation, variant="approved", number=None, *, login=None, **options):
    role = login or (writer if operation == "raise" else reader)
    args = [client, operation, variant]
    if number is not None:
        args.append(str(number))
    return subprocess.check_output(args, env=environment(role, **options), text=True, timeout=CLIENT_TIMEOUT).strip()


enrollment = digest()
for db in (database, other_database):
    sql(f"CREATE DATABASE {db}", db="postgres")
    sql(schema.read_text(), db=db)
recipe = schema.with_name("provision.sql").read_text()
variables = ("enrollment_sha384=" + enrollment, "initial_floor=4")
before_acl = sql("SELECT datacl::text FROM pg_catalog.pg_database WHERE datname=current_database()")
for target, bindings in ((other_database, variables), (database, (variables[0], "initial_floor=-1"))):
    sql(recipe, db=target, variables=bindings, refused=True)
    assert sql(f"SELECT count(*) FROM pg_catalog.pg_roles WHERE rolname IN ('{reader}', '{writer}')") == "0"
    assert sql("SELECT datacl::text FROM pg_catalog.pg_database WHERE datname=current_database()") == before_acl
    assert sql(f"SELECT count(*) FROM {table}", db=target) == "0"
sql(f"CREATE ROLE {writer} NOLOGIN")
sql(recipe, variables=variables, refused=True)
assert sql(f"SELECT rolname,rolcanlogin FROM pg_catalog.pg_roles WHERE rolname IN ('{reader}', '{writer}')") == f"{writer}|f"
sql(f"DROP ROLE {writer}")
sql(recipe, variables=variables)
provision(other_database)
authority_system = str(int(sql("SELECT system_identifier FROM pg_catalog.pg_control_system()")) % (1 << 64))
authority_oid = sql("SELECT oid FROM pg_catalog.pg_database WHERE datname=pg_catalog.current_database()")
assert invoke("read") == "4"
assert invoke("raise", number=3) == "4"
assert invoke("boot", number=4) == "opened\nsuperseded\nclean"
assert not list(parent.iterdir())

for different in ("endpoint", "cluster", "role", "database", "trust"):
    assert digest(different) != enrollment
    assert invoke("read", different) == "refused"
    assert invoke("raise", different, number=12) == "refused"
    assert invoke("boot", different, number=99) == "unavailable"
wrong_system = "2" if authority_system == "1" else "1"
for wrong in (dict(system=wrong_system), dict(db=other_database)):
    assert invoke("read", **wrong) == "refused"
    assert invoke("raise", number=12, **wrong) == "refused"
    assert invoke("boot", number=99, **wrong) == "unavailable"
assert sql(f"SELECT floor FROM {table}", db=other_database) == "4"
with authority_standby() as standby:
    assert invoke("read", host=standby) == "refused"
    assert invoke("raise", number=99, host=standby) == "refused"
    assert invoke("boot", number=99, host=standby) == "unavailable"

sql(f"GRANT SELECT ON {reader_view} TO {writer}; REVOKE UPDATE(floor) ON {table} FROM {writer}")
sql(f"GRANT SELECT(reader,reader_oid) ON {table} TO {writer}")
assert invoke("read", login=writer) == "refused"
sql(f"REVOKE SELECT ON {reader_view} FROM {writer}; REVOKE SELECT(reader,reader_oid) ON {table} FROM {writer}")
sql(f"GRANT UPDATE(floor) ON {table} TO {writer}")
sql(f"GRANT UPDATE(floor), SELECT(writer,writer_oid) ON {table} TO {reader}; "
    f"GRANT SELECT ON {writer_view} TO {reader}")
assert invoke("read") == "refused"
for raised in (3, 4, 5):
    assert invoke("raise", number=raised, login=reader) == "refused"
sql(f"REVOKE UPDATE(floor), SELECT(writer,writer_oid) ON {table} FROM {reader}; "
    f"REVOKE SELECT ON {writer_view} FROM {reader}")
assert invoke("read") == "4"
if int(sql("SHOW server_version_num")) >= 170000:
    sql(f"GRANT MAINTAIN ON {table} TO {reader}, {writer}")
    assert invoke("read") == "refused"
    assert invoke("raise", number=6) == "refused"
    sql(f"REVOKE MAINTAIN ON {table} FROM {reader}, {writer}")
    assert invoke("read") == "4"
sql(f"UPDATE {table} SET floor=3", login=writer, refused=True)
sql(f"UPDATE {table} SET reader_oid=writer_oid", login=writer, refused=True)
sql(f"DELETE FROM {table}", login=writer, refused=True)
sql(f"SELECT floor FROM {table}", login="framework_app", refused=True)
sql(f"ALTER ROLE {writer} SET synchronous_commit=off")
assert invoke("raise", number=6) == "refused"
assert invoke("read") == "4"
sql(f"ALTER ROLE {writer} RESET synchronous_commit")

with ThreadPoolExecutor(max_workers=4) as workers:
    requests = (10, 9, 13, 12)
    observed = list(workers.map(lambda n: int(invoke("raise", number=n)), requests))
    assert all(actual >= requested for actual, requested in zip(observed, requests))
assert invoke("read") == "13"

sql(f"""CREATE FUNCTION public.reject_test_commit() RETURNS trigger
    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
    BEGIN RAISE EXCEPTION 'fixture commit rejected' USING ERRCODE='23514'; END $$;
    CREATE CONSTRAINT TRIGGER reject_test_commit AFTER UPDATE ON {table}
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.floor=14)
    EXECUTE FUNCTION public.reject_test_commit()""")
assert invoke("raise", number=14) == "commit_unknown"
assert invoke("read") == "13"
sql(f"DROP TRIGGER reject_test_commit ON {table}; DROP FUNCTION public.reject_test_commit()")
with owned_gate() as gate:
    gate.armed.set()
    args = [client, "raise", "approved", "15"]
    with subprocess.Popen(args, env=environment(writer, host=socket.parent / "ack"),
                          stdout=subprocess.PIPE, text=True) as process:
        try:
            assert gate.confirmed.wait(timeout=5), "Missing real committed response"
            assert invoke("read") == "15"
        finally:
            gate.release.set()
            try:
                output, _ = process.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate(timeout=5)
                raise
        assert process.returncode == 0 and output.strip() == "commit_unknown"
assert gate.selected == 1 and not gate.errors
assert invoke("boot", number=15) == "opened\nsuperseded\nclean"


def expect(process, status):
    # Opening includes the same authority read as a one-shot invocation.
    # Retain the shorter bound for the lock and saturation protocol.
    deadline = time.monotonic() + (CLIENT_TIMEOUT if status == "opened" else 5)
    pending = (status + "\n").encode("ascii")
    while pending:
        remaining = deadline - time.monotonic()
        assert remaining > 0 and select.select([process.stdout], [], [], remaining)[0], status
        # Read exactly one marker. A partial line must not bypass the deadline
        # or pull later output into the text wrapper before communicate().
        chunk = os.read(process.stdout.fileno(), len(pending))
        assert chunk and pending.startswith(chunk), status
        pending = pending[len(chunk):]


def send(process, command):
    process.stdin.write(command + "\n")
    process.stdin.flush()


with subprocess.Popen([client, "capacity", "approved", "15"], env=environment(reader),
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
    try:
        expect(process, "opened")
        with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                               "-h", socket, "-U", "framework_admin", "-d", database],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as lock:
            try:
                send(lock, f"BEGIN; LOCK TABLE {table} IN ACCESS EXCLUSIVE MODE; SELECT 'held';")
                expect(lock, "held")
                send(process, "check")
                expect(process, "saturated")
                assert lock.communicate("COMMIT;\n", timeout=5) == ("", None) and lock.returncode == 0
            finally:
                if lock.poll() is None:
                    lock.kill()
                    lock.communicate(timeout=5)
        assert process.communicate(timeout=8) == ("clean\n", None) and process.returncode == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate(timeout=5)


def sticky_failure(disrupt, restore):
    args = [client, "hold", "approved", "15"]
    with subprocess.Popen(args, env=environment(reader), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as process:
        try:
            expect(process, "opened")
            sql(disrupt)
            try:
                send(process, "check")
                expect(process, "unavailable")
            finally:
                sql(restore)
            output, _ = process.communicate("check\n", timeout=8)
            assert process.returncode == 0 and output.strip() == "unavailable\nclean"
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate(timeout=5)
    assert not list(parent.iterdir())


sticky_failure(f"REVOKE SELECT ON {reader_view} FROM {reader}",
               f"GRANT SELECT ON {reader_view} TO {reader}")
sticky_failure(f"ALTER TABLE {table} DISABLE TRIGGER fw_v5_floor_monotone; UPDATE {table} SET floor=4",
               f"UPDATE {table} SET floor=15; ALTER TABLE {table} ENABLE TRIGGER fw_v5_floor_monotone")
assert invoke("boot", number=15) == "opened\nsuperseded\nclean"
sql(f"""ALTER ROLE {reader} RENAME TO previous_v5_floor_reader;
    ALTER ROLE {writer} RENAME TO previous_v5_floor_writer;
    CREATE ROLE {reader} LOGIN;
    CREATE ROLE {writer} LOGIN;
    GRANT CONNECT ON DATABASE {database} TO {reader}, {writer};
    GRANT USAGE ON SCHEMA public TO {reader}, {writer};
    GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO {reader}, {writer};
    GRANT SELECT(enrollment_sha384,floor,reader,reader_oid) ON {table} TO {reader};
    GRANT SELECT(enrollment_sha384,floor,writer,writer_oid), UPDATE(floor) ON {table} TO {writer};
    GRANT SELECT ON {table}_authority TO {reader}, {writer};
    GRANT SELECT ON {reader_view} TO {reader}; GRANT SELECT ON {writer_view} TO {writer}
""")
assert invoke("read") == "refused"
assert invoke("boot", number=16) == "unavailable"
assert invoke("raise", number=15) == "refused"
assert invoke("raise", number=16) == "refused"
assert sql(f"SELECT floor FROM {table}") == "15"
print("Dedicated v5 floor verified authority binding, monotonicity, unknown outcomes and retained startup.")
