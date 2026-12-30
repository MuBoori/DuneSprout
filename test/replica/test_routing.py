"""Exercise fresh and explicitly lagging reads on owned PostgreSQL servers."""
import argparse
from pathlib import Path
import os
import select
import signal
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment
import tenant_fence_scenario

require_owned_environment()
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("fixture", type=Path)
parser.add_argument("observer", type=Path)
parser.add_argument("repository_fixture", type=Path, nargs="?")
parser.add_argument("--tenant-fixture", type=Path)
args = parser.parse_args()
fixture = args.fixture.resolve()
repository_fixture = args.repository_fixture.resolve() if args.repository_fixture else None
tenant_fixture = args.tenant_fixture.resolve() if args.tenant_fixture else None
primary = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"])
assert root == primary.parent and root.is_dir() and (root.stat().st_mode & 0o077) == 0
bindir = Path(os.environ["FRAMEWORK_TEST_PSQL"]).parent
standby = root / "standby-socket"
data = root / "standby-data"
standby_log = root / "standby.log"
primary_log = root / "server.log"


def run(cmd, *, timeout=30, **kwargs):
    return subprocess.check_output(cmd, text=True, timeout=timeout, **kwargs).strip()


def sql(socket, query, role="framework_admin", *, database="framework_test"):
    return run([str(bindir / "psql"), "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", str(socket),
                "-p", "5432", "-U", role, "-d", database, "-c", query])


def settings(primary_socket, standby_socket, *, writer_socket=primary, standby_database="framework_test",
             writer_database="framework_test"):
    def uri(socket, role, database="framework_test"):
        return "postgresql:///?" + urlencode(dict(host=str(socket), user=role, dbname=database))
    return dict(os.environ, FRAMEWORK_TEST_ROUTE_PRIMARY=uri(primary_socket, "route_primary_reader"),
                FRAMEWORK_TEST_ROUTE_STANDBY=uri(standby_socket, "route_standby_reader", standby_database),
                FRAMEWORK_TEST_ROUTE_RENAMED=uri(standby_socket, "route_standby_reader", "route_renamed"),
                FRAMEWORK_TEST_FENCE_WRITER=uri(writer_socket, "framework_app", writer_database),
                FRAMEWORK_TEST_FENCE_SYSTEM=system_identifier,
                FRAMEWORK_TEST_FENCE_TIMELINE=timeline)


def call(mode, primary_socket=primary, standby_socket=standby):
    assert run([fixture, mode], env=settings(primary_socket, standby_socket)) == "verified", mode


def wait_for(sql_query):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if sql(standby, sql_query) == "t":
            return
        time.sleep(.025)
    raise AssertionError("standby did not reach expected recovery state")


def primary_lsn():
    return sql(primary, "SELECT pg_current_wal_flush_lsn()")


def replay_stage(target):
    return sql(standby, f"""
        SELECT CASE
          WHEN NOT pg_is_in_recovery() THEN 'outside recovery'
          WHEN pg_last_wal_replay_lsn() >= '{target}'::pg_lsn THEN 'replayed'
          WHEN pg_get_wal_replay_pause_state() <> 'not paused' THEN 'replay paused'
          WHEN pg_last_wal_receive_lsn() >= '{target}'::pg_lsn THEN 'received, awaiting replay'
          WHEN EXISTS (SELECT FROM pg_stat_wal_receiver WHERE status='streaming') THEN 'awaiting receive'
          ELSE 'receiver not streaming' END
    """)


def catch_up():
    target = primary_lsn()
    # A flush can end within a later WAL record. Commit a separate fixture
    # write past the sampled position so an idle standby can replay through it.
    sql(primary, "UPDATE route_fixture_replay_barrier SET revision = revision + 1")
    deadline = time.monotonic() + 10
    stage = replay_stage(target)
    while stage != "replayed":
        if time.monotonic() >= deadline:
            raise AssertionError(f"standby catch-up timed out: {stage}")
        time.sleep(.025)
        stage = replay_stage(target)


def startup_stage():
    # Only report known startup milestones, never server messages or conninfo.
    try:
        with standby_log.open("rb") as log:
            size = log.seek(0, os.SEEK_END)
            log.seek(max(0, size - 32768))
            tail = log.read(32768)
    except OSError:
        return "no readable startup log"
    for marker, stage in (
        (b"database system is ready to accept read-only connections", "ready for reads"),
        (b"consistent recovery state reached", "consistent recovery"),
        (b"entering standby mode", "standby recovery"),
        (b"starting PostgreSQL", "postmaster started"),
    ):
        if marker in tail:
            return stage
    return "no recognized startup milestone"


def start_standby():
    started = time.monotonic()
    try:
        run([str(bindir / "pg_ctl"), "-D", str(data), "-l", str(standby_log), "-t", "60", "-w",
             "start", "-o", f"-h '' -k {standby} -p 5432 -c unix_socket_permissions=0700 -c hot_standby=on"],
            timeout=70)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        elapsed = time.monotonic() - started
        raise RuntimeError(f"Standby startup failed after {elapsed:.1f}s at {startup_stage()}") from error


def stop():
    if (data / "postmaster.pid").exists():
        run([str(bindir / "pg_ctl"), "-D", str(data), "-m", "immediate", "-t", "10", "-w", "stop"])
    assert not (standby / ".s.PGSQL.5432").exists()


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, interrupted)
standby.mkdir(mode=0o700)
sql(primary, """
    CREATE ROLE route_fixture_replicator LOGIN REPLICATION;
    CREATE ROLE route_primary_reader LOGIN;
    CREATE ROLE route_standby_reader LOGIN;
    CREATE ROLE framework_read_fence_observer NOLOGIN;
    ALTER ROLE route_primary_reader SET log_statement='all';
    ALTER ROLE route_standby_reader SET log_statement='all';
    GRANT CONNECT ON DATABASE framework_test TO route_primary_reader, route_standby_reader;
    GRANT USAGE ON SCHEMA public TO route_primary_reader, route_standby_reader;
    CREATE TABLE route_fixture_facts(id bigint PRIMARY KEY);
    CREATE TABLE route_fixture_replay_barrier(revision integer NOT NULL);
    INSERT INTO route_fixture_replay_barrier VALUES (0);
    CREATE TABLE route_guard_probe(id bigint PRIMARY KEY);
    CREATE TABLE route_hidden_probe(id bigint PRIMARY KEY);
    INSERT INTO route_guard_probe VALUES (9);
    INSERT INTO route_hidden_probe VALUES (999);
    CREATE VIEW route_tx_status AS SELECT current_setting('transaction_read_only')='on' AS read_only,
                                          pg_is_in_recovery() AS in_recovery;
    GRANT SELECT ON route_fixture_facts,route_guard_probe,route_tx_status TO route_primary_reader,route_standby_reader;
    GRANT SELECT,INSERT ON route_fixture_facts TO framework_app;
    INSERT INTO route_fixture_facts VALUES (1);
    CREATE TABLE route_fence_marker(id bigint PRIMARY KEY);
    CREATE VIEW route_fence_unsigned AS
      SELECT '-9223372036854775808'::bigint AS high_bit, '-1'::bigint AS max_bits;
    GRANT SELECT,INSERT ON route_fence_marker TO framework_app;
    GRANT SELECT ON route_fence_marker TO route_standby_reader;
    GRANT SELECT ON route_fence_unsigned TO route_primary_reader;
    REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_system() FROM PUBLIC;
    GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO framework_app,route_standby_reader;
    GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_checkpoint() TO route_standby_reader
""")
provision_fences = args.observer.read_text()


def refuse_observer_provision():
    command = [str(bindir / "psql"), "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", str(primary),
               "-p", "5432", "-U", "framework_admin", "-d", "framework_test", "-c", provision_fences]
    attempt = subprocess.run(command, capture_output=True, timeout=10)
    assert attempt.returncode != 0, "unsafe existing role could install the observer"
    assert sql(primary, """SELECT NOT pg_has_role('framework_read_fence_observer','pg_read_all_stats','MEMBER')
          AND to_regnamespace('framework_read_fence') IS NULL""") == "t"


sql(primary, "ALTER ROLE framework_read_fence_observer LOGIN")
try:
    refuse_observer_provision()
finally:
    sql(primary, "ALTER ROLE framework_read_fence_observer NOLOGIN")
sql(primary, "CREATE ROLE route_fence_unapproved NOLOGIN")
for role, member in [("framework_read_fence_observer", "route_fence_unapproved"),
                     ("route_fence_unapproved", "framework_read_fence_observer")]:
    sql(primary, f"GRANT {role} TO {member}")
    try:
        refuse_observer_provision()
    finally:
        sql(primary, f"REVOKE {role} FROM {member}")
sql(primary, "DROP ROLE route_fence_unapproved")
sql(primary, provision_fences)
sql(primary, """
    GRANT USAGE ON SCHEMA framework_read_fence TO route_standby_reader;
    GRANT EXECUTE ON FUNCTION framework_read_fence.receiver_timeline() TO route_standby_reader
""")
system_identifier, timeline = sql(primary, """
    SELECT system_identifier,(pg_catalog.pg_control_checkpoint()).timeline_id
    FROM pg_catalog.pg_control_system()
""").split("|")
system_identifier = str(int(system_identifier) & ((1 << 64) - 1))
if repository_fixture is not None:
    assert run([repository_fixture, "migrate"]) == "repository-fence-verified"
    sql(primary, """
        GRANT SELECT,INSERT,UPDATE ON public.notes TO framework_app;
        GRANT USAGE,SELECT ON SEQUENCE public.notes_id_seq TO framework_app;
        GRANT SELECT ON public.notes TO route_standby_reader
    """)
if tenant_fixture is not None:
    tenant_fence_scenario.provision(tenant_fixture, primary, sql, run)
sql(primary, "CREATE DATABASE route_other TEMPLATE framework_test", database="postgres")
sql(primary, "INSERT INTO route_fence_marker VALUES (6)", database="route_other")
try:
    # Base backup writes standby.signal and the physical receiver's socket
    # connection information. Both postmasters accept private Unix sockets only.
    run([str(bindir / "pg_basebackup"), "-D", str(data), "-h", str(primary), "-p", "5432",
         "-U", "route_fixture_replicator", "--no-password", "-R", "-X", "stream", "--checkpoint=fast"],
        timeout=60)
    start_standby()
    assert all(sql(socket, "SHOW listen_addresses") == "" for socket in (primary, standby))
    assert sql(standby, "SELECT pg_is_in_recovery()") == "t"
    assert sql(primary, "SELECT pg_is_in_recovery()") == "f"
    catch_up()
    for socket, role in [(primary, "route_primary_reader"), (standby, "route_standby_reader")]:
        assert sql(socket, """SELECT has_table_privilege('route_fixture_facts','SELECT')
            AND NOT has_table_privilege('route_fixture_facts','INSERT,UPDATE,DELETE,TRUNCATE')
            AND NOT has_schema_privilege('public','CREATE') AND NOT rolsuper AND NOT rolreplication
            FROM pg_roles WHERE rolname=current_user""", role) == "t"

    sql(standby, "SELECT pg_wal_replay_pause()")
    sql(primary, "SELECT pg_switch_wal()")
    wait_for("SELECT pg_get_wal_replay_pause_state()='paused'")
    call("paused")
    receipt_lsn = primary_lsn()
    wait_for(f"SELECT pg_last_wal_receive_lsn() >= '{receipt_lsn}'::pg_lsn")
    assert sql(standby, f"SELECT pg_last_wal_replay_lsn() < '{receipt_lsn}'::pg_lsn") == "t"
    assert replay_stage(receipt_lsn) == "replay paused"
    assert sql(standby, "SELECT count(*) FROM route_fixture_facts") == "1"
    assert sql(primary, "SELECT count(*) FROM route_fixture_facts") == "2"
    sql(standby, "SELECT pg_wal_replay_resume()")
    catch_up()
    call("caught_up")

    # The server logs show both role checks and no business statement on either
    # wrongly assigned endpoint. Logging applies only to these fixture readers.
    offsets = [(path, path.stat().st_size) for path in (primary_log, standby_log)]
    call("swapped", primary_socket=standby, standby_socket=primary)
    for path, offset in offsets:
        with path.open("rb") as log:
            log.seek(offset)
            observed = log.read()
        assert b"pg_is_in_recovery" in observed and b"route_guard_probe" not in observed

    unavailable = root / "empty-socket"
    unavailable.mkdir(mode=0o700)
    call("missing_primary", primary_socket=unavailable)
    sql(primary, "REVOKE SELECT ON route_fixture_facts FROM route_standby_reader")
    catch_up()
    call("failed_standby")

    sql(primary, "GRANT SELECT ON route_fixture_facts TO route_standby_reader")
    catch_up()
    assert sql(standby, "SELECT count(*) FROM route_fixture_facts", "route_standby_reader") == "2"

    # The query made no mutation. A lost read-only COMMIT response is a
    # database error to the caller and never causes a read on the other server.
    offset = standby_log.stat().st_size
    with owned_gate() as gate:
        gate.armed.set()
        with subprocess.Popen([fixture, "lost_ack"], stdout=subprocess.PIPE, text=True,
                              env=settings(root / "ack", standby)) as reading:
            try:
                assert gate.confirmed.wait(timeout=5)
                assert sql(primary, "SELECT count(*) FROM route_fixture_facts") == "2"
            finally:
                gate.release.set()
            out, _ = reading.communicate(timeout=8)
            assert reading.returncode == 0 and out.strip() == "verified"
    assert gate.selected == 1 and not gate.errors
    with standby_log.open("rb") as log:
        log.seek(offset)
        assert b"route_fixture_facts" not in log.read()

    assert sql(standby, """
        SELECT NOT pg_has_role(current_user,'pg_read_all_stats','USAGE')
          AND framework_read_fence.receiver_timeline() IS NOT NULL
    """, "route_standby_reader") == "t"
    call("fence_unsigned")
    wrong_identity = str(int(system_identifier) ^ 1)
    assert run([fixture, "fence_wrong_writer"], env=dict(settings(primary, standby),
        FRAMEWORK_TEST_FENCE_SYSTEM=wrong_identity)) == "verified"
    sql(primary, "ALTER ROLE framework_app SET synchronous_commit=off")
    try:
        call("fence_wrong_writer")
    finally:
        sql(primary, "ALTER ROLE framework_app RESET synchronous_commit")
    call("fence_callback_rollback")

    def write_at_ack(mode, id_value, *, forward):
        with owned_gate(forward_confirmation=forward) as gate:
            gate.armed.set()
            with subprocess.Popen([fixture, mode], stdout=subprocess.PIPE, text=True,
                    env=settings(primary, standby, writer_socket=root / "ack")) as writing:
                try:
                    assert gate.confirmed.wait(timeout=5)
                    assert sql(primary, f"SELECT id FROM route_fence_marker WHERE id={id_value}") == str(id_value)
                    if forward:
                        sql(primary, "REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_system() FROM framework_app")
                finally:
                    gate.release.set()
                out, _ = writing.communicate(timeout=8)
                assert writing.returncode == 0 and out.strip() == "verified"
        assert gate.selected == 1 and not gate.errors

    try:
        write_at_ack("fence_no_receipt", 2, forward=True)
    finally:
        sql(primary, "GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO framework_app")
    write_at_ack("fence_unknown", 3, forward=False)
    call("fence_cleanup")
    assert sql(primary, "SELECT array_agg(id ORDER BY id) FROM route_fence_marker") == "{2,3,5}"

    other_db = "route_other"
    catch_up()
    database_oid = "SELECT oid FROM pg_database WHERE datname=current_database()"
    assert sql(primary, database_oid) == sql(standby, database_oid)
    assert sql(primary, database_oid) != sql(standby, database_oid, database=other_db)
    assert sql(standby, "SELECT id FROM route_fence_marker WHERE id=6", database=other_db) == "6"
    offset = standby_log.stat().st_size
    with subprocess.Popen([fixture, "fence_other_database"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         text=True, env=settings(primary, standby, standby_database=other_db)) as wrong:
        try:
            assert select.select([wrong.stdout], [], [], 8)[0]
            assert wrong.stdout.readline().strip() == "database-fence-written"
            catch_up()
            out, _ = wrong.communicate("caught-up\n", timeout=8)
            assert wrong.returncode == 0 and out.strip() == "verified"
            with standby_log.open("rb") as log:
                log.seek(offset)
                observed = log.read()
            assert b"framework_read_fence.receiver_timeline" in observed and b"route_fence_marker" not in observed
        finally:
            if wrong.poll() is None:
                wrong.kill()
                wrong.wait(timeout=5)

    before_rename_oid = sql(primary, database_oid, database=other_db)
    rename_env = settings(primary, standby, standby_database=other_db, writer_database=other_db)
    with subprocess.Popen([fixture, "fence_database_rename"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         text=True, env=rename_env) as renaming:
        try:
            assert select.select([renaming.stdout], [], [], 8)[0]
            assert renaming.stdout.readline().strip() == "database-fence-written"
            sql(primary, "ALTER DATABASE route_other RENAME TO route_renamed", database="postgres")
            catch_up()
            assert sql(primary, database_oid, database="route_renamed") == before_rename_oid
            assert sql(standby, database_oid, database="route_renamed") == before_rename_oid
            out, _ = renaming.communicate("renamed\n", timeout=8)
            assert renaming.returncode == 0 and out.strip() == "verified"
        finally:
            if renaming.poll() is None:
                renaming.kill()
                renaming.wait(timeout=5)

    if repository_fixture is not None:
        catch_up()
        sql(standby, "SELECT pg_wal_replay_pause()")
        sql(primary, "SELECT pg_switch_wal()")
        wait_for("SELECT pg_get_wal_replay_pause_state()='paused'")
        offset = standby_log.stat().st_size
        primary_offset = primary_log.stat().st_size
        with subprocess.Popen([repository_fixture, "route"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             text=True, env=settings(primary, standby)) as repository:
            try:
                assert select.select([repository.stdout], [], [], 8)[0]
                assert repository.stdout.readline().strip() == "repository-fence-paused"
                with standby_log.open("rb") as log:
                    log.seek(offset)
                    observed = log.read()
                assert b"framework_read_fence.receiver_timeline" in observed and b'"notes"' not in observed
                with primary_log.open("rb") as log:
                    log.seek(primary_offset)
                    assert b'"notes"' not in log.read()
                assert sql(primary, "SELECT array_agg(body) FROM public.notes") == '{"committed note"}'
                assert sql(standby, "SELECT count(*) FROM public.notes") == "0"
                sql(standby, "SELECT pg_wal_replay_resume()")
                catch_up()
                out, _ = repository.communicate("resumed\n", timeout=8)
                assert repository.returncode == 0 and out.strip() == "repository-fence-verified"
                with standby_log.open("rb") as log:
                    log.seek(offset)
                    assert b'"notes"' in log.read()
                with primary_log.open("rb") as log:
                    log.seek(primary_offset)
                    assert b'"notes"' not in log.read()
            finally:
                if repository.poll() is None:
                    repository.kill()
                    repository.wait(timeout=5)

    if tenant_fixture is not None:
        tenant_fence_scenario.exercise(tenant_fixture, primary, standby, standby_log, sql,
                                       catch_up, wait_for, primary_lsn, settings(primary, standby))

    catch_up()
    sql(standby, "SELECT pg_wal_replay_pause()")
    sql(primary, "SELECT pg_switch_wal()")
    wait_for("SELECT pg_get_wal_replay_pause_state()='paused'")
    offset = standby_log.stat().st_size
    with subprocess.Popen([fixture, "fence"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, env=settings(primary, standby)) as warm:
        try:
            assert select.select([warm.stdout], [], [], 8)[0] and warm.stdout.readline().strip() == "fence-paused"
            fence_lsn = primary_lsn()
            wait_for(f"SELECT pg_last_wal_receive_lsn() >= '{fence_lsn}'::pg_lsn")
            assert sql(standby, f"SELECT pg_last_wal_replay_lsn() < '{fence_lsn}'::pg_lsn") == "t"
            with standby_log.open("rb") as log:
                log.seek(offset)
                observed = log.read()
            assert b"framework_read_fence.receiver_timeline" in observed
            assert b"route_fence_marker" not in observed
            sql(standby, "SELECT pg_wal_replay_resume()")
            catch_up()
            warm.stdin.write("resumed\n")
            warm.stdin.flush()
            assert select.select([warm.stdout], [], [], 8)[0] and warm.stdout.readline().strip() == "fence-replayed"
            offset = standby_log.stat().st_size
            run([str(bindir / "pg_ctl"), "-D", str(data), "-t", "10", "-w", "promote"])
            assert sql(standby, "SELECT NOT pg_is_in_recovery()") == "t"
            out, _ = warm.communicate("promoted\n", timeout=8)
            assert warm.returncode == 0 and out.strip() == "verified"
            with standby_log.open("rb") as log:
                log.seek(offset)
                observed = log.read()
            assert b"pg_is_in_recovery" in observed and b"route_fence_marker" not in observed
        finally:
            if warm.poll() is None:
                warm.kill()
                warm.wait(timeout=5)
    stop()
    call("failed_standby")
finally:
    stop()
print("Physical standby routing, confirmed write fences, paused replay, promotion and uncertain acknowledgments verified")
