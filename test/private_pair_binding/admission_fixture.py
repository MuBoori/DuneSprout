"""Qualify receiver admission against an owned socket-only authority."""
from contextlib import contextmanager
import os
import select
import subprocess
from time import sleep
from urllib.parse import urlencode


def qualify_admission(program, floor_schema, socket, database, reader, alternate, sql, sql_args, grants,
                      invoke_binding, authority_standby):
    floor = "public.fw_wal_floor"
    writer = "fw_admission_floor_writer"
    source = socket
    assert sql("SELECT current_setting('listen_addresses')='' AND NOT pg_is_in_recovery()") == "t"
    sql(f"CREATE ROLE {writer} LOGIN; GRANT CONNECT ON DATABASE {database} TO {writer}; "
        f"GRANT USAGE ON SCHEMA public TO {writer}")
    sql(floor_schema.read_text())
    sql("BEGIN; SET LOCAL search_path=pg_catalog,pg_temp; "
        + floor_schema.with_name("reader-view.sql").read_text() + "COMMIT;")

    def floor_grants():
        sql(f"""
          GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor,reader,reader_oid)
            ON {floor} TO {reader};
          GRANT SELECT ON public.fw_wal_floor_reader TO {reader};
          GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor) ON {floor} TO {writer};
          GRANT UPDATE(floor) ON {floor} TO {writer};
        """)

    floor_grants()

    def command(*, mode="once", key="fresh", address="10.40.1.3", sequence=9, ttl=4000,
                cluster="123", timeline="1", login=reader, host=source):
        uri = "postgresql:///?"+urlencode(dict(host=host, dbname=database, user=login))
        return ([program, mode, key, address, str(sequence), str(ttl), cluster, timeline],
                dict(os.environ, FW_BINDING_LOGIN=login, FW_BINDING_URI=uri))

    def call(**options):
        argv, env = command(**options)
        return subprocess.check_output(argv, text=True, env=env, timeout=10).strip()

    @contextmanager
    def paused(mode="hold", **options):
        argv, env = command(mode=mode, **options)
        with subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
            try:
                assert select.select([child.stdout], [], [], 8)[0]
                assert child.stdout.readline() == "prechecked\n"
                yield child
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)

    def complete(child):
        output, _ = child.communicate("continue\n", timeout=8)
        assert child.returncode == 0
        return output.strip()

    assert call() == "floor_missing"
    # Only the exact declaration-derived tuple matches. Each nearby row is
    # durable and uses the correct reader but carries a different dimension.
    def store(cluster, timeline, role, key, value):
        sql(f"""INSERT INTO {floor} VALUES ('{cluster}',{timeline},'{role}','{key}',{value},
           '{reader}','{reader}'::regrole::oid,'{writer}','{writer}'::regrole::oid)""")

    store("124", 1, "fw_wal_receiver", "fresh", 1)
    store("123", 2, "fw_wal_receiver", "fresh", 1)
    store("123", 1, "other_receiver", "fresh", 1)
    store("123", 1, "fw_wal_receiver", "unrelated", 1)
    assert call() == "floor_missing"
    store("123", 1, "fw_wal_receiver", "fresh", 4)
    assert call() == "admitted"
    assert call(mode="twice") == "admitted\nconsumed"
    assert call(cluster="124") == "identity_mismatch"
    assert call(timeline="2") == "identity_mismatch"
    assert call(address="10.40.1.4") == "binding_mismatch"
    assert call(key="unrelated") == "binding_missing"
    assert call(login=alternate) == "forbidden"
    assert call(ttl=99) == "invalid"
    assert call(ttl=5001) == "invalid"
    assert call(sequence=4) == "revoked"

    # Reuse the owned snapshot fixture with distinct local paths and both
    # populated records copied. A standby with an intact binding is refused.
    with authority_standby("private-pair-admission-copy") as standby:
        assert call(host=standby) == "unavailable"
    assert call(host=socket.parent / "missing") == "unavailable"

    with paused(ttl=1500) as child:
        sleep(1.6)
        assert complete(child) == "expired"

    with subprocess.Popen(sql_args("framework_admin", database), text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as locker:
        try:
            locker.stdin.write(f"BEGIN; LOCK TABLE {floor} IN ACCESS EXCLUSIVE MODE;\n\\echo held\n")
            locker.stdin.flush()
            assert select.select([locker.stdout], [], [], 5)[0] and locker.stdout.readline() == "held\n"
            assert call(ttl=350) == "expired"
        finally:
            if locker.poll() is None:
                locker.communicate("ROLLBACK;\n", timeout=5)

    # Change authority between the two decisions. The first authorization
    # cannot be replayed after removal of the shared reader grant.
    with paused() as child:
        sql(f"REVOKE SELECT ON public.fw_private_pair_reader FROM {reader}")
        try:
            assert complete(child) == "unavailable"
        finally:
            sql(f"GRANT SELECT ON public.fw_private_pair_reader TO {reader}")
    assert call() == "admitted"

    # Keep the actual owned server socket reachable through a fresh directory
    # at the same pathname. The prior approval must retain its original inode.
    with paused() as child:
        previous = socket.parent / "authority-alias-original"
        wire = ".s.PGSQL.5432"
        socket.rename(previous)
        try:
            socket.mkdir(mode=0o700)
            (previous / wire).rename(socket / wire)
            assert call() == "admitted"
            assert complete(child) == "unavailable"
        finally:
            if (socket / wire).exists():
                (socket / wire).rename(previous / wire)
            if socket.exists():
                socket.rmdir()
            previous.rename(socket)
    assert call() == "admitted"

    def write(value):
        sql(f"UPDATE {floor} SET floor={value} WHERE cluster_id='123' AND timeline=1 "
            "AND physical_role='fw_wal_receiver' AND endpoint_key='fresh'", login=writer)

    with paused(mode="fresh") as child:
        write(9)
        assert complete(child) == "revoked\nrevoked"
    assert call(sequence=10) == "admitted"

    # Deliberately regress an owned floor as the only administrative escape
    # hatch. The same receiver policy retains the earlier high-water.
    with paused(mode="fresh", sequence=10) as child:
        sql(f"""ALTER TABLE {floor} DISABLE TRIGGER fw_wal_floor_protect;
            UPDATE {floor} SET floor=8 WHERE cluster_id='123' AND timeline=1
              AND physical_role='fw_wal_receiver' AND endpoint_key='fresh';
            ALTER TABLE {floor} ENABLE TRIGGER fw_wal_floor_protect""")
        assert complete(child) == "revoked\nrevoked"
    write(9)

    with paused(sequence=10) as child:
        sql(f"DROP OWNED BY {reader}; DROP ROLE {reader}; CREATE ROLE {reader} LOGIN;")
        grants()
        floor_grants()
        assert complete(child) == "binding_missing"
    assert call(sequence=10) == "binding_missing"
    assert invoke_binding("establish", "new_identity") == "inserted"
    assert call(key="new_identity", sequence=10) == "floor_missing"
    store("123", 1, "fw_wal_receiver", "new_identity", 9)
    assert call(key="new_identity", sequence=10) == "admitted"
    print("One socket-only authority authorized both one-shot checkpoints and refused expiry, stale role, or revoked state.")
