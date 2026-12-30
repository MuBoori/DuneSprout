"""Durable owned PostgreSQL witness for the physical receiver's floor."""
from concurrent.futures import ThreadPoolExecutor
import os
import select
from pathlib import Path
import subprocess
import sys
from time import monotonic, sleep
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from authority_standby import authority_standby
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
client = Path(sys.argv[1]).resolve()
schema = Path(sys.argv[2])
reader_view = schema.with_name("reader-view.sql").read_text()
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
key = ("18446744073709551615", "1", "fw_wal_receiver", "primary_a")
other_key = (*key[:-1], "primary_b")
database = "fw_wal_policy_store"


def sql(statement, *, login="framework_admin", db=database, error=False):
    result = subprocess.run(
        [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         "-h", socket, "-U", login, "-d", db],
        text=True, input=statement, capture_output=True, timeout=8)
    if error:
        assert result.returncode, "Forbidden authority operation succeeded"
    elif result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout.strip()


def command_env(user, host=socket):
    uri = "postgresql:///?"+urlencode(dict(host=host, dbname=database, user=user))
    return dict(os.environ, FW_WAL_FLOOR_LOGIN=user, FW_WAL_FLOOR_URI=uri, FW_WAL_FLOOR_RECEIVER_DIR=str(socket.resolve()))


def invoke(operation, values=key, number=None, host=socket, login=None):
    role = "fw_floor_writer" if operation == "raise" else "fw_floor_reader"
    args = [client, operation, *values]
    if number is not None:
        args.append(str(number))
    return subprocess.check_output(args, env=command_env(login or role, host), text=True, timeout=12).strip()


sql("CREATE DATABASE fw_wal_policy_store", db="postgres")
sql("""
    REVOKE ALL ON DATABASE fw_wal_policy_store FROM PUBLIC;
    REVOKE ALL ON SCHEMA public FROM PUBLIC;
    CREATE ROLE fw_floor_reader LOGIN;
    CREATE ROLE fw_floor_writer LOGIN;
    CREATE ROLE fw_floor_other_writer NOLOGIN;
    CREATE ROLE fw_floor_other_reader NOLOGIN;
    GRANT CONNECT ON DATABASE fw_wal_policy_store TO fw_floor_reader, fw_floor_writer;
    GRANT USAGE ON SCHEMA public TO fw_floor_reader, fw_floor_writer;
""")
sql(schema.read_text())
sql("""
    INSERT INTO public.fw_wal_floor VALUES
      ('18446744073709551615', 1, 'fw_wal_receiver', 'primary_a', 4,
       'fw_floor_reader', 'fw_floor_reader'::regrole::oid,
       'fw_floor_writer', 'fw_floor_writer'::regrole::oid),
      ('18446744073709551615', 1, 'fw_wal_receiver', 'primary_b', 99,
       'fw_floor_other_reader', 'fw_floor_other_reader'::regrole::oid,
       'fw_floor_other_writer', 'fw_floor_other_writer'::regrole::oid);
    GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor) ON public.fw_wal_floor
      TO fw_floor_reader, fw_floor_writer;
    GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_floor_writer;
""")
assert sql("SELECT current_setting('fsync') = 'on' AND current_setting('synchronous_commit') = 'on'") == "t"
# A populated store from the preceding version can be upgraded in place.
assert invoke("read") == "refused"
snapshot_sql = """SELECT cluster_id,timeline,physical_role,endpoint_key,floor,
    reader,reader_oid,writer,writer_oid FROM public.fw_wal_floor ORDER BY endpoint_key"""
original_rows = sql(snapshot_sql)
reader_upgrade = "SET LOCAL search_path = pg_catalog, pg_temp;\n" + reader_view + """
    GRANT SELECT(reader,reader_oid) ON public.fw_wal_floor TO fw_floor_reader;
    GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
"""
sql("BEGIN; " + reader_upgrade + "ROLLBACK;")
assert invoke("read") == "refused"
sql("BEGIN; " + reader_upgrade + "COMMIT;")
assert sql(snapshot_sql) == original_rows
assert invoke("read") == "4"
# A legacy authority without the writer view must roll back a tentative raise.
assert invoke("raise", number=5) == "refused"
assert invoke("read") == "4"
sql("BEGIN; SET LOCAL search_path = pg_catalog, pg_temp;\n"
    + schema.with_name("writer-view.sql").read_text() + """
    GRANT SELECT(writer,writer_oid) ON public.fw_wal_floor TO fw_floor_writer;
    GRANT SELECT ON public.fw_wal_floor_writer TO fw_floor_writer; COMMIT""")
assert sql(snapshot_sql) == original_rows
assert invoke("raise", number=4) == "4"
assert invoke("admit", number=4) == "refused"
assert invoke("admit", number=5) == "admitted"
with authority_standby() as standby:
    assert invoke("read", host=standby) == "refused"
    assert invoke("admit", number=5, host=standby) == "refused"
assert invoke("admit", number=5, login="fw_floor_writer") == "refused", "Writer credential admitted as reader"
# Equalize effective grants temporarily to isolate the actual login identity check.
sql("""REVOKE UPDATE(floor) ON public.fw_wal_floor FROM fw_floor_writer;
    GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_writer;
    GRANT SELECT(reader,reader_oid) ON public.fw_wal_floor TO fw_floor_writer""")
assert invoke("read", login="fw_floor_writer") == "refused"
sql("""REVOKE SELECT ON public.fw_wal_floor_reader FROM fw_floor_writer;
    REVOKE SELECT(reader,reader_oid) ON public.fw_wal_floor FROM fw_floor_writer;
    GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_floor_writer""")
sql("""GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_floor_reader;
    GRANT SELECT(writer,writer_oid) ON public.fw_wal_floor TO fw_floor_reader;
    GRANT SELECT ON public.fw_wal_floor_writer TO fw_floor_reader""")
assert invoke("admit", number=5) == "refused", "Overprivileged reader admitted"
for requested in (3, 4, 5):
    observed = invoke("raise", number=requested, login="fw_floor_reader")
    assert observed == "refused", f"Reader unexpectedly confirmed floor {requested} as {observed}"
assert sql("SELECT floor FROM public.fw_wal_floor WHERE endpoint_key='primary_a'") == "4"
sql("""REVOKE UPDATE(floor) ON public.fw_wal_floor FROM fw_floor_reader;
    REVOKE SELECT(writer,writer_oid) ON public.fw_wal_floor FROM fw_floor_reader;
    REVOKE SELECT ON public.fw_wal_floor_writer FROM fw_floor_reader""")
sql("GRANT TRUNCATE ON public.fw_wal_floor TO fw_floor_reader")
assert invoke("read") == "refused", "Reader with a table-level mutation grant admitted"
sql("REVOKE TRUNCATE ON public.fw_wal_floor FROM fw_floor_reader")
assert invoke("admit", number=5) == "admitted"
for wrong in (other_key, ("23", *key[1:]), (key[0], "2", *key[2:]), (*key[:2], "other_wal", key[3])):
    assert invoke("admit", wrong, 100) == "refused"
    assert invoke("raise", wrong, 100) == "refused"
missing_socket = socket.parent / "missing-store"
missing_socket.mkdir(mode=0o700)
assert invoke("admit", number=50, host=missing_socket) == "refused"
sql("SELECT floor FROM public.fw_wal_floor", login="framework_app", error=True)
sql("UPDATE public.fw_wal_floor SET floor=9", login="fw_floor_reader", error=True)
sql("UPDATE public.fw_wal_floor SET floor=3", login="fw_floor_writer", error=True)
sql("UPDATE public.fw_wal_floor SET timeline=2", login="fw_floor_writer", error=True)
sql("DELETE FROM public.fw_wal_floor", login="fw_floor_writer", error=True)
sql("INSERT INTO public.fw_wal_floor SELECT * FROM public.fw_wal_floor",
    login="fw_floor_writer", error=True)
assert sql("SELECT floor FROM public.fw_wal_floor ORDER BY endpoint_key", login="fw_floor_writer") == "4"

locker = subprocess.Popen(
    [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
     "-h", socket, "-U", "framework_admin", "-d", database],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
try:
    locker.stdin.write("BEGIN; LOCK TABLE public.fw_wal_floor IN SHARE MODE; SELECT 'held';\n")
    locker.stdin.flush()
    assert select.select([locker.stdout], [], [], 5)[0] and locker.stdout.readline() == "held\n"
    with ThreadPoolExecutor(max_workers=6) as pool:
        requests = (24, 19, 22, 26, 21, 25)
        pending = [pool.submit(invoke, "raise", key, value) for value in requests]
        try:
            deadline = monotonic() + 4
            while sql("""SELECT count(*) FROM pg_stat_activity
              WHERE usename = 'fw_floor_writer' AND wait_event_type = 'Lock'""") != "6":
                if monotonic() >= deadline:
                    raise RuntimeError("All six PostgreSQL writers did not contend on the floor table")
                sleep(0.02)
        finally:
            locker.stdin.write("COMMIT;\n")
            locker.stdin.flush()
        observed = [result.result(timeout=12) for result in pending]
finally:
    try:
        locker.communicate(timeout=4)
    except subprocess.TimeoutExpired:
        locker.kill()
        locker.communicate(timeout=4)
        raise
    assert locker.returncode == 0
assert all(int(result) >= requested for result, requested in zip(observed, requests))
assert invoke("read") == "26"
assert invoke("admit", number=26) == "refused"
assert invoke("admit", number=27) == "admitted"

# Force the other durable outcome of commit_unknown. This deferred fixture
# constraint fires at COMMIT, after the writer observed its own raised floor.
sql("""CREATE FUNCTION public.fw_test_reject_floor_commit() RETURNS trigger
    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
    BEGIN RAISE EXCEPTION 'fixture commit rejection' USING ERRCODE='23514'; END $$;
    CREATE CONSTRAINT TRIGGER fw_test_reject_floor_commit AFTER UPDATE ON public.fw_wal_floor
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.floor=29)
    EXECUTE FUNCTION public.fw_test_reject_floor_commit()""")
assert invoke("raise", number=29) == "commit_unknown"
assert invoke("read") == "26"
sql("""DROP TRIGGER fw_test_reject_floor_commit ON public.fw_wal_floor;
    DROP FUNCTION public.fw_test_reject_floor_commit()""")

with owned_gate() as gate:
    gate.armed.set()
    args = [client, "raise", *key, "30"]
    writer = subprocess.Popen(args, env=command_env("fw_floor_writer", socket.parent / "ack"),
                              stdout=subprocess.PIPE, text=True)
    try:
        assert gate.confirmed.wait(timeout=5), "Missing actual committed response"
        assert invoke("read") == "30", "Fresh authorized reader did not see the committed floor"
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
assert invoke("admit", number=30) == "refused"
assert invoke("admit", number=31) == "admitted"
assert sql("SELECT floor FROM public.fw_wal_floor ORDER BY endpoint_key") == "30\n99"
original_oids = sql("SELECT reader_oid || ':' || writer_oid FROM public.fw_wal_floor WHERE endpoint_key='primary_a'")
sql("""
    DROP OWNED BY fw_floor_reader, fw_floor_writer;
    DROP ROLE fw_floor_reader, fw_floor_writer;
    CREATE ROLE fw_floor_reader LOGIN;
    CREATE ROLE fw_floor_writer LOGIN;
    GRANT CONNECT ON DATABASE fw_wal_policy_store TO fw_floor_reader, fw_floor_writer;
    GRANT USAGE ON SCHEMA public TO fw_floor_reader, fw_floor_writer;
    GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor) ON public.fw_wal_floor
      TO fw_floor_reader, fw_floor_writer;
    GRANT SELECT(reader,reader_oid) ON public.fw_wal_floor TO fw_floor_reader;
    GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
    GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_floor_writer;
    GRANT SELECT(writer,writer_oid) ON public.fw_wal_floor TO fw_floor_writer;
    GRANT SELECT ON public.fw_wal_floor_writer TO fw_floor_writer;
""")
assert sql("SELECT 'fw_floor_reader'::regrole::oid || ':' || 'fw_floor_writer'::regrole::oid") != original_oids
assert invoke("read") == "refused"
assert invoke("admit", number=100) == "refused"
assert invoke("raise", number=30) == "refused"
assert invoke("raise", number=100) == "refused"
assert sql("SELECT floor FROM public.fw_wal_floor WHERE endpoint_key='primary_a'") == "30"
# Rebinding is an explicit provisioning transaction and retains the floor.
sql("""UPDATE public.fw_wal_floor
    SET reader_oid='fw_floor_reader'::regrole::oid, writer_oid='fw_floor_writer'::regrole::oid
    WHERE endpoint_key='primary_a'""")
assert invoke("read") == "30"
assert invoke("raise", number=31) == "31"
assert invoke("admit", number=31) == "refused"
assert invoke("admit", number=32) == "admitted"
watcher = subprocess.Popen([client, "check-after", *key, "32"],
                           env=command_env("fw_floor_reader"), stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, text=True)
try:
    assert select.select([watcher.stdout], [], [], 5)[0] and watcher.stdout.readline() == "ready\n"
    assert invoke("raise", number=32) == "32"
    output, _ = watcher.communicate(input="check\n", timeout=5)
    assert watcher.returncode == 0 and output.strip() == "refused"
finally:
    if watcher.poll() is None:
        watcher.kill()
        watcher.communicate(timeout=5)
print("Owned durable floor retained the maximum across processes, refused other bindings, and reconciled a lost commit acknowledgment")
