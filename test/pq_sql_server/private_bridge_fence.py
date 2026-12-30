"""Drive one process-local fence through a private wire standby read."""
import json
import select
import subprocess


WRITER = "fw_fence_writer"
WRITER_SOCKET = "/fence-writer"
BUSINESS_QUERY = 'FROM "public"."fw_fence_marker"'


def provision(primary_sql, install_observer, reader):
    primary_sql(f"""
      CREATE ROLE {WRITER} LOGIN;
      CREATE ROLE framework_read_fence_observer NOLOGIN INHERIT;
      CREATE TABLE public.fw_fence_marker(id bigint PRIMARY KEY, body text NOT NULL);
      GRANT CONNECT ON DATABASE postgres TO {WRITER};
      GRANT USAGE ON SCHEMA public TO {WRITER};
      GRANT INSERT(id,body), SELECT(id) ON public.fw_fence_marker TO {WRITER};
      GRANT SELECT(id,body) ON public.fw_fence_marker TO {reader};
    """)
    install_observer()
    primary_sql(f"""
      GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO {WRITER}, {reader};
      GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_checkpoint() TO {reader};
      GRANT USAGE ON SCHEMA framework_read_fence TO {reader};
      GRANT EXECUTE ON FUNCTION framework_read_fence.receiver_timeline() TO {reader};
    """)


def protect_admin(exec_in, primary, pg, primary_socket, port, passfile):
    # The generated fixture secret and verifier setup stay inside the primary
    # namespace. In particular neither crosses in the cold seed.
    exec_in(primary, "python3", "-B", "-c", """
import os
import secrets
import subprocess
import sys
pg, socket, port, passfile = sys.argv[1:]
secret = secrets.token_hex(32)
command = [pg, "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", socket, "-p", port, "-U", "fw_admin", "-d", "postgres"]
sql = "SET password_encryption='scram-sha-256'; ALTER ROLE fw_admin PASSWORD '" + secret + "';"
subprocess.run(command, input=sql, text=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
               check=True, timeout=8)
with os.fdopen(os.open(passfile, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as output:
    output.write("*:" + port + ":*:fw_admin:" + secret + "\\n")
""", pg / "psql", primary_socket, port, passfile)


def check_writer_socket(*, port, app, exec_in, run, passfile, primary_sql, log_reads, deploy_reader=None,
                        local_peers=()):
    exec_in(app, "test", "!", "-e", passfile, root=True)
    exec_in(app, "test", "-S", f"{WRITER_SOCKET}/.s.PGSQL.{port}")
    names = exec_in(app, "ls", "-A", WRITER_SOCKET).splitlines()
    assert set(names) == {f".s.PGSQL.{port}", f".s.PGSQL.{port}.lock"}
    rules = json.loads(primary_sql("""SELECT json_agg(json_build_array(database,user_name,auth_method,options,error)
      ORDER BY rule_number) FROM pg_hba_file_rules WHERE type='local'"""))
    expected_rules = [
        [["replication"], ["all"], "reject", None, None],
        [["all"], ["fw_admin"], "scram-sha-256", None, None],
        [["postgres"], [WRITER], "peer", ["map=fw_fence_writer"], None],
    ]
    if deploy_reader:
        expected_rules.append([["postgres"], [deploy_reader], "peer", ["map=fw_deploy_reader"], None])
    expected_rules += [[["postgres"], [role], "peer", [f"map={name}"], None] for role, name in local_peers]
    assert rules == [*expected_rules, [["all"], ["all"], "reject", None, None]]
    try:
        exec_in(app, "touch", f"{WRITER_SOCKET}/unapproved")
    except subprocess.CalledProcessError:
        pass
    else:
        raise AssertionError("app can mutate the exported socket directory")

    def query(role, statement, *, replication=False):
        dsn = f"host={WRITER_SOCKET} port={port} dbname=postgres user={role}"
        if replication:
            dsn += " replication=true"
        return run(app, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-d", dsn, "-c", statement).strip()

    assert query(WRITER, """SELECT session_user = 'fw_fence_writer'
        AND has_column_privilege(session_user, 'public.fw_fence_marker', 'id', 'INSERT')
        AND NOT has_column_privilege(session_user, 'public.fw_fence_marker', 'body', 'SELECT')
        AND NOT has_table_privilege(session_user, 'public.fw_fence_marker', 'UPDATE,DELETE')""") == "t"

    before = log_reads()
    for role in ("fw_admin", "fw_guard_reader", "fw_wal_observer", "fw_wal_receiver",
                 "qualification_replica", "unapproved_replica", "framework_read_fence_observer"):
        try:
            query(role, "SELECT 1")
        except subprocess.CalledProcessError:
            pass
        else:
            raise AssertionError(f"unapproved primary socket role: {role}")
    replication_roles = ["fw_admin", WRITER, "fw_wal_receiver"]
    if deploy_reader:
        replication_roles.append(deploy_reader)
    for role in replication_roles:
        try:
            query(role, "IDENTIFY_SYSTEM", replication=True)
        except subprocess.CalledProcessError:
            pass
        else:
            raise AssertionError(f"unapproved primary socket replication: {role}")
    assert log_reads() == before


def qualify_fence(*, app, docker_target, docker_env, stage, writer_port, writer_passfile, system, timeline,
                  pins, candidate, reader_socket, exec_in, run, primary_sql, standby_sql,
                  primary_log, standby_log, await_value, deploy_reader=None, local_peers=()):
    def log_reads():
        return primary_log().count(BUSINESS_QUERY), standby_log().count(BUSINESS_QUERY)

    check_writer_socket(port=writer_port, app=app, exec_in=exec_in, run=run,
                        passfile=writer_passfile, primary_sql=primary_sql, log_reads=log_reads, deploy_reader=deploy_reader,
                        local_peers=local_peers)
    assert primary_sql("SELECT current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'") == "t"
    assert standby_sql("SELECT framework_read_fence.receiver_timeline()") == timeline
    # The primary's older guard has no v5 identity setting. Even a matching
    # role default for the custom setting cannot stand in for internal evidence.
    assert system.isascii() and system.isdecimal()
    primary_sql(f"ALTER ROLE {WRITER} SET framework_pq.standby_system_identifier='{system}'")
    impostor = run(app, "psql", "-X", "-A", "-t", "-h", WRITER_SOCKET, "-p", str(writer_port),
                   "-U", WRITER, "-d", "postgres", "-c",
                   "SELECT pg_catalog.current_setting('framework_pq.standby_system_identifier',true)",
                   timeout=10).strip()
    assert impostor == system
    probe = stage / "libexec/private-standby-fence-probe"
    helper = stage / "lib/framework-db-pq/framework-pq-transport-helper"
    command = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", app,
               "env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
               probe, system, timeline, *pins, *candidate, helper, reader_socket, WRITER_SOCKET]

    def receive(child, wanted):
        assert select.select([child.stdout], [], [], 8)[0]
        assert child.stdout.readline() == wanted + b"\n"

    def send(child, instruction):
        child.stdin.write(instruction + b"\n")
        child.stdin.flush()

    with subprocess.Popen(list(map(str, command)), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=docker_env) as client:
        paused = False
        try:
            receive(client, b"fence-ready")
            standby_sql("SELECT pg_wal_replay_pause()")
            paused = True
            await_value(lambda: standby_sql("SELECT pg_get_wal_replay_pause_state()") == "paused",
                        "fixture replay was not paused")
            original_replay = standby_sql("SELECT pg_last_wal_replay_lsn()")
            assert original_replay
            before = log_reads()
            send(client, b"write")
            receive(client, b"fence-written")
            flush = primary_sql("SELECT pg_current_wal_flush_lsn()")
            assert flush and all(ch in "0123456789ABCDEF/" for ch in flush)
            await_value(lambda: standby_sql(f"""SELECT pg_last_wal_receive_lsn() >= '{flush}'::pg_lsn
                        AND pg_get_wal_replay_pause_state()='paused'""") == "t",
                        "paused standby did not receive the confirmed write")
            assert standby_sql("SELECT pg_last_wal_replay_lsn()") == original_replay
            send(client, b"read-lag")
            receive(client, b"fence-lag")
            assert log_reads() == before, "a fenced business read ran during lag"
            standby_sql("SELECT pg_wal_replay_resume()")
            paused = False
            await_value(lambda: standby_sql(f"""SELECT pg_last_wal_replay_lsn() >= '{flush}'::pg_lsn
                        AND pg_get_wal_replay_pause_state()='not paused'""") == "t",
                        "resumed standby did not replay the confirmed write")
            send(client, b"read-caught-up")
            assert client.communicate(timeout=8) == (b"fence-caught-up\n", b"")
            assert client.returncode == 0
            assert log_reads() == (before[0], before[1] + 2), "unexpected fenced or ordinary routed business lookups"
        finally:
            try:
                if paused:
                    standby_sql("SELECT pg_wal_replay_resume()")
            finally:
                if client.poll() is None:
                    client.kill()
                    client.communicate(timeout=5)
