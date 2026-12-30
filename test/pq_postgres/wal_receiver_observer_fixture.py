"""Owned PG19 probe for the walreceiver's SQL visibility before streaming."""
from contextlib import contextmanager
import re
import socket
import subprocess

from wal_floor_authority import floor_authority
from wal_stream_fixture import ROLE, until


DATABASE = "fw_wal_observer_db"
LOGIN = "fw_wal_observer"


def provision(sql, pg, call, local, port, env, schema):
    sql("CREATE ROLE fw_wal_observer LOGIN")
    sql("CREATE DATABASE fw_wal_observer_db")
    sql("""REVOKE ALL ON DATABASE fw_wal_observer_db FROM PUBLIC;
        GRANT CONNECT ON DATABASE fw_wal_observer_db TO fw_wal_observer;
        ALTER ROLE fw_wal_observer IN DATABASE fw_wal_observer_db SET default_transaction_read_only=on""")
    command = [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", local, "-p", str(port),
               "-U", "fw_admin", "-d", DATABASE, "-f", schema]
    sql("GRANT pg_read_all_stats TO fw_wal_observer WITH INHERIT FALSE, SET TRUE")
    try:
        refused = subprocess.run(command, env=env, capture_output=True, text=True, timeout=5)
        if (not refused.returncode
                or "standby observer requires a dedicated login without role memberships" not in refused.stderr):
            raise RuntimeError("Observer provisioning did not refuse a login with delegable statistics access")
    finally:
        sql("REVOKE pg_read_all_stats FROM fw_wal_observer")
    call(command)
    # Allow the intended login on the primary only for the recovery negative.
    # The standby fixture independently installs its own equally narrow rule.
    with (local.parent / "db/pg_hba.conf").open("a") as hba:
        hba.write("local fw_wal_observer_db fw_wal_observer trust\n")


def startup_fields(authority, work, local_relay, physical_bundle, digest, sql_bundle,
                   sql_digest, system, timeline, *, retries):
    return dict(version=2, sql_role="fw_sql", physical_role=ROLE,
                observer_directory=work / "standby-local", observer_database=DATABASE,
                observer_login=LOGIN, sql_sequence=6, sql_bundle=sql_bundle, sql_sha384=sql_digest,
                physical_sequence=7, physical_bundle=physical_bundle, physical_sha384=digest,
                authority_directory=authority.socket, authority_login="fw_floor_reader",
                authority_database="fw_wal_policy", receiver_directory=local_relay,
                system_identifier=system, timeline=timeline, endpoint_key="tested_primary",
                retry_count=retries, retry_initial_ms=200, retry_maximum_ms=200)


def write_config(config, fields):
    config.write_text("".join(f"{name}={value}\n" for name, value in fields.items()))
    config.chmod(0o600)


def scenario(owner, physical_bundle, digest, sql_bundle, sql_digest):
    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, ROLE) as authority:
            endpoint = local_relay / ".s.PGSQL.5432"
            # Give the primary's private test socket the observer's fixed Unix
            # port spelling without changing the randomly assigned TCP port.
            primary_socket = work / "local"
            if port != 5432:
                (primary_socket / ".s.PGSQL.5432").symlink_to(f".s.PGSQL.{port}")
            config = work / "observer-owner.conf"
            fields = startup_fields(authority, work, local_relay, physical_bundle, digest,
                                    sql_bundle, sql_digest, system, timeline, retries=0)

            def observer_sql(statement, *, login=LOGIN, database=DATABASE, primary=False):
                directory = primary_socket if primary else work / "standby-local"
                return subprocess.run(
                    [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", directory, "-p", "5432",
                     "-U", login, "-d", database, "-c", statement],
                    cwd=work, env=env, capture_output=True, text=True, timeout=5)

            def observer_value(statement, *, primary=False):
                result = observer_sql(statement, primary=primary)
                if result.returncode:
                    raise RuntimeError("Restricted observer SQL control failed")
                return result.stdout.strip()

            def observed():
                result = observer_sql("""SELECT pid || ':' || (status IS NULL)::text
                    FROM pg_catalog.pg_stat_wal_receiver
                    WHERE pg_catalog.pg_is_in_recovery() AND current_setting('transaction_read_only')='on'""")
                return result.stdout.strip() if result.returncode == 0 else None

            @contextmanager
            def session(listener):
                write_config(config, fields)
                accepted, _ = listener.accept()
                with accepted, config.open("rb") as source:
                    # At this point we own the accepted descriptor but have
                    # sent the standby zero bytes of PostgreSQL startup reply.
                    value = until(observed, "Observer could not see the connecting receiver")
                    match = re.fullmatch(r"([1-9][0-9]*):true", value)
                    if not match:
                        raise RuntimeError("Restricted observer did not see PID-only metadata")
                    receiver = match[1]
                    if standby_sql("SELECT pid || ':' || status FROM pg_stat_wal_receiver") != receiver + ":connecting":
                        raise RuntimeError("Privileged witness did not see the same receiver connecting")
                    if not replication_empty():
                        raise RuntimeError("Primary had an active sender before socket admission")
                    child = subprocess.Popen([owner, "--serve-observed"], cwd=work, env=env,
                                             stdin=source, stdout=accepted, stderr=subprocess.PIPE)
                try:
                    yield receiver
                finally:
                    child.terminate()
                    try:
                        _, error = child.communicate(timeout=6)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.communicate(timeout=4)
                        raise
                    if child.returncode != 0 or error != b"wal_session stopped\n":
                        raise RuntimeError(f"Observed receiver did not authorize the real socket: {error!r}")

            def refuse_observer(listener, changed, expected, *, command=("--serve-observed",),
                                existing_sender=False):
                write_config(config, fields | changed)
                if existing_sender != (not replication_empty()):
                    raise RuntimeError("Unexpected primary sender state before observer refusal")
                log = work / "server.log"
                receipts = log.read_bytes().count(b"connection received: host=127.0.0.1")
                accepted, _ = listener.accept()
                with accepted, config.open("rb") as source:
                    result = subprocess.run([owner, *command], cwd=work, env=env,
                                            stdin=source, stdout=accepted, stderr=subprocess.PIPE,
                                            timeout=6)
                if ((result.returncode, result.stderr) != (1, f"wal_session {expected}\n".encode())
                        or log.read_bytes().count(b"connection received: host=127.0.0.1") != receipts
                        or existing_sender != (not replication_empty())):
                    raise RuntimeError(f"Observer refusal did not report {expected}: {result.stderr!r}")

            def refuse_other_peer(listener, expected):
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as other_peer:
                    other_peer.connect(str(endpoint))
                    refuse_observer(listener, {}, expected, existing_sender=True)

            scope_count = "SELECT count(*) FROM public.fw_wal_receiver_identity"
            visible_pid = "SELECT pid FROM pg_catalog.pg_stat_get_wal_receiver()"
            actual_oid = "SELECT oid FROM pg_catalog.pg_roles WHERE rolname=session_user"
            stats_role = """SELECT pg_has_role(session_user,'pg_read_all_stats','USAGE')::text ||
                                     ':' || pg_has_role(session_user,'pg_read_all_stats','SET')::text"""

            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(str(endpoint))
                listener.listen(1)
                listener.settimeout(15)
                try:
                    call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
                    with session(listener) as first:
                        initial = until(active_replication, "Observed initial PID did not pass kernel binding")
                        fence = committed(2, "first SQL-observed receiver")
                        until(lambda: sent_replayed(fence), "Initial SQL-observed receiver did not replay")
                        # Direct EXECUTE can expose a record, so assert that every
                        # field other than PID is redacted while the privileged
                        # witness sees real metadata for this same live receiver.
                        privileged = standby_sql("""SELECT pid || ':' || status || ':' ||
                            (conninfo IS NOT NULL AND sender_host IS NOT NULL)::text
                            FROM pg_catalog.pg_stat_get_wal_receiver()""")
                        redacted = observer_value("""SELECT receiver.pid || ':' ||
                            (NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_each(
                                pg_catalog.to_jsonb(receiver) - 'pid'
                            ) AS details WHERE details.value <> 'null'::jsonb))::text
                            FROM pg_catalog.pg_stat_get_wal_receiver() AS receiver""")
                        if privileged != first + ":streaming:true" or redacted != first + ":true":
                            raise RuntimeError("Direct observer statistics exposed details or had no live witness")
                        if observer_value("SELECT pid FROM public.fw_wal_receiver_identity") != first:
                            raise RuntimeError("There was no valid observed PID for the wrong-socket test")
                        refuse_other_peer(listener, "relay_refused")
                    until(replication_empty, "The initial sender did not stop")
                    if observer_value("""SELECT pg_is_in_recovery()::text || ':' ||
                        current_setting('transaction_read_only') || ':' ||
                        (SELECT count(*) FROM public.fw_wal_receiver_identity)""", primary=True) != "false:on:0":
                        raise RuntimeError("Observer login did not reach a read-only non-recovery primary")
                    refuse_observer(listener, {"observer_directory": work / "local"}, "observer_binding_missing")
                    refuse_observer(listener, {}, "observer_required", command=("--serve-one", "2"))
                    refuse_observer(listener, {"system_identifier": other}, "observer_binding_missing")
                    missing = work / "unavailable-observer"
                    missing.mkdir(mode=0o700)
                    refuse_observer(listener, {"observer_directory": missing}, "observer_unavailable")

                    fence = committed(3, "fresh SQL-observed receiver")
                    with session(listener) as second:
                        if second == first or until(active_replication, "Fresh PID did not authenticate") == initial:
                            raise RuntimeError("Did not observe fresh receiver and sender processes")
                        until(lambda: sent_replayed(fence), "Fresh SQL-observed receiver did not replay")
                        primary_sql("GRANT pg_read_all_stats TO fw_wal_observer WITH INHERIT FALSE, SET TRUE")
                        try:
                            until(lambda: observer_value(stats_role) == "false:true",
                                  "Standby did not replay the SET-only role grant")
                            if observer_value(visible_pid) != second or observer_value(scope_count) != "0":
                                raise RuntimeError("SET-only role could still obtain an observer admission")
                            refuse_other_peer(listener, "observer_binding_missing")
                        finally:
                            primary_sql("REVOKE pg_read_all_stats FROM fw_wal_observer")
                        until(lambda: observer_value(stats_role) == "false:false",
                              "Standby did not replay statistics role revocation")
                        if observer_value("SELECT pid FROM public.fw_wal_receiver_identity") != second:
                            raise RuntimeError("Observer did not recover after role revocation")
                        original_oid = observer_value(actual_oid)
                        call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", work / "local",
                              "-p", str(port), "-U", "fw_admin", "-d", DATABASE, "-c", """
                            DROP OWNED BY fw_wal_observer;
                            DROP ROLE fw_wal_observer;
                            CREATE ROLE fw_wal_observer LOGIN;
                            GRANT CONNECT ON DATABASE fw_wal_observer_db TO fw_wal_observer;
                            ALTER ROLE fw_wal_observer IN DATABASE fw_wal_observer_db
                                SET default_transaction_read_only=on;
                            GRANT USAGE ON SCHEMA public TO fw_wal_observer;
                            GRANT SELECT ON public.fw_wal_observer_scope, public.fw_wal_receiver_identity
                                TO fw_wal_observer;
                            GRANT SELECT(pid,status) ON pg_catalog.pg_stat_wal_receiver TO fw_wal_observer;
                            GRANT EXECUTE ON FUNCTION pg_catalog.pg_stat_get_wal_receiver() TO fw_wal_observer
                            """])
                        until(lambda: observer_value(actual_oid) != original_oid,
                              "Observer login OID replacement did not replay")
                        if observer_value(visible_pid) != second or observer_value(scope_count) != "0":
                            raise RuntimeError("Same-name observer with restored grants inherited the old OID binding")
                    until(replication_empty, "Replacement sender did not stop")

                    # Direct inspection grants only PID/status from this
                    # observer database. No runtime app login or primary
                    # database is reachable through the observer fixture.
                    for check, description in (
                        (observer_sql("SELECT conninfo FROM pg_catalog.pg_stat_wal_receiver"), "receiver connection details"),
                        (observer_sql("SELECT system_identifier FROM pg_catalog.pg_control_system()"), "control system metadata"),
                        (observer_sql("SELECT * FROM public.fw_wal_marker", database="postgres"), "separate fixture database"),
                        (observer_sql("SELECT * FROM public.fw_wal_receiver_identity", login="fw_wal_receiver"), "observer data under replication login"),
                    ):
                        if not check.returncode:
                            raise RuntimeError(f"Observer scope unexpectedly admitted {description}")

                    refuse_observer(listener, {}, "observer_binding_missing")
                finally:
                    if (standby / "postmaster.pid").exists():
                        call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)
                    endpoint.unlink(missing_ok=True)
            print("Restricted SQL exposed both connecting WAL receiver PIDs before startup reply, "
                  "and the installed owner matched each to its kernel peer and replayed WAL.", flush=True)
    return exercise
