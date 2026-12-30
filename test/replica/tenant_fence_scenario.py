"""Qualify a tenant repository fence and PostgreSQL forced RLS independently."""
from contextlib import contextmanager
import os
import select
import socket
import subprocess
import threading
import time
from urllib.parse import urlencode

from account_commit_gate import owned_gate


WRITER = "route_tenant_writer"
READER = "route_tenant_reader"
FOREIGN = "route_foreign_reader"
TABLE = "demo_tenant_notes"


@contextmanager
def pause_lookup(standby, business_read):
    """Pause one test-owned client at its first fixed business SQL marker."""
    directory = standby.parent / "gated-read"
    directory.mkdir(mode=0o700)
    endpoint = directory / ".s.PGSQL.5432"
    reached, release = threading.Event(), threading.Event()
    errors = []

    def bridge(listener):
        try:
            with listener.accept()[0] as client, socket.socket(socket.AF_UNIX) as backend:
                client.settimeout(5)
                backend.settimeout(5)
                backend.connect(str(standby / endpoint.name))
                deadline = time.monotonic() + 20
                budget = 1024 * 1024
                pending = b""
                while time.monotonic() < deadline and budget > 0:
                    readable, _, _ = select.select([client, backend], [], [], .1)
                    for channel in readable:
                        chunk = channel.recv(16384)
                        if not chunk:
                            return
                        budget -= len(chunk)
                        if channel is backend:
                            client.sendall(chunk)
                        elif reached.is_set():
                            backend.sendall(chunk)
                        else:
                            pending += chunk
                            before, hit, after = pending.partition(business_read)
                            if hit:
                                backend.sendall(before)
                                reached.set()
                                if not release.wait(7):
                                    raise TimeoutError("tenant replay gate")
                                backend.sendall(hit + after)
                                pending = b""
                            else:
                                # Retain only a suffix that can complete the marker.
                                keep = min(len(pending), len(business_read) - 1)
                                while keep and not pending.endswith(business_read[:keep]):
                                    keep -= 1
                                ending = len(pending) - keep
                                backend.sendall(pending[:ending])
                                pending = pending[ending:]
                raise TimeoutError("tenant standby proxy budget")
        except (OSError, TimeoutError) as error:
            errors.append(type(error).__name__)

    try:
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(endpoint))
            endpoint.chmod(0o700)
            listener.listen(1)
            listener.settimeout(8)
            thread = threading.Thread(target=bridge, args=(listener,), daemon=True)
            thread.start()
            try:
                yield directory, reached, release
            finally:
                release.set()
                thread.join(9)
                assert not thread.is_alive(), "tenant standby proxy did not stop"
            assert not errors, errors
    finally:
        endpoint.unlink(missing_ok=True)
        directory.rmdir()


def provision(fixture, primary, sql, run):
    assert run([fixture, "migrate"]) == "tenant-fence-migrated"
    sql(primary, f"""
        CREATE ROLE {WRITER} LOGIN;
        CREATE ROLE {READER} LOGIN;
        CREATE ROLE {FOREIGN} LOGIN;
        ALTER ROLE {READER} SET log_statement='all';
        ALTER ROLE {FOREIGN} SET log_statement='all';
        GRANT CONNECT ON DATABASE framework_test TO {WRITER}, {READER}, {FOREIGN};
        GRANT USAGE ON SCHEMA public, framework_read_fence TO {READER}, {FOREIGN};
        GRANT SELECT (login_name,login_oid,tenant_id,active) ON public.fw_tenant_bindings TO {READER}, {FOREIGN};
        GRANT SELECT (id,tenant_id,note_key,body) ON public.{TABLE} TO {READER}, {FOREIGN};
        GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO {WRITER}, {READER}, {FOREIGN};
        GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_checkpoint(),
            framework_read_fence.receiver_timeline() TO {READER}, {FOREIGN}
    """)
    sql(primary, run([fixture, "writer-grants"]), "framework_migrator")
    sql(primary, f"""
        INSERT INTO public.fw_tenants DEFAULT VALUES;
        INSERT INTO public.fw_tenants DEFAULT VALUES;
        INSERT INTO public.fw_tenant_bindings (login_name,login_oid,tenant_id,active,lock_slot)
        SELECT rolname,oid::bigint,CASE WHEN rolname='{FOREIGN}' THEN 2 ELSE 1 END,true,0
        FROM pg_roles WHERE rolname IN ('{WRITER}','{READER}','{FOREIGN}');
        INSERT INTO public.{TABLE} (tenant_id,note_key,body) VALUES (2,'foreign','foreign control')
    """)
    assert sql(primary, f"""SELECT count(DISTINCT login_oid)=3 FROM public.fw_tenant_bindings
                            WHERE login_name IN ('{WRITER}','{READER}','{FOREIGN}')""") == "t"


def exercise_standby_acl(fixture, primary, standby, standby_log, sql, catch_up, env):
    group = "route_tenant_acl_group"
    protected = f"public.{TABLE}"
    bindings = "public.fw_tenant_bindings"
    tenants = "public.fw_tenants"

    def privilege(label, grant, revoke, function, relation, check):
        return label, grant, revoke, f"SELECT pg_catalog.{function}('{READER}', '{relation}', {check})"

    select_option = "'SELECT WITH GRANT OPTION'"
    cases = [
        privilege("protected table SELECT grant option",
                  f"GRANT SELECT ON {protected} TO {group} WITH GRANT OPTION",
                  f"REVOKE SELECT ON {protected} FROM {group}",
                  "has_table_privilege", protected, select_option),
        privilege("inherited protected column SELECT grant option",
                  f"GRANT SELECT (body) ON {protected} TO {group} WITH GRANT OPTION",
                  f"REVOKE SELECT (body) ON {protected} FROM {group}",
                  "has_column_privilege", protected, f"'body', {select_option}"),
        privilege("binding column SELECT grant option",
                  f"GRANT SELECT (active) ON {bindings} TO {READER} WITH GRANT OPTION",
                  f"REVOKE GRANT OPTION FOR SELECT (active) ON {bindings} FROM {READER}",
                  "has_column_privilege", bindings, f"'active', {select_option}"),
        privilege("tenant authority table SELECT grant option",
                  f"GRANT SELECT ON {tenants} TO {READER} WITH GRANT OPTION",
                  f"REVOKE SELECT ON {tenants} FROM {READER}",
                  "has_table_privilege", tenants, select_option),
    ]
    if int(sql(primary, "SHOW server_version_num")) >= 170000:
        cases.extend([
            privilege("protected table MAINTAIN",
                      f"GRANT MAINTAIN ON {protected} TO {READER}",
                      f"REVOKE MAINTAIN ON {protected} FROM {READER}",
                      "has_table_privilege", protected, "'MAINTAIN'"),
            privilege("inherited binding table MAINTAIN",
                      f"GRANT MAINTAIN ON {bindings} TO {group}",
                      f"REVOKE MAINTAIN ON {bindings} FROM {group}",
                      "has_table_privilege", bindings, "'MAINTAIN'"),
        ])

    def status(process):
        assert select.select([process.stdout], [], [], 8)[0], "tenant ACL probe timed out"
        return process.stdout.readline().strip()

    def probe(process, phase):
        offset = standby_log.stat().st_size
        process.stdin.write("probe\n")
        process.stdin.flush()
        result = status(process)
        assert result in ("tenant-acl-admitted", "tenant-acl-refused"), phase
        with standby_log.open("rb") as log:
            log.seek(offset)
            issued_lookup = b'AS "fw_tenant_row" WHERE' in log.read()
        assert issued_lookup == (result == "tenant-acl-admitted"), "tenant lookup SQL and result disagree"
        return result

    sql(primary, f"CREATE ROLE {group} NOLOGIN; GRANT {group} TO {READER}")
    catch_up()
    unexpectedly_admitted = []
    with subprocess.Popen([fixture, "acl"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, env=env) as process:
        try:
            assert status(process) == "tenant-acl-ready"
            catch_up()
            assert probe(process, "initial ACL control") == "tenant-acl-admitted"
            for label, grant, revoke, check in cases:
                sql(primary, grant)
                try:
                    catch_up()
                    assert sql(standby, check) == "t", f"ineffective ACL control for {label}"
                    if probe(process, f"after granting {label}") != "tenant-acl-refused":
                        unexpectedly_admitted.append(label)
                finally:
                    sql(primary, revoke)
                catch_up()
                assert sql(standby, check) == "f", f"unreplayed revoke for {label}"
                assert probe(process, f"after revoking {label}") == "tenant-acl-admitted"
            output, _ = process.communicate("finish\n", timeout=8)
            assert process.returncode == 0 and output.strip() == "tenant-acl-complete"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=8)
            sql(primary, f"DROP ROLE {group}")
            catch_up()
    assert not unexpectedly_admitted, f"dedicated tenant standby admitted {', '.join(unexpectedly_admitted)}"
    print("Dedicated tenant standby refused effective grant options and supported MAINTAIN privileges.", flush=True)


def exercise(fixture, primary, standby, standby_log, sql, catch_up, wait_for, primary_lsn, env):
    def uri(socket, role):
        return "postgresql:///?"+urlencode(dict(host=str(socket), user=role, dbname="framework_test"))

    def read_line(process, expected):
        assert select.select([process.stdout], [], [], 8)[0], "tenant fence stage timed out"
        assert process.stdout.readline().strip() == expected, expected

    def send(process, message):
        process.stdin.write(message+"\n")
        process.stdin.flush()

    def pause_replay():
        sql(standby, "SELECT pg_wal_replay_pause()")
        wait_for("SELECT pg_get_wal_replay_pause_state()='paused'")

    def resume_replay():
        sql(standby, "SELECT pg_wal_replay_resume()")
        catch_up()

    def log_since(offset):
        with standby_log.open("rb") as log:
            log.seek(offset)
            return log.read()

    business_read = b'FROM "public"."demo_tenant_notes"'

    env = dict(env, FRAMEWORK_TEST_TENANT_WRITER=uri(primary, WRITER),
               FRAMEWORK_TEST_TENANT_READER=uri(standby, READER),
               FRAMEWORK_TEST_TENANT_READER_ON_PRIMARY=uri(primary, READER),
               FRAMEWORK_TEST_TENANT_FOREIGN=uri(standby, FOREIGN),
               FRAMEWORK_TEST_TENANT_READER_OID=sql(primary, f"SELECT oid FROM pg_roles WHERE rolname='{READER}'"),
               FRAMEWORK_TEST_TENANT_FOREIGN_OID=sql(primary, f"SELECT oid FROM pg_roles WHERE rolname='{FOREIGN}'"))

    exercise_standby_acl(fixture, primary, standby, standby_log, sql, catch_up, env)
    catch_up()
    assert sql(standby, f"""SELECT c.relrowsecurity AND c.relforcerowsecurity AND NOT p.polpermissive
        AND p.polcmd='*' AND p.polroles=ARRAY[0::oid]
        FROM pg_class c JOIN pg_policy p ON p.polrelid=c.oid
        WHERE c.oid='public.{TABLE}'::regclass AND p.polname='fw_tenant_boundary_v1'""") == "t"
    for role in (READER, FOREIGN):
        assert sql(standby, f"""SELECT current_setting('transaction_read_only')='on'
             AND pg_is_in_recovery() AND NOT rolsuper AND NOT rolbypassrls
             AND has_column_privilege('public.{TABLE}','body','SELECT')
             AND NOT has_column_privilege('public.fw_tenant_bindings','lock_slot','SELECT')
             AND NOT has_table_privilege('public.{TABLE}','DELETE,TRUNCATE,TRIGGER')
             AND NOT has_any_column_privilege('public.{TABLE}','INSERT,UPDATE,REFERENCES')
             AND NOT has_any_column_privilege('public.fw_tenant_bindings','INSERT,UPDATE,REFERENCES')
             AND NOT has_table_privilege('public.fw_tenant_bindings','DELETE,TRUNCATE,TRIGGER')
             AND NOT has_schema_privilege('public','CREATE')
             AND NOT pg_has_role(current_user,'pg_read_all_stats','USAGE')
             FROM pg_roles WHERE rolname=current_user""", role) == "t"
    policy_probe = f"SELECT coalesce(string_agg(tenant_id::text||':'||note_key,',' ORDER BY id),'') FROM public.{TABLE}"
    assert sql(standby, policy_probe, READER) == ""
    assert sql(standby, policy_probe, FOREIGN) == "2:foreign"

    pause_replay()
    offset = standby_log.stat().st_size
    with subprocess.Popen([fixture, "route"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, env=env) as process:
        try:
            read_line(process, "tenant-fence-paused")
            target = primary_lsn()
            wait_for(f"SELECT pg_last_wal_receive_lsn() >= '{target}'::pg_lsn")
            assert sql(standby, f"SELECT pg_last_wal_replay_lsn() < '{target}'::pg_lsn") == "t"
            observed = log_since(offset)
            assert b"framework_read_fence.receiver_timeline" in observed
            assert business_read not in observed
            assert sql(primary, f"SELECT tenant_id,body FROM public.{TABLE} WHERE note_key='confirmed'") == (
                "1|committed tenant edit")
            assert sql(primary, f"SELECT count(*) FROM public.{TABLE} WHERE note_key='rolled-back'") == "0"
            assert sql(standby, f"SELECT count(*) FROM public.{TABLE} WHERE note_key='confirmed'") == "0"
            resume_replay()
            resumed_offset = standby_log.stat().st_size
            send(process, "resumed")
            read_line(process, "tenant-fence-caught-up")
            observed = log_since(resumed_offset)
            replay = observed.index(b"framework_read_fence.receiver_timeline")
            read = observed.index(business_read)
            assert replay < read
            assert sql(standby, policy_probe, READER) == "1:confirmed"
            assert sql(standby, policy_probe, FOREIGN) == "2:foreign"

            sql(primary, f"GRANT UPDATE (body) ON public.{TABLE} TO {READER}")
            catch_up()
            refused_offset = standby_log.stat().st_size
            send(process, "overprivileged")
            read_line(process, "tenant-fence-overprivilege-refused")
            assert business_read not in log_since(refused_offset)
            sql(primary, f"REVOKE UPDATE (body) ON public.{TABLE} FROM {READER}")
            sql(primary, f"ALTER TABLE public.{TABLE} NO FORCE ROW LEVEL SECURITY")
            catch_up()
            refused_offset = standby_log.stat().st_size
            send(process, "invalid-policy")
            read_line(process, "tenant-fence-policy-refused")
            assert business_read not in log_since(refused_offset)
            sql(primary, f"ALTER TABLE public.{TABLE} FORCE ROW LEVEL SECURITY")
            catch_up()

            pause_replay()
            assert sql(primary, f"""UPDATE public.fw_tenant_bindings SET active=false
                                   WHERE login_name='{READER}' RETURNING active""") == "f"
            assert sql(standby, f"SELECT active FROM public.fw_tenant_bindings WHERE login_name='{READER}'") == "t"
            send(process, "revocation-paused")
            read_line(process, "tenant-fence-revocation-lag")
            resume_replay()
            send(process, "revocation-replayed")
            read_line(process, "tenant-fence-reader-revoked")
            sql(primary, f"UPDATE public.fw_tenant_bindings SET active=false WHERE login_name='{WRITER}'")
            output, _ = process.communicate("writer-revoked\n", timeout=8)
            assert process.returncode == 0 and output.strip() == "tenant-fence-verified"
            sql(primary, f"UPDATE public.fw_tenant_bindings SET active=true WHERE login_name='{WRITER}'")
            assert sql(standby, f"SELECT active FROM public.fw_tenant_bindings WHERE login_name='{READER}'") == "f"
            assert sql(standby, policy_probe, READER) == ""
            assert sql(standby, policy_probe, FOREIGN) == "2:foreign"
            assert sql(standby, f"SELECT tenant_id FROM public.{TABLE} WHERE note_key='confirmed'") == "1"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)

    sql(primary, f"UPDATE public.fw_tenant_bindings SET active=true WHERE login_name='{READER}'")
    catch_up()
    for mode in ("ddl", "binding"):
        with pause_lookup(standby, business_read) as (directory, reached, release):
            gated_env = dict(env, FRAMEWORK_TEST_TENANT_READER=uri(directory, READER))
            with subprocess.Popen([fixture, "handoff", mode], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, text=True, env=gated_env) as process:
                try:
                    read_line(process, "tenant-fence-handoff-ready")
                    catch_up()
                    send(process, "read")
                    assert reached.wait(5), "tenant business read did not reach proxy"
                    assert sql(standby, f"""SELECT EXISTS (
                        SELECT FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                        WHERE a.usename='{READER}' AND l.granted
                          AND l.mode='AccessShareLock' AND l.relation='public.{TABLE}'::regclass)""") == "t", (
                        "approved tenant relation was not pinned before the business statement")
                    if mode == "ddl":
                        sql(primary, f"ALTER TABLE public.{TABLE} NO FORCE ROW LEVEL SECURITY")
                        target = primary_lsn()
                        wait_for(f"SELECT pg_last_wal_receive_lsn() >= '{target}'::pg_lsn")
                        assert sql(standby, f"SELECT pg_last_wal_replay_lsn() < '{target}'::pg_lsn") == "t"
                    else:
                        sql(primary, f"UPDATE public.fw_tenant_bindings SET active=false WHERE login_name='{READER}'")
                        catch_up()
                    release.set()
                    read_line(process, "tenant-fence-handoff-read")
                    catch_up()
                    output, _ = process.communicate("fresh\n", timeout=8)
                    assert process.returncode == 0 and output.strip() == "tenant-fence-handoff-verified"
                finally:
                    release.set()
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)
        if mode == "ddl":
            sql(primary, f"ALTER TABLE public.{TABLE} FORCE ROW LEVEL SECURITY")
        else:
            sql(primary, f"UPDATE public.fw_tenant_bindings SET active=true WHERE login_name='{READER}'")
        catch_up()

    with owned_gate() as gate:
        gate.armed.set()
        unknown_env = dict(env, FRAMEWORK_TEST_TENANT_WRITER=uri(primary.parent / "ack", WRITER))
        with subprocess.Popen([fixture, "unknown"], stdout=subprocess.PIPE, text=True, env=unknown_env) as process:
            try:
                assert gate.confirmed.wait(timeout=8)
                assert sql(primary, f"SELECT tenant_id FROM public.{TABLE} WHERE note_key='unknown'") == "1"
            finally:
                gate.release.set()
            output, _ = process.communicate(timeout=8)
            assert process.returncode == 0 and output.strip() == "tenant-fence-unknown"
    assert gate.selected == 1 and not gate.errors
    catch_up()
    assert sql(standby, f"SELECT tenant_id FROM public.{TABLE} WHERE note_key='unknown'") == "1"
    print("Tenant repository fences, physical replay, forced row policy and replayed revocation verified.")
