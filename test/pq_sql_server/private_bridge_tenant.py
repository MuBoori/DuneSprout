"""Exercise the installed opaque tenant reader with a v5-authenticated backend."""
import select
import re
import subprocess

from fixture_evidence import witness
from private_bridge_fence import WRITER_SOCKET

READER = "qualification_replica"
LOOKUP = 'FROM "public"."demo_tenant_notes"'


def qualify_tenant(*, app, docker_target, docker_env, stage, system, timeline, pins, candidate,
                   reader_socket, exec_in, primary_sql, standby_sql, primary_log, standby_log,
                   await_value, retained=None, migrate=None):
    """`migrate`, when given, runs the tenant schema (the application migration) instead of the
    admin channel; the fixture's own grants and rows still use `primary_sql`."""
    probe = stage / "libexec/private-tenant-standby-probe"
    helper = stage / "lib/framework-db-pq/framework-pq-transport-helper"
    setup = exec_in(app, "env", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib", probe, "schema")
    if migrate is not None:
        migrate(setup)
        setup = ""
    primary_sql(setup + f"""
        REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_system() FROM PUBLIC, {READER};
        REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_checkpoint() FROM PUBLIC;
        GRANT SELECT (login_name,login_oid,tenant_id,active) ON public.fw_tenant_bindings TO {READER};
        GRANT SELECT (id,tenant_id,note_key,body) ON public.demo_tenant_notes TO {READER};
        INSERT INTO public.fw_tenants DEFAULT VALUES;
        INSERT INTO public.fw_tenants DEFAULT VALUES;
        INSERT INTO public.fw_tenant_bindings(login_name,login_oid,tenant_id,active,lock_slot)
        SELECT rolname,oid::bigint,1,true,0 FROM pg_catalog.pg_roles
        WHERE rolname IN ('fw_fence_writer','{READER}');
        INSERT INTO public.demo_tenant_notes(tenant_id,note_key,body) VALUES (2,'foreign','foreign control');
    """)
    reader_oid = primary_sql(f"SELECT oid FROM pg_catalog.pg_roles WHERE rolname='{READER}'")
    assert reader_oid.isascii() and reader_oid.isdecimal()
    assert primary_sql("SELECT tenant_id FROM public.demo_tenant_notes WHERE id=1") == "2"

    def flush_position():
        position = primary_sql("SELECT pg_current_wal_flush_lsn()")
        assert position and all(ch in "0123456789ABCDEF/" for ch in position)
        return position

    def replay(position):
        await_value(lambda: standby_sql(f"""SELECT pg_last_wal_replay_lsn() >= '{position}'::pg_lsn
             AND pg_get_wal_replay_pause_state()='not paused'""") == "t",
                    "tenant standby did not replay the required position")

    replay(flush_position())
    assert standby_sql(f"""SELECT NOT has_function_privilege('{READER}', 'pg_catalog.pg_control_system()', 'EXECUTE')
        AND has_function_privilege('{READER}', 'pg_catalog.pg_control_checkpoint()', 'EXECUTE')
        AND NOT has_table_privilege('{READER}', 'public.demo_tenant_notes', 'SELECT')
        AND NOT has_any_column_privilege('{READER}', 'public.demo_tenant_notes', 'UPDATE')""") == "t"
    command = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", app,
               "env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
               probe, system, timeline, reader_oid, *pins, *candidate, helper, reader_socket, WRITER_SOCKET]

    def counts():
        return primary_log().count(LOOKUP), standby_log().count(LOOKUP)

    with subprocess.Popen(list(map(str, command)), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=docker_env) as child:
        def receive(wanted):
            assert select.select([child.stdout], [], [], 8)[0], f"timed out at {wanted}"
            line = child.stdout.readline()
            assert line == wanted.encode() + b"\n", f"unexpected outcome at {wanted}"
            return line.decode().strip()

        def send(instruction):
            child.stdin.write(instruction.encode() + b"\n")
            child.stdin.flush()

        paused = False
        try:
            receive("tenant-v5-ready")
            standby_sql("SELECT pg_wal_replay_pause()")
            paused = True
            await_value(lambda: standby_sql("SELECT pg_get_wal_replay_pause_state()") == "paused",
                        "tenant standby replay did not pause")
            send("write")
            receive("tenant-v5-written")
            target = flush_position()
            await_value(lambda: standby_sql(f"""SELECT pg_last_wal_receive_lsn() >= '{target}'::pg_lsn
                 AND pg_last_wal_replay_lsn() < '{target}'::pg_lsn""") == "t",
                        "tenant standby did not receive WAL ahead of replay")
            before = counts()
            send("lag")
            receive("tenant-v5-lag")
            assert counts() == before
            standby_sql("SELECT pg_wal_replay_resume()")
            paused = False
            replay(target)
            send("read")
            receive("tenant-v5-oid-fenced")
            replay(flush_position())
            send("oid")
            receive("tenant-v5-oid-refused")
            assert counts() == before
            send("valid")
            caught_up = receive("tenant-v5-caught-up")
            expected = before[0], before[1] + 3
            assert counts() == expected
            # The probe printed this line only after tenant 2's row (id 1) read as absent through
            # the scoped pair and through the unscoped v5 lookup.
            witness("tenant T2 visibility", outcome=caught_up, primary_lookups=counts()[0] - before[0],
                    standby_lookups=counts()[1] - before[1])
            # An existing PQ connection must observe the changed role grants
            # on the next read after replay. Keep ordinary column SELECT.
            primary_sql(f"GRANT SELECT (body) ON public.demo_tenant_notes TO {READER} WITH GRANT OPTION")
            replay(flush_position())
            grant_option = f"""SELECT has_column_privilege('{READER}', 'public.demo_tenant_notes',
                                                          'body', 'SELECT WITH GRANT OPTION')"""
            assert standby_sql(grant_option) == "t"
            send("delegable")
            delegated = receive("tenant-v5-delegation-refused")
            assert counts() == expected
            witness("temporary column grant with grant option", outcome=delegated,
                    grant_option=standby_sql(grant_option), lookups=counts()[1] - expected[1])
            primary_sql(f"REVOKE GRANT OPTION FOR SELECT (body) ON public.demo_tenant_notes FROM {READER}")
            replay(flush_position())
            assert standby_sql(grant_option) == "f"
            send("restored")
            receive("tenant-v5-grants-restored")
            expected = expected[0], expected[1] + 1
            assert counts() == expected
            primary_sql(f"UPDATE public.fw_tenant_bindings SET active=false WHERE login_name='{READER}'")
            replay(flush_position())
            send("revoked-binding")
            receive("tenant-v5-binding-refused")
            assert counts() == expected
            send("revoked-generation")
            generation = receive("tenant-v5-generation-refused")
            assert counts() == expected
            witness("revoked generation", outcome=generation, lookups=counts()[1] - expected[1])
            stdout, stderr = child.communicate(timeout=8)
            assert child.returncode == 0 and stdout == b"" and stderr == b""
        finally:
            try:
                if paused:
                    standby_sql("SELECT pg_wal_replay_resume()")
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)
    print("Installed v5 tenant fence verified lag, RLS, OID, binding and generation refusal.", flush=True)

    if retained is None:
        return
    primary_sql(f"""
        UPDATE public.fw_tenant_bindings SET active=true WHERE login_name='{READER}';
        CREATE FUNCTION public.fw_v5_tenant_floor_barrier() RETURNS boolean
        LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog,pg_temp AS $$
        BEGIN
          PERFORM pg_catalog.pg_advisory_xact_lock(728003);
          RAISE LOG 'FWPQ retained tenant row produced';
          RETURN true;
        END $$;
        REVOKE ALL ON FUNCTION public.fw_v5_tenant_floor_barrier() FROM PUBLIC;
        GRANT EXECUTE ON FUNCTION public.fw_v5_tenant_floor_barrier() TO {READER};
        CREATE POLICY fw_v5_tenant_floor_barrier ON public.demo_tenant_notes AS RESTRICTIVE
          FOR SELECT TO {READER} USING (public.fw_v5_tenant_floor_barrier());
    """)
    replay(flush_position())
    with retained["floor_authority"]() as (authority, reader_env, raise_floor):
        assert authority("-c", "SELECT floor FROM public.fw_v5_reader_floor") == "2"
        prefix = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", app,
                  "env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib"]
        run = [*prefix, *reader_env, probe, "retained", system, timeline, reader_oid, *pins,
               *retained["bundle"], helper, reader_socket, WRITER_SOCKET]
        with subprocess.Popen(list(map(str, run)), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=docker_env) as child:
            try:
                receive("tenant-retained-fenced")
                replay(flush_position())
                send("positive")
                receive("tenant-retained-positive")
                offset = len(standby_log())
                with retained["hold_lock"](728003):
                    send("held")
                    pid = retained["wait_for_lock"](728003)
                    raise_floor(3)
                receive("tenant-retained-withheld")
                observed = standby_log()[offset:]
                assert re.search(rf"(?m)^\S+ 00000 {READER} {pid} .*FWPQ retained tenant row produced", observed)
                assert re.search(rf"(?m)^\S+ 00000 {READER} {pid} .*"
                                 r"(?:execute [^:]*: |statement: )COMMIT$", observed)
                await_value(lambda: standby_sql(f"SELECT count(*) FROM pg_stat_activity WHERE pid={int(pid)}") == "0",
                            "retained tenant reader kept a backend after its floor advanced")
                before_reuse = counts()
                send("reuse")
                receive("tenant-retained-refused")
                stdout, stderr = child.communicate(timeout=8)
                assert child.returncode == 0 and stdout == stderr == b"" and counts() == before_reuse
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)
    print("Retained v5 tenant fence refused a completed active repository lookup after a durable raise.", flush=True)
