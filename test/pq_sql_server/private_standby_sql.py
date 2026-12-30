"""Separate application namespace and certificate-bound standby SQL fixture."""
from contextlib import contextmanager
import hashlib
import re
import select
import subprocess
from urllib.parse import urlencode

from fixture_evidence import witness


ROLE = "qualification_replica"
WRONG_ROLE = "unapproved_replica"
APP = "172.30.249.12"
STANDBY = "172.30.249.11"
DNS = "standby-reader.db.test"


def prepare(*, standby, app, work, stage, pg, openssl, server_openssl, db, log,
            system, docker_target, docker_env, exec_in, write, transfer_anchor,
            file_sha, psql, start, stop, reload, await_value, promote, artifact_file, retained_floor_socket=None):
    certificates = work / "replica-certs"
    artifacts = work / "replica-artifacts"
    sql_socket = work / "replica-client"
    for node in (standby, app):
        exec_in(node, "mkdir", "-m", "700", certificates, artifacts)
    exec_in(app, "mkdir", "-m", "700", sql_socket)

    def issue(node, side):
        exec_in(node, "python3", "-B", "-c", """
import os
from pathlib import Path
import subprocess
import sys
sys.path.insert(0, "/fixture")
from pki_fixture import issue
work = Path(sys.argv[1])
executable, side = sys.argv[2:]
os.chdir(work)
def ssl(*argv):
    subprocess.run([executable, *argv], check=True, capture_output=True, timeout=10)
if side == "standby":
    issue(work, ssl, "standby-ca", "reader-standby-ca")
    issue(work, ssl, "standby", "reader-standby", "standby-ca", "serverAuth", dns="standby-reader.db.test")
else:
    issue(work, ssl, "app-ca", "reader-app-ca")
    issue(work, ssl, "app", "qualification-replica", "app-ca", "clientAuth")
    issue(work, ssl, "renewed", "qualification-replica", "app-ca", "clientAuth")
""", certificates, openssl, side)

    issue(standby, "standby")
    issue(app, "app")
    server_anchor, app_anchor = certificates / "standby-ca.der", certificates / "app-ca.der"
    for node, anchor in ((standby, server_anchor), (app, app_anchor)):
        exec_in(node, "chmod", "600", anchor)
    transfer_anchor(standby, app, server_anchor)
    transfer_anchor(app, standby, app_anchor)
    for left, right, names in ((standby, app, ("standby-ca.key", "standby.key")),
                               (app, standby, ("app-ca.key", "app.key", "renewed.key"))):
        for name in names:
            exec_in(left, "test", "-r", certificates / name)
            exec_in(right, "test", "!", "-e", certificates / name, root=True)

    pins = []
    for node, anchor in ((standby, server_anchor), (app, app_anchor)):
        public, der = certificates / "public.pem", certificates / "public.der"
        exec_in(node, openssl, "x509", "-inform", "DER", "-in", anchor, "-pubkey", "-noout", "-out", public)
        exec_in(node, openssl, "pkey", "-pubin", "-in", public, "-outform", "DER", "-out", der)
        pins.append(file_sha(node, der))
    assert pins[0] != pins[1]
    exec_in(standby, openssl, "x509", "-inform", "DER", "-in", app_anchor, "-out", certificates / "app-ca.pem")

    guard = artifacts / "framework_pq_sql_guard.so"
    builder = stage / "bin/framework-pq-build-server-guard"
    exec_in(standby, builder, "--pg-config", pg / "pg_config", "--openssl-prefix", server_openssl,
            "--output-directory", artifacts)
    artifact_file(standby, artifacts, guard)
    serials = {}
    for leaf in ("app", "renewed"):
        exec_in(app, openssl, "pkcs8", "-topk8", "-nocrypt", "-in", certificates / (leaf + ".key"),
                "-outform", "DER", "-out", certificates / (leaf + ".pk8"))
        exec_in(app, "chmod", "600", certificates / (leaf + ".der"), certificates / (leaf + ".pk8"))
        serial = exec_in(app, openssl, "x509", "-noout", "-serial", "-in", certificates / (leaf + ".pem")).strip()
        assert re.fullmatch(r"serial=[0-9A-F]+", serial)
        serials[leaf] = str(int(serial.split("=")[1], 16))
    assert serials["app"] != serials["renewed"]
    packer = stage / "bin/framework-pq-pack-generation"

    def pack(label, role, *, scoped=True, sequence=1, leaf="app"):
        bundle = artifacts / (label + ".bundle")
        options = ["--purpose", "standby-reader"] if scoped else []
        digest = exec_in(app, packer, "--sequence", sequence, "--address", STANDBY, "--port", 5432,
                         "--dns", DNS, "--role", role, "--database", "postgres", "--client-cn", "qualification-replica",
                         "--server-ca", server_anchor, "--client-ca", app_anchor,
                         "--client-cert", certificates / (leaf + ".der"), "--client-key", certificates / (leaf + ".pk8"),
                         "--output", bundle, *options).strip()
        assert re.fullmatch(r"[0-9a-f]{96}", digest)
        return bundle, digest

    candidate = pack("standby-reader", ROLE)
    renewed = pack("standby-reader-renewed", ROLE, sequence=2, leaf="renewed")
    above_floor = pack("standby-reader-above-floor", ROLE, sequence=3, leaf="renewed")
    wrong_role = pack("wrong-role", WRONG_ROLE)
    ordinary = pack("wrong-purpose", ROLE, scoped=False)
    probe = stage / "libexec/private-standby-reader-probe"
    helper = stage / "lib/framework-db-pq/framework-pq-transport-helper"

    def args(operation, role=ROLE, bundle=None, *, expected_system=system):
        base = ["env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
                probe, operation, role, expected_system, *pins]
        return base if bundle is None else [*base, *bundle, helper, sql_socket]

    projection, enrollment, snapshot = exec_in(app, *args("project")).split("\n", 2)
    assert hashlib.sha384(snapshot.encode()).hexdigest() == projection
    write(standby, db / "fw-pq-standby-reader.conf", snapshot)
    write(standby, db / "fw-pq-sql-policy.conf",
          f"version=5\nstandby_reader_sha384={projection}\nenrollment_sha384={enrollment}\n")
    exec_in(standby, "cp", server_anchor, db / "fw-pq-server-anchor.der")
    exec_in(standby, "cp", app_anchor, db / "fw-pq-client-anchor.der")

    hba = (f"local all fw_admin trust\nlocal fw_wal_observer_db fw_wal_observer trust\n"
           f"hostssl postgres {ROLE} {APP}/32 cert clientname=DN map=fw_pq_standby\n"
           f"hostssl postgres {WRONG_ROLE} {APP}/32 cert clientname=DN map=fw_pq_standby\n"
           "host all all 0.0.0.0/0 reject\nhost replication all 0.0.0.0/0 reject\n")
    write(standby, db / "pg_hba.conf", hba)
    write(standby, db / "pg_ident.conf",
          f"fw_pq_standby CN=qualification-replica {ROLE}\nfw_pq_standby CN=qualification-replica {WRONG_ROLE}\n")
    config = exec_in(standby, "cat", db / "postgresql.auto.conf")
    write(standby, db / "postgresql.auto.conf", config.replace("listen_addresses=''", f"listen_addresses='{STANDBY}'")
          .replace("ssl=off", "ssl=on") + "\n".join([
              f"shared_preload_libraries='{guard}'", "ssl_sni=off",
              f"ssl_cert_file='{certificates}/standby.pem'", f"ssl_key_file='{certificates}/standby.key'",
              f"ssl_ca_file='{certificates}/app-ca.pem'", "ssl_min_protocol_version='TLSv1.3'",
              "ssl_max_protocol_version='TLSv1.3'", "ssl_groups='MLKEM768'",
              "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'", "log_connections='receipt'",
              "log_line_prefix='%n %e %u %p '", "log_statement='all'", "",
          ]))

    def read(role=ROLE, bundle=candidate, *, expected_system=system):
        return exec_in(app, *args("read", role, bundle, expected_system=expected_system)).strip()

    def log_size():
        return len(exec_in(standby, "cat", log))

    def tail(start):
        return exec_in(standby, "cat", log)[start:]

    def statements(log):
        return re.findall(r"(?m)^\S+ \w{5} qualification_replica (\d+) [^\n]*?"
                          r"(?:statement: |execute [^:]*: )([^\n]*)", log)

    def guarded_reads(start):
        observed = tail(start)
        events = [(pid, "identity" if "pg_catalog.pg_settings" in query else "business")
                  for pid, query in statements(observed)
                  if "pg_catalog.pg_settings" in query or "fw_guard_observation" in query]
        denied = re.search(r"(?m)^\S+ 42501 qualification_replica (\d+) .*permission denied for table fw_guard_observation",
                           observed)
        assert denied and {pid for pid, _ in events} == {denied[1]}, events
        # The ungranted projection fails during parse, without an execute log.
        assert [event for _, event in events] == ["identity", "business"] * 3 + ["identity"], events

    def refused(role=ROLE, bundle=candidate, witness_name=None):
        start = log_size()
        outcome = read(role, bundle)
        assert outcome == "refused"
        observed = tail(start)
        assert "FWPQ standby reader login refused" in observed
        if witness_name is not None:
            witness(witness_name, outcome=outcome, receipts=observed.count(f"connection received: host={APP} "),
                    guard_refusals=observed.count("FWPQ standby reader login refused"),
                    business=observed.count("fw_guard_observation"))

    @contextmanager
    def run_controlled(argv, node=app):
        command = ["docker", *docker_target, "exec", "-i", "--user", "65534:65534", node,
                   *argv]
        with subprocess.Popen(list(map(str, command)), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, bufsize=0, env=docker_env) as live:
            try:
                yield live
            finally:
                if live.poll() is None:
                    live.kill()
                    live.communicate(timeout=5)

    def expect(live, stage):
        assert select.select([live.stdout], [], [], 8)[0], f"standby probe timed out before {stage}"
        assert live.stdout.readline(40) == (stage + "\n").encode(), f"standby probe failed before {stage}"

    def send(live, command):
        assert live.stdin.write((command + "\n").encode()) == len(command) + 1

    @contextmanager
    def hold():
        with run_controlled(args("hold", ROLE, candidate)) as live:
            expect(live, "standby-live")
            await_value(lambda: int(psql(f"""SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid)
                WHERE a.usename='{ROLE}' AND a.client_addr='{APP}' AND s.ssl AND s.version='TLSv1.3'
                AND s.cipher='TLS_AES_256_GCM_SHA384' AND pg_is_in_recovery()""")) >= 1,
                        "standby probe had no live authenticated backend to hold across promotion")
            yield live

    def rotation():
        def launch(operation, floor):
            return run_controlled([*args(operation), helper, sql_socket, floor, *candidate, *renewed, *above_floor])

        def peers():
            rows = psql(f"""SELECT a.pid, s.client_serial, coalesce(a.wait_event, ''),
                                   a.state='active' AND a.query LIKE '%fw_v5_rotation_wait%',
                                   s.ssl AND s.version='TLSv1.3' AND s.cipher='TLS_AES_256_GCM_SHA384'
                                     AND pg_catalog.pg_is_in_recovery()
                            FROM pg_catalog.pg_stat_activity a LEFT JOIN pg_catalog.pg_stat_ssl s USING(pid)
                            WHERE a.usename='{ROLE}' AND a.datname='postgres' AND a.client_addr='{APP}'
                            """)
            return [line.split("|") for line in rows.splitlines()]

        def peer(leaf):
            expected_serial = serials[leaf]
            current = peers()
            if len(current) == 1 and current[0][1] == expected_serial and current[0][-1] == "t":
                return current[0][0]
            return None

        def no_backends():
            await_value(lambda: not peers(), "a standby reader backend outlived its generation")

        def no_helpers():
            assert not exec_in(app, "ls", "-A", sql_socket), "standby reader left its helper directory"

        def no_admission(since):
            observed = tail(since)
            assert f"connection received: host={APP} " not in observed, "refused generation opened a TCP connection"
            assert not statements(observed), "refused reader issued SQL"

        def marker_backends(since):
            return [pid for pid, sql in statements(tail(since)) if "fw_guard_observation" in sql]

        no_backends()
        before_rotation = log_size()
        with launch("rotate", 0) as live:
            expect(live, "initial-ready")
            initial_pid = await_value(lambda: peer("app"), "initial TLS reader serial was absent")
            send(live, "renew")
            expect(live, "renewed-ready")
            renewed_pid = await_value(lambda: peer("renewed"), "old backend survived or renewed serial was absent")
            assert renewed_pid != initial_pid, "renewal kept the initial PostgreSQL session"
            assert marker_backends(before_rotation) == [initial_pid, renewed_pid]
            send(live, "start-read")
            await_value(lambda: [renewed_pid, serials["renewed"], "PgSleep", "t", "t"] in peers(),
                        "renewed backend did not enter the active typed read", seconds=3)
            send(live, "revoke")
            expect(live, "revoked")
            no_backends()
            before_reuse = log_size()
            send(live, "reuse")
            expect(live, "clean")
            assert live.communicate(timeout=8) == (b"", b"") and live.returncode == 0
            no_admission(before_reuse)
            no_helpers()

        before_restart = log_size()
        with launch("restart", 2) as live:
            expect(live, "restart-refused")
            no_admission(before_restart)
            assert not peers()
            send(live, "approve-next")
            expect(live, "restart-ready")
            restarted_pid = await_value(lambda: peer("renewed"), "approved generation above restart floor did not connect")
            assert restarted_pid not in (initial_pid, renewed_pid)
            assert marker_backends(before_restart) == [restarted_pid]
            send(live, "finish")
            expect(live, "clean")
            assert live.communicate(timeout=8) == (b"", b"") and live.returncode == 0
            no_backends()
            no_helpers()

        print("Installed v5 rotated to a new leaf under the same CA, revoked its active read, "
              "refused reused and restarted reads at the floor, and admitted an approved higher generation.", flush=True)

    floor_reader, floor_writer = "v5_floor_reader", "v5_floor_writer"
    floor_table = "public.fw_v5_reader_floor"
    floor_view = floor_table + "_read"

    @contextmanager
    def floor_authority(*, create=False):
        data, socket = work / "v5-floor-db", work / "v5-floor-socket"
        if create:
            exec_in(app, "mkdir", "-m", "700", socket)
            exec_in(app, pg / "initdb", "-D", data, "-U", "fw_floor_admin",
                    "--auth-local=trust", "--auth-host=reject", "--no-locale", "--encoding=UTF8")
            write(app, data / "postgresql.auto.conf", f"""listen_addresses=''
unix_socket_directories='{socket}'
unix_socket_permissions=0700
port=5432
fsync=on
""")
        exec_in(app, pg / "pg_ctl", "-D", data, "-w", "-t", 15, "-l", work / "v5-floor.log", "start")

        def authority(*opts):
            return exec_in(app, pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", socket,
                           "-U", "fw_floor_admin", "-d", "postgres", *opts).strip()

        try:
            if create:
                authority("-f", stage / "share/framework-db-pq/v5-reader-floor/schema.sql")
                authority("-c", f"""CREATE ROLE {floor_reader} LOGIN;
              CREATE ROLE {floor_writer} LOGIN;
              REVOKE ALL ON DATABASE postgres FROM PUBLIC;
              REVOKE ALL ON SCHEMA public FROM PUBLIC;
              GRANT CONNECT ON DATABASE postgres TO {floor_reader}, {floor_writer};
              GRANT USAGE ON SCHEMA public TO {floor_reader}, {floor_writer};
              GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO {floor_reader}, {floor_writer};
              INSERT INTO {floor_table} VALUES ('{enrollment}', 0,
                '{floor_reader}', '{floor_reader}'::regrole::oid, '{floor_writer}', '{floor_writer}'::regrole::oid);
              GRANT SELECT(enrollment_sha384,floor,reader,reader_oid) ON {floor_table} TO {floor_reader};
              GRANT SELECT(enrollment_sha384,floor,writer,writer_oid), UPDATE(floor) ON {floor_table} TO {floor_writer};
              GRANT SELECT ON {floor_table}_authority TO {floor_reader}, {floor_writer};
              GRANT SELECT ON {floor_view} TO {floor_reader};
              GRANT SELECT ON {floor_table}_raise TO {floor_writer}""")
            authority_system, authority_oid = authority("-c", """SELECT c.system_identifier, d.oid
                FROM pg_catalog.pg_control_system() c CROSS JOIN pg_catalog.pg_database d
                WHERE d.datname=pg_catalog.current_database()""").split("|")
            assert authority_system != system

            def floor_environment(login):
                uri = "postgresql:///?" + urlencode(dict(host=str(socket), user=login, dbname="postgres"))
                return [f"FW_V5_FLOOR_SYSTEM={int(authority_system) % (1 << 64)}",
                        f"FW_V5_FLOOR_DATABASE_OID={authority_oid}", f"FW_V5_FLOOR_LOGIN={login}",
                        f"FW_V5_FLOOR_URI={uri}"]

            def raise_floor(through):
                env, *command = args("floor-raise")
                result = exec_in(app, env, *floor_environment(floor_writer), *command, through).strip()
                assert result == str(through)

            yield authority, floor_environment(floor_reader), raise_floor
        finally:
            exec_in(app, pg / "pg_ctl", "-D", data, "-w", "-t", 15, "-m", "fast", "stop")

    @contextmanager
    def hold_lock(key):
        locker = [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h",
                  retained_floor_socket, "-U", "fw_admin", "-d", "postgres"]
        with run_controlled(locker, standby) as gate:
            send(gate, f"BEGIN; SELECT 1 FROM pg_catalog.pg_advisory_xact_lock({key});")
            expect(gate, "1")
            try:
                yield
            finally:
                assert gate.communicate(b"COMMIT;\n", timeout=5) == (b"", b"") and gate.returncode == 0

    def wait_for_lock(key):
        return await_value(lambda: psql(f"""SELECT pid FROM pg_catalog.pg_locks
          WHERE locktype='advisory' AND classid=0 AND objid={key} AND objsubid=1 AND NOT granted"""),
                           "retained v5 server did not reach its SQL barrier", seconds=3)

    def retained_floor():
        with floor_authority(create=True) as (authority, reader_env, raise_floor):
            def controlled_read(operation):
                env, *command = args(operation)
                return run_controlled([env, *reader_env, *command, helper, sql_socket,
                                       *candidate, *renewed, *above_floor])

            def close_read(live):
                expect(live, "retained-clean")
                assert live.communicate(timeout=8) == (b"", b"") and live.returncode == 0
                assert not exec_in(app, "ls", "-A", sql_socket)

            for operation in ("retained-raise", "retained-loss"):
                before_open = log_size()
                with controlled_read(operation) as live:
                    if operation == "retained-loss":
                        expect(live, "retained-stale")
                        assert f"connection received: host={APP} " not in tail(before_open)
                        send(live, "renew")
                    expect(live, "retained-ready")
                    before_read = log_size()
                    with hold_lock(728001):
                        send(live, "start")
                        pid = wait_for_lock(728001)
                        if operation == "retained-raise":
                            raise_floor(1)
                        else:
                            authority("-c", f"REVOKE SELECT ON {floor_view} FROM {floor_reader}")
                    expect(live, "retained-withheld")
                    observed = tail(before_read)
                    assert re.search(rf"(?m)^\S+ 00000 {ROLE} {pid} .*FWPQ retained fixture row produced", observed)
                    assert (pid, "COMMIT") in statements(observed)
                    await_value(lambda: psql(f"""SELECT count(*) FROM pg_stat_activity
                        WHERE usename='{ROLE}' AND client_addr='{APP}'""") == "0",
                                "retained generation left a live backend after refusing the result")
                    authority("-c", f"GRANT SELECT ON {floor_view} TO {floor_reader}")
                    before_reuse = log_size()
                    send(live, "reuse")
                    close_read(live)
                    assert f"connection received: host={APP} " not in tail(before_reuse)
                    assert not statements(tail(before_reuse))

            with controlled_read("retained-cleanup") as live:
                expect(live, "retained-stale")
                send(live, "renew")
                expect(live, "retained-ready")
                dirs = exec_in(app, "ls", "-A", sql_socket).splitlines()
                assert len(dirs) == 1 and re.fullmatch(r"pq-[0-9a-f]+", dirs[0])
                directory = sql_socket / dirs[0]
                marker = directory / "fixture-blocked-cleanup"
                exec_in(app, "touch", marker)
                try:
                    before_revoke = log_size()
                    send(live, "revoke-local")
                    assert select.select([live.stdout], [], [], 8)[0], "no retained cleanup result"
                    result = live.stdout.readline(40)
                    assert result == b"retained-cleanup-refused\n", result
                    assert live.communicate(timeout=8) == (b"", b"") and live.returncode == 0
                    assert f"connection received: host={APP} " not in tail(before_revoke)
                    assert authority("-c", f"SELECT floor FROM {floor_table}") == "1"
                finally:
                    exec_in(app, "rm", marker)
                    exec_in(app, "rmdir", directory)

            with controlled_read("retained-reopen") as live:
                expect(live, "retained-stale")
                send(live, "renew")
                expect(live, "retained-ready")
                close_read(live)
            with controlled_read("retained-warm") as live:
                expect(live, "retained-stale")
                before_warm = log_size()
                with hold_lock(728002):
                    send(live, "renew")
                    pid = wait_for_lock(728002)
                    raise_floor(2)
                expect(live, "retained-warm-refused")
                close_read(live)
                observed = tail(before_warm)
                assert re.search(rf"(?m)^\S+ 00000 {ROLE} {pid} .*FWPQ retained warm login released", observed)
                assert "fw_guard_observation" not in observed
                await_value(lambda: psql(f"SELECT count(*) FROM pg_stat_activity WHERE pid={int(pid)}") == "0",
                            "a candidate revoked during warmup kept a backend")
            print("Retained v5 floor withheld completed direct and routed reads, closed their backends "
                  "and refused a candidate revoked during warmup.", flush=True)

    def cold_read():
        # pg_ctl waited on startup state. No SQL readiness probe or
        # WAL observer has connected to this seeded recovering cluster.
        exec_in(standby, "test", "!", "-e", db / "global/pg_internal.init")
        before = exec_in(standby, "cat", log)
        assert "connection received:" not in before, "standby had an earlier client"
        outcome = read()
        observed = tail(len(before))
        first = next((line for line in observed.splitlines() if "connection received:" in line), "")
        assert f"connection received: host={APP} " in first, "first client was not the enrolled app"
        if "cannot read pg_class without having selected a database" in observed:
            raise AssertionError("cold standby authentication tried to load a pre-database catalog index")
        assert outcome == "qualified", "cold standby reader did not return its authorized projection"
        assert "FWPQ installed standby reader guard authorized" in observed
        guarded_reads(len(before))
        witness("ungranted projection (42501)", outcome=outcome, denied=len(re.findall(
            r"(?m)^\S+ 42501 qualification_replica \d+ .*permission denied for table fw_guard_observation", observed)))
        print("The first cold PostgreSQL standby client passed installed v5 SQL admission and typed least privilege.", flush=True)

    def controls(primary_sql, *, standalone):
        start = log_size()
        assert read() == "qualified"
        guarded_reads(start)
        start = log_size()
        other_system = "2" if system == "1" else "1"
        outcome = read(expected_system=other_system)
        assert outcome == "identity_refused", f"wrong approved standby system identifier returned {outcome}"
        assert "fw_guard_observation" not in tail(start), "a business lookup ran with the wrong standby identity"
        rejected = [(pid,query) for pid,query in statements(tail(start)) if "pg_catalog.pg_settings" in query]
        assert len(rejected) == 2 and rejected[0][0] == rejected[1][0], rejected
        start = log_size()
        assert read(bundle=ordinary) == "refused"
        assert "connection received:" not in tail(start)
        # A valid app-CA certificate of the enrolled reader, asking for another role.
        refused(WRONG_ROLE, wrong_role, witness_name="crossed role certificate (Host B, same CA)")

        def change(content):
            previous = psql("SELECT pg_conf_load_time()")
            write(standby, db / "pg_hba.conf", content)
            reload()
            await_value(lambda: psql("SELECT pg_conf_load_time()") != previous,
                        "fixture standby did not reload HBA")

        change(hba.replace(f"{ROLE} {APP}/32", f"{ROLE} 172.30.249.0/24"))
        refused()
        change(hba)

        primary_sql(f"ALTER ROLE {ROLE} CREATEDB")
        await_value(lambda: psql(f"SELECT rolcreatedb FROM pg_roles WHERE rolname='{ROLE}'") == "t",
                    "catalog drift did not replay")
        refused()
        primary_sql(f"ALTER ROLE {ROLE} NOCREATEDB")
        await_value(lambda: psql(f"SELECT rolcreatedb FROM pg_roles WHERE rolname='{ROLE}'") == "f",
                    "role restoration did not replay")
        assert read() == "qualified"
        if standalone:
            assert psql(f"""SELECT has_function_privilege('{ROLE}', 'pg_catalog.pg_control_system()', 'EXECUTE'),
                       has_function_privilege('{ROLE}', 'pg_catalog.pg_control_checkpoint()', 'EXECUTE')""") == "f|f"
            print("Standalone v5 reads passed with neither fence catalog function granted.", flush=True)
        rotation()
        if retained_floor_socket is not None:
            retained_floor()

    def after_promotion(live):
        promote()
        assert psql("SELECT pg_is_in_recovery()") == "f"
        held = live.communicate(b"continue\n", timeout=8)
        assert held == (b"promotion_refused\n", b"")
        assert live.returncode == 0
        witness("promoted Host B (existing session)", outcome=held[0].decode().strip(), exit=live.returncode,
                diagnostics=len(held[1]))
        refused(witness_name="promoted Host B (fresh session)")

    start()
    try:
        cold_read()
    finally:
        stop()
    fence = dict(pins=pins, candidate=candidate, reader_socket=sql_socket, enrollment=enrollment)
    if retained_floor_socket is not None:
        fence["retained"] = dict(floor_authority=floor_authority, hold_lock=hold_lock,
                                 wait_for_lock=wait_for_lock, bundle=above_floor)
    return controls, hold, after_promotion, fence
