"""Own a disposable durable authority and qualify enrollment reconciliation."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import select
import subprocess
import sys
from threading import Barrier
from time import monotonic, sleep
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from authority_standby import authority_standby
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
client, schema, *admission = (Path(value).resolve() for value in sys.argv[1:])
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
psql = Path(os.environ["FRAMEWORK_TEST_PSQL"])
database = "fw_private_enrollment"
provisioner = "fixture_provisioner"
reader = "fw_floor_reader"
alternate = "fw_alternate_reader"
address = "10.40.1.3"
other_address = "10.40.1.4"
table = "public.fw_private_pair_binding"


def sql_args(login, db):
    return [psql, "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", socket, "-U", login, "-d", db]


def sql(statement, *, login="framework_admin", db=database, denied=False):
    result = subprocess.run(sql_args(login, db), text=True, input=statement, capture_output=True, timeout=10)
    if denied:
        assert result.returncode, "Unauthorized SQL succeeded"
    elif result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout.strip()


def command(operation, key, host_address, target_reader, login, host):
    uri = "postgresql:///?"+urlencode(dict(host=host, dbname=database, user=login))
    return ([client, operation, key, host_address, target_reader],
            dict(os.environ, FW_BINDING_LOGIN=login, FW_BINDING_URI=uri))


def invoke(operation, key="main", host_address=address, *, login=None, target_reader=reader, host=socket):
    effective_login = login or (provisioner if operation == "establish" else target_reader)
    argv, env = command(operation, key, host_address, target_reader, effective_login, host)
    return subprocess.check_output(argv, text=True, env=env, timeout=12).strip()


def grants():
    sql(f"""
      GRANT CONNECT ON DATABASE {database} TO {reader}, {alternate}, {provisioner};
      GRANT USAGE ON SCHEMA public TO {reader}, {alternate}, {provisioner};
      GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid) ON {table} TO {reader}, {alternate};
      GRANT SELECT ON public.fw_private_pair_reader TO {reader}, {alternate};
      GRANT INSERT(binding_key, fingerprint, reader_login) ON {table} TO {provisioner};
      GRANT SELECT(binding_key, fingerprint, reader_login, reader_oid, provisioner_login, provisioner_oid)
        ON {table} TO {provisioner};
      GRANT SELECT ON public.fw_private_pair_provisioner TO {provisioner};
    """)


sql(f"CREATE DATABASE {database}", db="postgres")
sql(f"""
  REVOKE ALL ON DATABASE {database} FROM PUBLIC;
  REVOKE ALL ON SCHEMA public FROM PUBLIC;
  CREATE ROLE {provisioner} LOGIN;
  CREATE ROLE {reader} LOGIN;
  CREATE ROLE {alternate} LOGIN;
""")
sql(schema.read_text())
grants()
assert sql("SELECT current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'") == "t"
assert invoke("verify") == "missing"
assert invoke("verify", login=provisioner) == "forbidden"
assert invoke("establish", login=reader) == "forbidden"
assert invoke("establish", login=alternate) == "unavailable"
assert invoke("establish", "missing_reader", target_reader="absent_fixture_reader") == "unavailable"
assert sql(f"SELECT count(*) FROM {table} WHERE binding_key='policy_fixture/missing_reader'") == "0"
assert invoke("establish", "missing_reader") == "inserted"
assert invoke("establish") == "inserted"
assert invoke("establish") == "already_bound"
assert invoke("verify") == "verified"
assert invoke("verify", host_address=other_address) == "conflict"
assert invoke("verify", target_reader=alternate) == "missing"
with authority_standby() as standby:
    assert invoke("verify", host=standby) == "unavailable"
missing_socket = socket.parent / "missing"
missing_socket.mkdir(mode=0o700)
assert invoke("verify", host=missing_socket) == "unavailable"
membership = " WITH INHERIT FALSE" if int(sql("SHOW server_version_num")) >= 160000 else ""
for grant, revoke in [
    (f"ALTER ROLE {reader} NOINHERIT; GRANT {provisioner} TO {reader}{membership}",
     f"REVOKE {provisioner} FROM {reader}; ALTER ROLE {reader} INHERIT"),
    (f"ALTER ROLE {reader} CREATEDB", f"ALTER ROLE {reader} NOCREATEDB"),
    (f"GRANT CREATE ON SCHEMA public TO {reader}", f"REVOKE CREATE ON SCHEMA public FROM {reader}"),
    (f"GRANT TEMPORARY ON DATABASE {database} TO {reader}", f"REVOKE TEMPORARY ON DATABASE {database} FROM {reader}"),
    (f"GRANT TEMPORARY ON DATABASE {database} TO PUBLIC", f"REVOKE TEMPORARY ON DATABASE {database} FROM PUBLIC"),
    (f"GRANT SELECT ON public.fw_private_pair_reader TO {reader} WITH GRANT OPTION",
     f"REVOKE GRANT OPTION FOR SELECT ON public.fw_private_pair_reader FROM {reader}"),
]:
    sql(grant)
    try:
        assert invoke("verify") in ("missing", "unavailable")
    finally:
        sql(revoke)
    assert invoke("verify") == "verified"
assert invoke("establish", host_address=other_address) == "conflict"
assert invoke("establish", target_reader=alternate) == "conflict"
for login in (reader, provisioner, "framework_admin"):
    for operation in (f"UPDATE {table} SET fingerprint=repeat('f',96)",
                      f"DELETE FROM {table}", f"TRUNCATE {table}"):
        sql(operation, login=login, denied=True)
sql(f"INSERT INTO {table}(binding_key,fingerprint,reader_login) "
    f"VALUES ('policy_fixture/forbidden',repeat('f',96),'{reader}')", login=alternate, denied=True)
sql(f"BEGIN; SET LOCAL synchronous_commit=off; INSERT INTO {table}(binding_key,fingerprint,reader_login) "
    f"VALUES ('policy_fixture/async',repeat('f',96),'{reader}'); COMMIT", login=provisioner, denied=True)


def race(key, left, right):
    start = Barrier(2)

    def enroll(candidate):
        start.wait(timeout=5)
        return invoke("establish", key, candidate)

    with ThreadPoolExecutor(max_workers=2) as workers:
        first = workers.submit(enroll, left)
        second = workers.submit(enroll, right)
        return first.result(), second.result()


assert sorted(race("same", address, address)) == ["already_bound", "inserted"]
outcomes = race("different", address, other_address)
assert sorted(outcomes) == ["conflict", "inserted"]
for candidate, result in zip((address, other_address), outcomes):
    assert invoke("verify", "different", candidate) == ("verified" if result == "inserted" else "conflict")

# Hold a competing first binding and prove PostgreSQL's waiter is blocked on it.
with subprocess.Popen(sql_args(provisioner, database), text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as holder:
    try:
        holder.stdin.write(f"BEGIN; INSERT INTO {table}(binding_key,fingerprint,reader_login) "
                           f"VALUES ('policy_fixture/rollback',repeat('f',96),'{reader}');\n\\echo held\n")
        holder.stdin.flush()
        assert select.select([holder.stdout], [], [], 5)[0] and holder.stdout.readline() == "held\n"
        with ThreadPoolExecutor(max_workers=1) as worker:
            waiting = worker.submit(invoke, "establish", "rollback")
            try:
                deadline = monotonic() + 4
                while sql(f"SELECT count(*) FROM pg_stat_activity WHERE usename='{provisioner}' "
                          "AND wait_event_type='Lock' AND wait_event='transactionid'") != "1":
                    assert monotonic() < deadline and not waiting.done(), "Enrollment did not wait on the owned row"
                    sleep(0.02)
            finally:
                holder.stdin.write("ROLLBACK;\n\\q\n")
                holder.stdin.flush()
            assert waiting.result() == "inserted"
    finally:
        if holder.poll() is None:
            try:
                holder.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                holder.kill()
                holder.communicate(timeout=5)
assert invoke("verify", "rollback") == "verified"

# Interrupt COMMIT on a second owned connection before it can publish.
# A nontransactional sequence detects every attempt even when its row rolls back.
sql(f"""
  CREATE SEQUENCE public.fw_test_enrollment_attempts;
  GRANT USAGE ON SEQUENCE public.fw_test_enrollment_attempts TO {provisioner};
  CREATE FUNCTION public.fw_test_hold_enrollment_commit() RETURNS trigger
  LANGUAGE plpgsql SET search_path=pg_catalog, pg_temp AS $$
  BEGIN
    PERFORM nextval('public.fw_test_enrollment_attempts');
    PERFORM pg_advisory_xact_lock(91749307);
    RETURN NEW;
  END $$;
  CREATE CONSTRAINT TRIGGER fw_test_hold_enrollment_commit AFTER INSERT ON {table}
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    WHEN (NEW.binding_key='policy_fixture/interrupted')
    EXECUTE FUNCTION public.fw_test_hold_enrollment_commit();
""")
with subprocess.Popen(sql_args("framework_admin", database), text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as lock:
    try:
        lock.stdin.write("SELECT 'held' FROM pg_advisory_lock(91749307);\n")
        lock.stdin.flush()
        assert select.select([lock.stdout], [], [], 5)[0]
        assert lock.stdout.readline() == "held\n"
        argv, env = command("establish", "interrupted", address, reader, provisioner, socket)
        with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, text=True) as writer:
            try:
                deadline = monotonic() + 4
                while True:
                    pid = sql(f"SELECT pid FROM pg_stat_activity WHERE usename='{provisioner}' "
                              "AND wait_event='advisory' AND upper(trim(trailing ';' from query))='COMMIT'")
                    if pid.isdecimal():
                        break
                    assert monotonic() < deadline and writer.poll() is None, "No pending owned COMMIT"
                    sleep(0.02)
                assert invoke("verify", "interrupted") == "missing"
                assert sql(f"SELECT pg_terminate_backend({pid},5000)") == "t"
                out, _ = writer.communicate(timeout=8)
                assert writer.returncode == 0 and out.strip() == "commit_unknown"
            finally:
                if writer.poll() is None:
                    writer.kill()
                    writer.communicate(timeout=5)
    finally:
        if lock.poll() is None:
            lock.stdin.write("\\q\n")
            lock.stdin.flush()
            try:
                lock.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                lock.kill()
                lock.communicate(timeout=5)
assert invoke("verify", "interrupted") == "missing"
assert sql("SELECT last_value || ':' || is_called FROM public.fw_test_enrollment_attempts") == "1:true"
sql(f"DROP TRIGGER fw_test_hold_enrollment_commit ON {table}; "
    "DROP FUNCTION public.fw_test_hold_enrollment_commit(); DROP SEQUENCE public.fw_test_enrollment_attempts")
assert invoke("establish", "interrupted") == "inserted"
assert invoke("verify", "interrupted") == "verified"

# An exact COMMIT acknowledgment is lost after the server made the row visible.
with owned_gate() as gate:
    gate.armed.set()
    argv, env = command("establish", "lost", address, reader, provisioner, socket.parent / "ack")
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, text=True) as writer:
        try:
            assert gate.confirmed.wait(timeout=5), "No real server COMMIT response"
            assert invoke("verify", "lost") == "verified"
        finally:
            gate.release.set()
            try:
                out, _ = writer.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                writer.kill()
                writer.communicate(timeout=5)
                raise
        assert writer.returncode == 0 and out.strip() == "commit_unknown"
assert gate.selected == 1 and not gate.errors

# Restart the owned server normally, then use fresh typed consumers.
data = Path(sql("SHOW data_directory")).resolve(strict=True)
assert data.is_relative_to(socket.parent.resolve()) and (data / "postmaster.pid").is_file()
pg_ctl = psql.with_name("pg_ctl")
subprocess.run([pg_ctl, "-D", data, "-w", "-t", "15", "restart", "-m", "fast",
                "-l", socket.parent / "binding-restart.log"],
               timeout=20, check=True, capture_output=True)
assert invoke("verify", "lost") == "verified"
assert invoke("establish", "lost") == "already_bound"

before = sql(f"SELECT reader_oid || ':' || provisioner_oid FROM {table} WHERE binding_key='policy_fixture/main'")
sql(f"DROP OWNED BY {provisioner}; DROP ROLE {provisioner}; CREATE ROLE {provisioner} LOGIN;")
grants()
assert invoke("establish") == "conflict"
assert invoke("verify") == "verified"
sql(f"DROP OWNED BY {reader}; DROP ROLE {reader}; CREATE ROLE {reader} LOGIN;")
grants()
assert invoke("verify") == "missing"
assert invoke("establish") == "conflict"
assert sql(f"SELECT reader_oid || ':' || provisioner_oid FROM {table} WHERE binding_key='policy_fixture/main'") == before
assert invoke("establish", "fresh") == "inserted"
assert invoke("verify", "fresh") == "verified"
print("Owned durable enrollment admitted one immutable binding, survived restart, and reconciled a lost acknowledgement.")

if admission:
    from admission_fixture import qualify_admission

    program, floor_schema = admission
    qualify_admission(program, floor_schema, socket, database, reader, alternate, sql, sql_args,
                      grants, invoke, authority_standby)
