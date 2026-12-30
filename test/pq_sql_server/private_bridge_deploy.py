"""Exercise the staged private standby deployment command on owned PostgreSQL."""
import json
import re
import select
import subprocess
import time
from types import SimpleNamespace

from fixture_evidence import witness
from private_bridge_fence import WRITER, WRITER_SOCKET
from private_standby_sql import APP, DNS, ROLE, STANDBY


PRIMARY_READER = "fw_deploy_primary_reader"
OPERATION = "qualify-private-standby"
LIVE_MODE = "--authorized-private-standby-read-only"
VIEW = 'FROM "public"."fw_deploy_route_status_v2"'
TCP_RECEIPT = f"connection received: host={APP}"
# Callables given each parsed result before it is compared (the container-hosts run validates
# every output against docs/pq-postgres-private-standby-output-v1.schema.json and records it).
RESULT_OBSERVERS = []


def provision_deploy(sql, install, reader):
    install("deploy_fixture.sql")
    install("deploy_fixture_v2.sql")
    sql(f"""
      CREATE ROLE {PRIMARY_READER} LOGIN;
      REVOKE TEMP ON DATABASE postgres FROM PUBLIC;
      GRANT CONNECT ON DATABASE postgres TO {PRIMARY_READER};
      GRANT USAGE ON SCHEMA public, framework_read_fence TO {PRIMARY_READER}, {reader};
      GRANT SELECT(id,witness) ON public.fw_deploy_marker TO {PRIMARY_READER}, {reader};
      GRANT SELECT ON public.fw_deploy_route_status_v2 TO {PRIMARY_READER}, {reader};
      GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system(),
        pg_catalog.pg_control_checkpoint(), framework_read_fence.receiver_timeline()
        TO {PRIMARY_READER}, {reader};
      CREATE TABLE public.fw_deploy_replay_barrier(revision integer NOT NULL);
      INSERT INTO public.fw_deploy_replay_barrier VALUES (0);
    """)


def assert_result(completed, *, stage=None, phase=None):
    expected = {"schema_version": 1, "operation": OPERATION, "ok": stage is None}
    if stage is None:
        expected["phase"] = phase
        status, channel, other = 0, completed.stdout, completed.stderr
    else:
        expected["stage"] = stage
        status, channel, other = 2, completed.stderr, completed.stdout
    # Do not expose an unexpected diagnostic or any input on failure.
    assert completed.returncode == status and other == b"", f"unexpected CLI result for {stage or phase}"
    assert len(channel) < 256 and channel.endswith(b"\n") and channel.count(b"\n") == 1
    try:
        result = json.loads(channel)
    except ValueError:
        raise AssertionError("deployment probe returned invalid JSON") from None
    for observe in RESULT_OBSERVERS:
        observe(result)
    assert result == expected, f"incorrect result or unexpected fields for {stage or phase}"
    return result


def deploy_checks(*, app, primary, primary_socket, admin_passfile,
                  docker_target, docker_env, stage, pg, port,
                  primary_sql, standby_sql, primary_log, standby_log,
                  exec_in, system, timeline, await_value, pins, candidate,
                  reader_socket, enrollment):
    bundle, digest = candidate
    fields = dict(standby_host="2" * 32, app_host="3" * 32, standby_address=STANDBY,
                  app_address=APP, port=5432, system_identifier=system, server_dns=DNS,
                  server_ca_spki=pins[0], reader_role=ROLE, database="postgres",
                  reader_cn="qualification-replica", reader_ca_spki=pins[1], evidence="e" * 96,
                  expected=enrollment, helper=stage / "lib/framework-db-pq/framework-pq-transport-helper",
                  standby_directory=reader_socket, standby_bundle=bundle, standby_sequence=1,
                  standby_floor=0, standby_sha384=digest, primary_socket=WRITER_SOCKET,
                  primary_port=port, primary_role=PRIMARY_READER, timeline=timeline,
                  database_oid=primary_sql("SELECT oid FROM pg_database WHERE datname=current_database()"),
                  phase="paused", fence="0/1")
    assert fields["database_oid"].isdecimal()
    command = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", app,
               "env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
               str(stage / "bin/framework-pq-deployment-probe"), LIVE_MODE]

    def invoke(*, refused=None, **options):
        payload = "".join(f"{key}={value}\n" for key, value in (fields | options).items()).encode("ascii")
        result = subprocess.run(command, input=payload, capture_output=True, timeout=25, env=docker_env)
        return assert_result(result, stage=refused, phase=options.get("phase", fields["phase"]))

    def read_count(content):
        return sum(VIEW in line for line in content.splitlines())

    def stats():
        primary = primary_log()
        standby = standby_log()
        return (primary.count("connection received: host=[local]"), standby.count(TCP_RECEIPT),
                read_count(primary), read_count(standby))

    def assert_clean(*, active_standby):
        await_value(lambda: primary_sql(f"SELECT count(*) FROM pg_stat_activity WHERE usename='{PRIMARY_READER}'") == "0",
                    "deployment primary backend remained active", seconds=3)
        if active_standby:
            await_value(lambda: standby_sql(f"SELECT count(*) FROM pg_stat_activity WHERE usename='{ROLE}'") == "0",
                        "deployment standby backend remained active", seconds=3)
        assert exec_in(app, "ls", "-A", reader_socket) == ""
        # No current process owns a native helper session under the app namespace.
        assert exec_in(app, "python3", "-B", "-c", """
from pathlib import Path
for command in Path('/proc').glob('[0-9]*/cmdline'):
    try:
        executable = command.read_bytes().split(b'\\0')[0]
    except (FileNotFoundError, PermissionError, ProcessLookupError):
        continue
    assert not executable.endswith(b'/framework-pq-transport-helper')
""") == ""

    def before_stream():
        before = stats()
        wrong = invoke(refused="configuration", expected="0" * 96)
        after = stats()
        assert after == before, "wrong approval began a database connection"
        witness("wrong approval", stage=wrong["stage"], connections=(after[0] - before[0]) + (after[1] - before[1]),
                reads=(after[2] - before[2]) + (after[3] - before[3]))
        start = time.monotonic()
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=docker_env) as cli:
            try:
                # Keep the incomplete input pipe open. No PostgreSQL statement
                # or lock timeout can explain this deadline.
                cli.stdin.write(b"standby_host=")
                cli.stdin.flush()
                cli.wait(timeout=25)
                assert_result(subprocess.CompletedProcess(
                    command, cli.returncode, cli.stdout.read(257), cli.stderr.read(257)), stage="deadline")
            finally:
                if cli.poll() is None:
                    cli.kill()
                    cli.wait(timeout=5)
        elapsed = time.monotonic() - start
        assert 14 <= elapsed, "CLI returned before the active-I/O deadline"
        assert elapsed <= 21, "CLI exceeded the overall deadline plus Docker launch allowance"
        assert stats() == before, "input deadline opened a database connection"
        assert_clean(active_standby=False)

    def locked_query(fence):
        lock_command = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", primary,
                        "env", f"PGPASSFILE={admin_passfile}", str(pg / "psql"), "-XqAtw",
                        "-v", "ON_ERROR_STOP=1", "-h", str(primary_socket), "-p", str(port),
                        "-U", "fw_admin", "-d", "postgres"]
        with subprocess.Popen(lock_command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=docker_env) as lock:
            try:
                lock.stdin.write(b"BEGIN; LOCK TABLE public.fw_deploy_marker IN ACCESS EXCLUSIVE MODE;\n"
                                 b"SELECT 'locked';\n")
                lock.stdin.flush()
                assert select.select([lock.stdout], [], [], 5)[0] and lock.stdout.readline() == b"locked\n"
                before = len(primary_log())
                standby_receipts = stats()[1]
                invoke(refused="primary_observation", fence=fence)
                observed = primary_log()[before:]
                assert VIEW in observed, "primary query did not begin"
                assert re.search(rf"(?m)^\S+ (55P03|57014) {PRIMARY_READER} .*timeout", observed), (
                    "PostgreSQL did not witness a lock or statement timeout")
                assert stats()[1] == standby_receipts, "primary timeout dialed standby"
                assert_clean(active_standby=True)
                assert lock.communicate(b"ROLLBACK;\n", timeout=5) == (b"", b"")
                assert lock.returncode == 0
            finally:
                if lock.poll() is None:
                    lock.kill()
                    lock.wait(timeout=5)

    def during_stream():
        paused = False
        try:
            standby_sql("SELECT pg_wal_replay_pause()")
            paused = True
            await_value(lambda: standby_sql("SELECT pg_get_wal_replay_pause_state()") == "paused",
                        "deployment replay was not paused")
            replay = standby_sql("SELECT pg_last_wal_replay_lsn()")
            primary_sql("INSERT INTO public.fw_deploy_marker(id) VALUES (2)")
            fence = primary_sql("SELECT pg_current_wal_flush_lsn()")
            assert re.fullmatch("[0-9A-F]+/[0-9A-F]+", fence)
            primary_sql("UPDATE public.fw_deploy_replay_barrier SET revision = revision + 1")
            await_value(lambda: standby_sql(f"SELECT pg_last_wal_receive_lsn() >= '{fence}'::pg_lsn") == "t",
                        "deployment fence was not received")
            assert standby_sql("SELECT pg_last_wal_replay_lsn()") == replay
            marker_visible = "SELECT EXISTS (SELECT FROM public.fw_deploy_marker WHERE id=2)"
            assert primary_sql(marker_visible) == "t" and standby_sql(marker_visible) == "f"

            primary_sql(f"GRANT UPDATE(witness) ON public.fw_deploy_marker TO {PRIMARY_READER}")
            before = stats()
            try:
                invoke(refused="primary_observation", fence=fence)
                observed = stats()
                assert observed[0] > before[0] and observed[1] == before[1]
            finally:
                primary_sql(f"REVOKE UPDATE(witness) ON public.fw_deploy_marker FROM {PRIMARY_READER}")

            before = stats()
            wrong_role = invoke(refused="primary_observation", fence=fence, primary_role=WRITER)
            assert stats()[1] == before[1], "wrong primary identity dialed standby"
            other_oid = str(int(fields["database_oid"]) + 1)
            wrong_oid = invoke(refused="primary_observation", fence=fence, database_oid=other_oid)
            assert stats()[1] == before[1], "wrong database identity dialed standby"
            witness("wrong role or database OID", role_stage=wrong_role["stage"], oid_stage=wrong_oid["stage"],
                    standby_dials=stats()[1] - before[1], standby_reads=stats()[3] - before[3])

            before = stats()
            invoke(refused="standby_observation", fence=fence, phase="caught_up")
            refused = stats()
            assert refused[1] > before[1], "lag control did not dial v5"
            assert refused[2:] == (before[2] + 1, before[3] + 1), "lag control queried a fallback source"
            locked_query(fence)
            invoke(fence=fence)
            standby_sql("SELECT pg_wal_replay_resume()")
            paused = False
            await_value(lambda: standby_sql(f"""SELECT pg_last_wal_replay_lsn() >= '{fence}'::pg_lsn
                       AND pg_get_wal_replay_pause_state() = 'not paused'""") == "t",
                        "deployment fence did not replay")
            assert standby_sql(marker_visible) == "t"
            before = stats()
            invoke(fence=fence, phase="caught_up")
            assert stats()[2:] == (before[2] + 1, before[3] + 1)
            assert_clean(active_standby=True)
        finally:
            if paused:
                standby_sql("SELECT pg_wal_replay_resume()")

    return SimpleNamespace(before_stream=before_stream, during_stream=during_stream)
