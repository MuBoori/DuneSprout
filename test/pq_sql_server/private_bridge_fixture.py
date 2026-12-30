"""Run one explicit private-pair probe in owned, non-published Linux containers.

The containers come from test/pq_containers/topology.py: host-a (the primary), host-b (the
standby) and app, on one internal bridge inside one Linux VM. With --native-volume and
--stage-volume the reviewed engine volumes are mounted read-only; with --assets, --stage and
--local-libpq the host directories are streamed into labelled volumes by docker cp. Neither
mode uses a bind mount. run() takes optional hooks for the postgres-02 container-hosts rows.
"""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
import re
import select
from pathlib import Path
import subprocess
import sys
import time
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/pq_postgres"))
sys.path.insert(0, str(ROOT / "test/pq_containers"))
import engine as container_engine
import topology as container_topology
from wal_receiver_observer_fixture import startup_fields
from private_bridge_transfer import ANCHOR_LIMIT, BACKUP_LIMIT, read_bounded, validate_backup
from private_standby_sql import APP, ROLE as STANDBY_ROLE, WRONG_ROLE as WRONG_STANDBY_ROLE, prepare as standby_sql
from private_bridge_deploy import PRIMARY_READER, provision_deploy, deploy_checks
from private_bridge_fence import WRITER, WRITER_SOCKET, protect_admin, provision as provision_fence, qualify_fence

from private_bridge_tenant import qualify_tenant
from fixture_evidence import witness


QA = Path("/qa")
TOOLS = Path("/opt/framework-pq")
STAGE = QA / "stage"
VOLUME_STAGE = Path("/opt/framework-stage/prefix")
PG = TOOLS / "postgres/bin"
OPENSSL = TOOLS / "openssl-client/bin/openssl"
PORT = 55432
ROLE = "fw_wal_receiver"
HOSTS = ("172.30.249.10", "172.30.249.11")


def await_value(check, detail, *, seconds=15):
    limit = time.monotonic() + seconds
    while time.monotonic() < limit:
        try:
            found = check()
            if found:
                return found
        except subprocess.CalledProcessError:
            pass
        time.sleep(0.05)
    raise RuntimeError(detail)


def sql_refusal_facts(observed, peer):
    """Facts of one refused Host A SQL login, from the slice of Host A's log (prefix '%n %e %u %c')
    written while it ran: TCP receipts from `peer`, FATAL lines, guard authorizations, statements
    by fw_guard_reader, and the reason of each FATAL line as "SQLSTATE message"."""
    return {"receipts": observed.count(f"connection received: host={peer} "),
            "fatal": observed.count(" FATAL:  "), "authorized": observed.count("guard authorized"),
            "statements": len(re.findall(r"(?m)^\S+ \S+ fw_guard_reader \S+ LOG:  (?:statement|execute)", observed)),
            "reasons": [f"{state} {message}" for state, message in
                        re.findall(r"(?m)^\S+ (\S+) \S+ \S+ FATAL:  (.*)$", observed)]}


def build_parser():
    parser = argparse.ArgumentParser()
    parser.add_argument("--assets", type=Path, help="native assets directory (streamed into a volume)")
    parser.add_argument("--stage", type=Path, help="stage prefix directory (streamed into a volume)")
    parser.add_argument("--local-libpq", type=Path, help="libpq install directory (streamed into a volume)")
    parser.add_argument("--native-volume", help="reviewed native engine volume, mounted read-only")
    parser.add_argument("--stage-volume", help="reviewed stage engine volume, mounted read-only")
    parser.add_argument("--image", required=True)
    parser.add_argument("--context", help="engine context (default: FRAMEWORK_CONTAINER_CONTEXT, then colima)")
    parser.add_argument("--qualify-sql", action="store_true")
    parser.add_argument("--separate-storage", action="store_true")
    parser.add_argument("--qualify-standby", action="store_true")
    parser.add_argument("--qualify-retained-floor", action="store_true")
    parser.add_argument("--qualify-fence", action="store_true")
    parser.add_argument("--qualify-tenant", action="store_true")
    parser.add_argument("--qualify-deploy-probe", action="store_true")
    return parser


def parse(argv=None):
    parser_ = build_parser()
    args = parser_.parse_args(argv)
    directories = (args.assets, args.stage, args.local_libpq)
    volumes = (args.native_volume, args.stage_volume)
    if all(v is not None for v in volumes) and not any(d is not None for d in directories):
        args.volume_mode = True
    elif all(d is not None for d in directories) and not any(v is not None for v in volumes):
        args.volume_mode = False
    else:
        parser_.error("give either --native-volume and --stage-volume, or --assets, --stage and --local-libpq")
    parser = parser_
    if args.qualify_tenant and not args.qualify_fence:
        parser.error("--qualify-tenant requires --qualify-fence")
    if args.qualify_deploy_probe and not args.qualify_fence:
        parser.error("--qualify-deploy-probe requires --qualify-fence")
    if args.qualify_standby and not args.separate_storage:
        parser.error("--qualify-standby requires --separate-storage")
    if args.qualify_fence and not args.qualify_standby:
        parser.error("--qualify-fence requires --qualify-standby")
    if args.qualify_retained_floor and not args.qualify_standby:
        parser.error("--qualify-retained-floor requires --qualify-standby")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", args.image):
        parser.error("use the exact locally cached fixture image digest")
    if not args.volume_mode:
        stage = args.stage.resolve(strict=True)
        if args.qualify_deploy_probe and not (stage / "share/framework-db-pq/deploy_fixture_v2.sql").is_file():
            parser.error("stage does not include the v5 deployment probe fixture")
        if args.qualify_retained_floor and not (stage / "share/framework-db-pq/v5-reader-floor/schema.sql").is_file():
            parser.error("stage does not include the v5 reader floor schema")
    return args


def main(argv=None):
    run(parse(argv))


def run(args, hooks=None, engine=None):
    """Run the qualification. `hooks` may give local_peers ((role, ident map) pairs admitted by
    peer authentication on Host A's sockets), fixture_scripts (names under test/pq_containers copied
    to /fixture) and the callables provision, during_stream, after_revocation, after_promotion
    (each called with one context), migrate (called with the context and the application schema
    statements, which it runs as a dedicated migration owner instead of the admin channel), secrets
    (called with the nodes and exec_in once the keys are issued, and again before cleanup whether
    or not the run failed, so a caller can hold every secret that existed) and cleaned (called with
    the removed objects). Refusals observed here are reported through
    fixture_evidence.witness."""
    hooks = hooks or {}
    writer_passfile = QA / "fence-admin.pgpass"
    password_ready = False
    stage_dir = VOLUME_STAGE if args.volume_mode else STAGE
    if args.volume_mode:
        sources = {str(TOOLS): container_topology.volume(args.native_volume),
                   "/opt/framework-stage": container_topology.volume(args.stage_volume)}
    else:
        assets, stage = args.assets.resolve(strict=True), args.stage.resolve(strict=True)
        local_pq = args.local_libpq.resolve(strict=True)
        assert (assets / "build-complete").is_file() and (stage / "build-complete").is_file()
        sources = {str(TOOLS): container_topology.directory(assets),
                   "/fixture-stage": container_topology.directory(stage),
                   "/work/baseline/.postgres/install": container_topology.directory(local_pq)}
    hosts = nodes = None
    # The context resolves to an allowlisted, owner-only local socket; every call is pinned to it.
    engine = engine or container_engine.connect(args.context)
    if engine.residuals:
        print(f"Residual {','.join(engine.residuals)}: {container_engine.NOOWNERS_STATEMENT}")
    docker_cli = engine.docker
    docker_env = engine.env
    docker_target = list(engine.target)

    def docker(*argv, data=None, timeout=25, binary=False):
        return subprocess.run([docker_cli, *docker_target, *map(str, argv)],
                              input=data, text=not binary, check=True, capture_output=True, timeout=timeout,
                              env=docker_env).stdout

    def node_args(node, *argv, root=False):
        as_user = [] if root else ["--user", "65534:65534"]
        return ["exec", "-i", *as_user, node, *argv]

    def exec_in(node, *argv, data=None, timeout=25, root=False, binary=False):
        return docker(*node_args(node, *argv, root=root), data=data, timeout=timeout, binary=binary)

    def receive(node, *argv, limit):
        command = [docker_cli, *docker_target, *map(str, node_args(node, *argv))]
        return read_bounded(command, limit=limit, env=docker_env)

    def transfer_anchor(sender, receiver, file):
        payload = receive(sender, "cat", file, limit=ANCHOR_LIMIT)
        if not payload:
            raise RuntimeError("missing approved public anchor")
        code = """import os, sys
payload = sys.stdin.buffer.read(int(sys.argv[2]) + 1)
if not payload or len(payload) > int(sys.argv[2]):
    raise SystemExit(2)
flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY
with os.fdopen(os.open(sys.argv[1], flags, 0o600), "wb") as out:
    out.write(payload)
"""
        exec_in(receiver, "python3", "-c", code, file, ANCHOR_LIMIT, data=payload, binary=True)
        assert file_sha(receiver, file) == hashlib.sha384(payload).hexdigest()

    def write(node, file, contents, mode="0600"):
        exec_in(node, "python3", "-c",
                "import os,sys; fd=os.open(sys.argv[1],os.O_CREAT|os.O_TRUNC|os.O_WRONLY,int(sys.argv[2],8)); "
                "os.write(fd,sys.stdin.buffer.read()); os.close(fd)", file, mode, data=contents)

    def run(node, binary, *argv, **kw):
        return exec_in(node, PG / binary, *argv, **kw)

    def psql(node, directory, statement, *, db="postgres", port=5432):
        login = ["env", f"PGPASSFILE={writer_passfile}"] if node == primary and password_ready else []
        return exec_in(node, *login, PG / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", directory,
                       "-p", port, "-U", "fw_admin", "-d", db, "-c", statement).strip()

    def init(node, directory):
        run(node, "initdb", "-D", directory, "-U", "fw_admin", "--auth-local=trust", "--auth-host=reject",
            "--no-locale", "--encoding=UTF8")

    def start(node, directory, log):
        run(node, "pg_ctl", "-D", directory, "-l", log, "-w", "-t", 15, "start")

    def stop(node, directory):
        run(node, "pg_ctl", "-D", directory, "-w", "-t", 15, "-m", "fast", "stop")

    def file_sha(node, path, algorithm="sha384"):
        code = "import hashlib,sys; print(hashlib.new(sys.argv[1],open(sys.argv[2],'rb').read()).hexdigest())"
        return exec_in(node, "python3", "-c", code, algorithm, path).strip()

    image = json.loads(docker("image", "inspect", args.image))[0]
    assert (image["Id"], image["Os"], image["Architecture"]) == (args.image, "linux", "arm64")
    fixture_files = {
        "/fixture/pki_fixture.py": ROOT / "test/pq_postgres/pki_fixture.py",
        "/fixture/fixture_unix_owner.py": ROOT / "test/pq_sql_server/fixture_unix_owner.py",
        "/fixture/private_bridge_transfer.py": ROOT / "test/pq_sql_server/private_bridge_transfer.py",
    }
    fixture_files |= {f"/fixture/{name}": ROOT / "test/pq_containers" / name
                      for name in hooks.get("fixture_scripts", ())}

    try:
        hosts = container_topology.create(engine, args.image, sources, fixture_files,
                                          shared_work=not args.separate_storage)
        primary, standby, app = (hosts.names[role] for role in ("host-a", "host-b", "app"))
        nodes = SimpleNamespace(primary=primary, standby=standby, app=app, exec_in=exec_in)
        if args.volume_mode:
            for node in (primary, standby, app):
                exec_in(node, "test", "-f", "/opt/framework-stage/build-complete")
                exec_in(node, "test", "-f", "/opt/framework-pq/build-complete")
            if args.qualify_deploy_probe:
                exec_in(primary, "test", "-f", stage_dir / "share/framework-db-pq/deploy_fixture_v2.sql")
            if args.qualify_retained_floor:
                exec_in(primary, "test", "-f", stage_dir / "share/framework-db-pq/v5-reader-floor/schema.sql")

        private_nodes = (primary, standby, app) if args.separate_storage else (primary,)
        for node in private_nodes:
            exec_in(node, "chown", "65534:65534", QA, root=True)
            if not args.volume_mode:
                exec_in(node, "cp", "-R", "/fixture-stage", STAGE)
        if args.qualify_fence:
            exec_in(primary, "chown", "65534:65534", WRITER_SOCKET, root=True)
            exec_in(primary, "chmod", "700", WRITER_SOCKET)
        primary_db, primary_local, primary_log = QA / "primary-db", QA / "primary-local", QA / "primary.log"
        standby_db, standby_local, standby_log = QA / "standby-db", QA / "standby-local", QA / "standby.log"
        floor_db, floor_local = QA / "floor-db", QA / "floor-local"
        relay_local = QA / "relay-local"
        certs, artifacts, sql_local = QA / "certs", QA / "artifacts", QA / "sql-local"
        exec_in(primary, "mkdir", "-m", "700", primary_local, certs, artifacts)
        clients = standby if args.separate_storage else primary
        if args.separate_storage:
            exec_in(standby, "mkdir", "-m", "700", certs, artifacts)
        exec_in(clients, "mkdir", "-m", "700", standby_local, floor_local, relay_local, sql_local)

        def ssl(node, *options):
            return exec_in(node, OPENSSL, *options)

        def certificates(node, side):
            exec_in(node, "python3", "-B", "-c", """
import os
from pathlib import Path
import subprocess
import sys
sys.path.insert(0, "/fixture")
from pki_fixture import issue
work = Path(sys.argv[1])
executable, side, use_sql = sys.argv[2:]
os.chdir(work)
def ssl(*argv):
    subprocess.run([executable, *argv], check=True, capture_output=True, timeout=10)
if side == "server":
    issue(work, ssl, "server-ca", "bridge-server-ca")
    issue(work, ssl, "server", "bridge-server", "server-ca", "serverAuth", dns="wal-primary.db.test")
else:
    issue(work, ssl, "sql-ca", "bridge-sql-ca")
    issue(work, ssl, "wal-ca", "bridge-wal-ca")
    issue(work, ssl, "sql", "guard-client", "sql-ca", "clientAuth")
    issue(work, ssl, "wal", "framework-wal-receiver", "wal-ca", "clientAuth")
    if use_sql == "True":
        # CA separation: the SQL login's DN from the WAL CA.
        issue(work, ssl, "cross-sql", "guard-client", "wal-ca", "clientAuth")
        # Crossed role: a certificate from the SQL CA carrying the WAL login's DN.
        issue(work, ssl, "cross-role", "framework-wal-receiver", "sql-ca", "clientAuth")
""", certs, OPENSSL, side, args.qualify_sql)

        certificates(primary, "server")
        certificates(clients, "clients")
        if "secrets" in hooks:
            hooks["secrets"](nodes)
        client_names = ["sql", "wal"] + (["cross-sql", "cross-role"] if args.qualify_sql else [])
        exec_in(primary, "chmod", "600", certs / "server-ca.der", certs / "server.key")
        exec_in(clients, "chmod", "600", *(certs / (name + ".der") for name in ("sql-ca", "wal-ca", *client_names)))
        for name in client_names:
            ssl(clients, "pkcs8", "-topk8", "-nocrypt", "-in", certs / (name + ".key"),
                "-outform", "DER", "-out", certs / (name + ".pk8"))
            exec_in(clients, "chmod", "600", certs / (name + ".pk8"))
        if args.separate_storage:
            transfer_anchor(primary, standby, certs / "server-ca.der")
            for name in ("sql-ca", "wal-ca"):
                transfer_anchor(standby, primary, certs / (name + ".der"))
            for node, names in [(primary, ("sql-ca", "wal-ca")), (standby, ("server-ca",))]:
                for name in names:
                    ssl(node, "x509", "-inform", "DER", "-in", certs / (name + ".der"),
                        "-out", certs / (name + ".pem"))

        roots = []
        for name in ("server-ca", "sql-ca", "wal-ca"):
            ssl(primary, "x509", "-in", certs / (name + ".pem"), "-pubkey", "-noout", "-out", certs / "public.pem")
            ssl(primary, "pkey", "-pubin", "-in", certs / "public.pem", "-outform", "DER", "-out", certs / "public.der")
            roots.append(file_sha(primary, certs / "public.der"))
        ca_file = certs / "client-authorities.pem"
        write(primary, ca_file, exec_in(primary, "cat", certs / "sql-ca.pem", certs / "wal-ca.pem"))
        builder = stage_dir / "bin/framework-pq-build-server-guard"
        exec_in(primary, builder, "--pg-config", PG / "pg_config", "--openssl-prefix", TOOLS / "openssl-server",
                "--output-directory", artifacts)
        guard = artifacts / "framework_pq_sql_guard.so"
        def check_guard(node, artifacts, guard):
            provenance = json.loads(exec_in(node, "cat", artifacts / "framework_pq_sql_guard.provenance.json"))
            assert (provenance["postgresql"], provenance["openssl"]) == ("19.0", "3.5.10+ds.1")
            assert provenance["supported_profiles"] == [
                "pq_sql_server_v1", "pq_sql_physical_loopback_v2",
                "pq_private_pair_staging_v3", "pq_sql_physical_private_v4", "pq_standby_reader_private_v5",
            ]
            assert provenance["sha256"]["artifact"] == file_sha(node, guard, "sha256")
            for path, field in [("server_guard.c", "guard_source"), ("private_pair.h", "private_pair_policy")]:
                source = ROOT / "lib/db_pq_server" / path
                assert provenance["sha256"][field] == hashlib.sha256(source.read_bytes()).hexdigest()

        check_guard(primary, artifacts, guard)

        init(primary, primary_db)
        owner_port = PORT
        bootstrap = f"listen_addresses=''\nunix_socket_directories='{primary_local}'\nport={owner_port}\nfsync=on\n"
        write(primary, primary_db / "postgresql.auto.conf", bootstrap)
        start(primary, primary_db, primary_log)
        ident = psql(primary, primary_local, "SELECT (pg_control_system()).system_identifier,"
                     "(pg_control_checkpoint()).timeline_id", port=owner_port).split("|")
        assert len(ident) == 2 and all(value.isdecimal() for value in ident)
        system, timeline = ident
        ctx = SimpleNamespace(engine=engine, hosts=hosts, primary=primary, standby=standby, app=app,
                              exec_in=exec_in, write=write, run=run, docker_target=docker_target,
                              docker_env=docker_env, docker_cli=docker_cli, stage=stage_dir, pg=PG, port=PORT,
                              system=system, timeline=timeline, await_value=await_value,
                              primary_db=primary_db, primary_local=primary_local, primary_log=primary_log,
                              standby_db=standby_db, standby_local=standby_local, standby_log=standby_log,
                              primary_sql=lambda statement, db="postgres": psql(primary, primary_local, statement,
                                                                                  db=db, port=owner_port),
                              start_primary=lambda: start(primary, primary_db, primary_log),
                              stop_primary=lambda: stop(primary, primary_db),
                              start_standby=lambda: start(standby, standby_db, standby_log),
                              stop_standby=lambda: stop(standby, standby_db))
        psql(primary, primary_local, """CREATE ROLE fw_guard_reader LOGIN;
          CREATE ROLE fw_wal_receiver LOGIN REPLICATION;
          REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
          GRANT CONNECT ON DATABASE postgres TO fw_guard_reader;
          CREATE TABLE public.fw_marker(id integer PRIMARY KEY, body text);
          INSERT INTO public.fw_marker VALUES(1,'cold-seed');
          CREATE TABLE public.fw_guard_observation(marker text, hidden text);
          INSERT INTO public.fw_guard_observation VALUES ('qualified','ungranted');
          GRANT SELECT(marker) ON public.fw_guard_observation TO fw_guard_reader;
          CREATE ROLE fw_wal_observer LOGIN""", port=owner_port)
        if args.qualify_standby:
            psql(primary, primary_local, f"""CREATE ROLE {STANDBY_ROLE} LOGIN;
              CREATE ROLE {WRONG_STANDBY_ROLE} LOGIN;
              GRANT CONNECT ON DATABASE postgres TO {STANDBY_ROLE}, {WRONG_STANDBY_ROLE};
              GRANT SELECT(marker) ON public.fw_guard_observation TO {STANDBY_ROLE}, {WRONG_STANDBY_ROLE};
              CREATE VIEW public.fw_v5_rotation_wait AS
                SELECT 'waiting'::text AS marker FROM pg_catalog.pg_sleep(30);
              GRANT SELECT(marker) ON public.fw_v5_rotation_wait TO {STANDBY_ROLE}""",
                 port=owner_port)
            if not args.qualify_fence:
                psql(primary, primary_local, """REVOKE EXECUTE ON FUNCTION pg_catalog.pg_control_system(),
                  pg_catalog.pg_control_checkpoint() FROM PUBLIC""", port=owner_port)
            if args.qualify_retained_floor:
                psql(primary, primary_local, f"""
                    CREATE FUNCTION public.fw_v5_floor_wait_marker() RETURNS text
                    LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog,pg_temp AS $$
                    BEGIN
                      PERFORM pg_catalog.pg_advisory_xact_lock(728001);
                      RAISE LOG 'FWPQ retained fixture row produced';
                      RETURN 'released row';
                    END $$;
                    CREATE FUNCTION public.fw_v5_floor_wait_login() RETURNS event_trigger
                    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
                    BEGIN
                      IF SESSION_USER = '{STANDBY_ROLE}' AND pg_catalog.pg_is_in_recovery() THEN
                        PERFORM pg_catalog.pg_advisory_xact_lock(728002);
                        RAISE LOG 'FWPQ retained warm login released';
                      END IF;
                    END $$;
                    CREATE EVENT TRIGGER fw_v5_floor_wait_login ON login
                      EXECUTE FUNCTION public.fw_v5_floor_wait_login();
                    CREATE VIEW public.fw_v5_floor_wait AS SELECT public.fw_v5_floor_wait_marker() AS marker;
                    REVOKE ALL ON FUNCTION public.fw_v5_floor_wait_marker() FROM PUBLIC;
                    GRANT EXECUTE ON FUNCTION public.fw_v5_floor_wait_marker() TO {STANDBY_ROLE};
                    GRANT SELECT(marker) ON public.fw_v5_floor_wait TO {STANDBY_ROLE}""", port=owner_port)
        psql(primary, primary_local, "CREATE DATABASE fw_wal_observer_db", port=owner_port)
        psql(primary, primary_local, """REVOKE ALL ON DATABASE fw_wal_observer_db FROM PUBLIC;
          GRANT CONNECT ON DATABASE fw_wal_observer_db TO fw_wal_observer;
          ALTER ROLE fw_wal_observer IN DATABASE fw_wal_observer_db SET default_transaction_read_only=on""", port=owner_port)
        run(primary, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", primary_local, "-p", owner_port,
            "-U", "fw_admin", "-d", "fw_wal_observer_db", "-f",
            stage_dir / "share/framework-db-pq-wal/observer/standby-identity.sql")
        if args.qualify_fence:
            def install_fence_observer():
                run(primary, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", primary_local,
                    "-p", owner_port, "-U", "fw_admin", "-d", "postgres", "-f",
                    stage_dir / "share/framework-db/read-fence-observer.sql")
            provision_fence(lambda statement: psql(primary, primary_local, statement, port=owner_port),
                            install_fence_observer, STANDBY_ROLE)
        if args.qualify_deploy_probe:
            def install_deploy(name):
                run(primary, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", primary_local,
                    "-p", owner_port, "-U", "fw_admin", "-d", "postgres", "-f",
                    stage_dir / "share/framework-db-pq" / name)
            provision_deploy(lambda statement: psql(primary, primary_local, statement, port=owner_port),
                             install_deploy, STANDBY_ROLE)
        if "provision" in hooks:
            hooks["provision"](ctx)
        stop(primary, primary_db)
        if args.separate_storage:
            def control(node, directory):
                data = dict(line.split(":", 1) for line in run(node, "pg_controldata", directory).splitlines()
                            if ":" in line)
                return tuple(data[field].strip() for field in (
                    "Database cluster state", "Database system identifier", "Latest checkpoint's TimeLineID",
                    "Latest checkpoint location",
                ))

            original = control(primary, primary_db)
            assert original[:3] == ("shut down", system, timeline)
            exec_in(primary, "test", "!", "-e", primary_db / "postmaster.pid")
            payload = receive(primary, "tar", "--format=ustar", "-C", QA, "-cf", "-", "primary-db",
                              limit=BACKUP_LIMIT)
            validate_backup(payload)
            received = exec_in(standby, "python3", "-B", "/fixture/private_bridge_transfer.py",
                               data=payload, binary=True).strip().decode("ascii")
            assert received == hashlib.sha256(payload).hexdigest()
            assert control(standby, standby_db) == original
        else:
            exec_in(primary, "cp", "-a", primary_db, standby_db)

        if args.qualify_fence:
            # Add the secret only after the cold seed is copied. It never
            # leaves the primary private data volume in a provisioning step.
            start(primary, primary_db, primary_log)
            protect_admin(exec_in, primary, PG, primary_local, owner_port, writer_passfile)
            stop(primary, primary_db)
            password_ready = True

        packer = stage_dir / "bin/framework-pq-pack-generation"
        def pack(name, root, login, database, cn, seq, label=None):
            bundle = artifacts / ((label or name) + ".bundle")
            purpose = ["--purpose", "wal-receiver"] if label is None and name == "wal" else []
            digest = exec_in(clients, packer, "--sequence", seq, "--address", HOSTS[0], "--port", PORT,
                             "--dns", "wal-primary.db.test", "--role", login, "--database", database, "--client-cn", cn,
                             "--server-ca", certs / "server-ca.der", "--client-ca", certs / (root + ".der"),
                             "--client-cert", certs / (name + ".der"), "--client-key", certs / (name + ".pk8"),
                             "--output", bundle, *purpose).strip()
            assert len(digest) == 96
            return bundle, digest
        wal_bundle = pack("wal", "wal-ca", ROLE, "replication", "framework-wal-receiver", 7)
        sql_bundle = pack("sql", "sql-ca", "fw_guard_reader", "postgres", "guard-client", 1)
        wrong_sql_bundle = (
            pack("cross-sql", "wal-ca", "fw_guard_reader", "postgres", "guard-client", 1)
            if args.qualify_sql else None
        )
        # Crossed roles for the SQL login: the WAL receiver's own valid certificate, and a SQL-CA
        # certificate carrying the WAL login's DN. Each asks for fw_guard_reader.
        crossed_sql_bundles = [] if not args.qualify_sql else [
            ("crossed role certificate (Host A, WAL certificate)",
             pack("wal", "wal-ca", "fw_guard_reader", "postgres", "framework-wal-receiver", 1, label="wal-as-sql")),
            ("crossed role certificate (Host A, SQL CA with WAL DN)",
             pack("cross-role", "sql-ca", "fw_guard_reader", "postgres", "framework-wal-receiver", 1)),
        ]
        if args.separate_storage:
            client_keys = [certs / (name + ".key") for name in ("sql-ca", "wal-ca", *client_names)]
            client_keys.extend(certs / (name + ".pk8") for name in client_names)
            client_keys.extend(path for path, _ in (wal_bundle, sql_bundle))
            if wrong_sql_bundle is not None:
                client_keys.append(wrong_sql_bundle[0])
            client_keys.extend(bundle for _, (bundle, _) in crossed_sql_bundles)
            for keeper, opposite, keys in (
                (primary, standby, [certs / "server-ca.key", certs / "server.key"]),
                (standby, primary, client_keys),
            ):
                for key in keys:
                    exec_in(keeper, "test", "-r", key)
                    exec_in(opposite, "test", "!", "-e", key, root=True)
        relay = stage_dir / "lib/framework-db-pq-wal/framework-pq-physical-relay"
        consumer = stage_dir / "libexec/private-relay-bridge-probe"
        def consumer_args(operation):
            base = ["env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
                    consumer, operation, system, timeline, PORT, *roots]
            return base if operation == "project" else [*base, floor_local, *wal_bundle, relay]
        projected, enrollment, snapshot = exec_in(primary, *consumer_args("project")).split("\n", 2)
        assert hashlib.sha384(snapshot.encode()).hexdigest() == projected
        write(primary, primary_db / "fw-pq-private-pair.conf", snapshot)
        write(primary, primary_db / "fw-pq-sql-policy.conf",
              f"version=4\nprivate_pair_sha384={projected}\nenrollment_sha384={enrollment}\n")
        for label, target in (("server-ca", "server"), ("sql-ca", "client"), ("wal-ca", "wal-client")):
            exec_in(primary, "cp", certs / (label + ".der"), primary_db / f"fw-pq-{target}-anchor.der")
        primary_local_hba = "local all fw_admin trust\n"
        if args.qualify_fence:
            primary_local_hba = (
                "local replication all reject\n"
                "local all fw_admin scram-sha-256\n"
                f"local postgres {WRITER} peer map=fw_fence_writer\n"
                + (f"local postgres {PRIMARY_READER} peer map=fw_deploy_reader\n"
                   if args.qualify_deploy_probe else "")
                + "".join(f"local postgres {role} peer map={name}\n" for role, name in hooks.get("local_peers", ()))
                + "local all all reject\n"
            )
        hba = (primary_local_hba
               + f"hostssl postgres fw_guard_reader {HOSTS[1]}/32 cert clientname=DN map=fw_pq_sql\n"
               f"hostssl replication {ROLE} {HOSTS[1]}/32 cert clientname=DN map=fw_pq_wal\n"
               f"host all all 0.0.0.0/0 reject\nhost replication all 0.0.0.0/0 reject\n")
        write(primary, primary_db / "pg_hba.conf", hba)
        writer_map = f"fw_fence_writer nobody {WRITER}\n" if args.qualify_fence else ""
        if args.qualify_deploy_probe:
            writer_map += f"fw_deploy_reader nobody {PRIMARY_READER}\n"
        writer_map += "".join(f"{name} nobody {role}\n" for role, name in hooks.get("local_peers", ()))
        write(primary, primary_db / "pg_ident.conf",
              "fw_pq_sql CN=guard-client fw_guard_reader\nfw_pq_wal CN=framework-wal-receiver fw_wal_receiver\n"
              + writer_map)
        directories = f"{primary_local},{WRITER_SOCKET}" if args.qualify_fence else str(primary_local)
        primary_logging = ["log_statement='all'"] if args.qualify_fence else []
        write(primary, primary_db / "postgresql.auto.conf", "\n".join([
            f"listen_addresses='{HOSTS[0]}'", f"port={PORT}", f"unix_socket_directories='{directories}'",
            "unix_socket_permissions=0700", f"shared_preload_libraries='{guard}'", "ssl=on",
            "ssl_sni=off", f"ssl_cert_file='{certs}/server.pem'", f"ssl_key_file='{certs}/server.key'",
            f"ssl_ca_file='{ca_file}'", "ssl_min_protocol_version='TLSv1.3'", "ssl_max_protocol_version='TLSv1.3'",
            "ssl_groups='MLKEM768'", "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'", "fsync=on",
            "log_replication_commands=on", "log_connections='receipt'", "log_line_prefix='%n %e %u %c '",
            *primary_logging, "",
        ]))
        start(primary, primary_db, primary_log)
        ctx.primary_sql = lambda statement, db="postgres": psql(primary, primary_local, statement, db=db, port=PORT)
        ctx.standby_sql = lambda statement, db="postgres": psql(standby, standby_local, statement, db=db)
        ctx.primary_log_text = lambda: exec_in(primary, "cat", primary_log)
        ctx.standby_log_text = lambda: exec_in(standby, "cat", standby_log)

        write(standby, standby_db / "standby.signal", "")
        write(standby, standby_db / "pg_hba.conf", "local all fw_admin trust\nlocal fw_wal_observer_db fw_wal_observer trust\n")
        write(standby, standby_db / "postgresql.auto.conf", "\n".join([
            "listen_addresses=''", f"unix_socket_directories='{standby_local}'", "unix_socket_permissions=0700",
            "port=5432", "ssl=off", "fsync=on", "hot_standby=on", "wal_receiver_status_interval=1",
            *primary_logging,
            f"primary_conninfo='host={relay_local} port=5432 user={ROLE} sslmode=disable gssencmode=disable "
            "min_protocol_version=3.0 max_protocol_version=3.0 application_name=framework_wal_receiver'", "",
        ]))
        standby_checks = None
        if args.qualify_standby:
            standby_checks = standby_sql(
                standby=standby, app=app, work=QA, stage=stage_dir, pg=PG,
                openssl=OPENSSL, server_openssl=TOOLS / "openssl-server", db=standby_db, log=standby_log,
                system=system, docker_target=docker_target, docker_env=docker_env, exec_in=exec_in, write=write,
                transfer_anchor=transfer_anchor, file_sha=file_sha,
                psql=lambda statement: psql(standby, standby_local, statement),
                start=lambda: start(standby, standby_db, standby_log),
                stop=lambda: stop(standby, standby_db),
                reload=lambda: run(standby, "pg_ctl", "-D", standby_db, "reload"),
                await_value=await_value,
                promote=lambda: run(standby, "pg_ctl", "-D", standby_db, "-w", "-t", 15, "promote"),
                artifact_file=check_guard,
                retained_floor_socket=standby_local if args.qualify_retained_floor else None,
            )
        deployment = None
        if args.qualify_deploy_probe:
            exec_in(standby, "touch", standby_log)
            deployment = deploy_checks(
                app=app, primary=primary, primary_socket=primary_local, admin_passfile=writer_passfile,
                docker_target=docker_target, docker_env=docker_env, stage=stage_dir, pg=PG, port=PORT,
                primary_sql=lambda statement: psql(primary, primary_local, statement, port=PORT),
                standby_sql=lambda statement: psql(standby, standby_local, statement),
                primary_log=lambda: exec_in(primary, "cat", primary_log),
                standby_log=lambda: exec_in(standby, "cat", standby_log),
                exec_in=exec_in, system=system, timeline=timeline, await_value=await_value,
                **standby_checks[3],
            )
            deployment.before_stream()
        init(standby, floor_db)
        write(standby, floor_db / "postgresql.auto.conf",
              f"listen_addresses=''\nunix_socket_directories='{floor_local}'\nport=5432\nfsync=on\n"
              "log_statement=all\nlog_line_prefix='%n '\n")
        start(standby, floor_db, QA / "floor.log")
        psql(standby, floor_local, "CREATE DATABASE fw_wal_policy")
        def authority(statement):
            return psql(standby, floor_local, statement, db="fw_wal_policy")
        authority("""REVOKE ALL ON DATABASE fw_wal_policy FROM PUBLIC;
          REVOKE ALL ON SCHEMA public FROM PUBLIC;
          CREATE ROLE fw_floor_reader LOGIN; CREATE ROLE fw_floor_writer LOGIN; CREATE ROLE fw_pair_provisioner LOGIN;
          GRANT CONNECT ON DATABASE fw_wal_policy TO fw_floor_reader, fw_floor_writer, fw_pair_provisioner;
          GRANT USAGE ON SCHEMA public TO fw_floor_reader, fw_floor_writer, fw_pair_provisioner""")
        for schema in ("wal-floor/schema.sql", "private-pair/schema.sql"):
            run(standby, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", floor_local, "-U", "fw_admin",
                "-d", "fw_wal_policy", "-f", stage_dir / "share/framework-db-pq" / schema)
        authority("BEGIN; SET LOCAL search_path=pg_catalog,pg_temp;\n" +
                  exec_in(standby, "cat", stage_dir / "share/framework-db-pq/wal-floor/reader-view.sql") + "COMMIT;")
        authority(f"""INSERT INTO public.fw_wal_floor VALUES ('{system}',{timeline},'{ROLE}','tested_primary',6,
          'fw_floor_reader','fw_floor_reader'::regrole::oid,'fw_floor_writer','fw_floor_writer'::regrole::oid);
          GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor,reader,reader_oid)
            ON public.fw_wal_floor TO fw_floor_reader;
          GRANT SELECT ON public.fw_wal_floor_reader TO fw_floor_reader;
          GRANT SELECT(binding_key,fingerprint,reader_login,reader_oid)
            ON public.fw_private_pair_binding TO fw_floor_reader;
          GRANT SELECT ON public.fw_private_pair_reader TO fw_floor_reader;
          GRANT INSERT(binding_key,fingerprint,reader_login) ON public.fw_private_pair_binding TO fw_pair_provisioner;
          GRANT SELECT(binding_key,fingerprint,reader_login,reader_oid,provisioner_login,provisioner_oid)
            ON public.fw_private_pair_binding TO fw_pair_provisioner;
          GRANT SELECT ON public.fw_private_pair_provisioner TO fw_pair_provisioner""")
        exec_in(standby, *consumer_args("establish"))
        class FixtureAuthority:
            socket = floor_local
        fields = startup_fields(FixtureAuthority(), QA, relay_local, *wal_bundle, *sql_bundle,
                                system, timeline, retries=0)
        fields.update(sql_role="fw_guard_reader", sql_sequence=1)
        config = QA / "owner.conf"
        write(standby, config, "".join(f"{key}={value}\n" for key, value in fields.items()))
        line = [docker_cli, *docker_target, "exec", "--user", "65534:65534", standby, "python3", "-B",
                "/fixture/fixture_unix_owner.py", relay_local, config, *consumer_args("serve")]
        def change_hba(content):
            previous = psql(primary, primary_local, "SELECT pg_conf_load_time()", port=PORT)
            write(primary, primary_db / "pg_hba.conf", content)
            run(primary, "pg_ctl", "-D", primary_db, "reload")
            await_value(lambda: psql(primary, primary_local, "SELECT pg_conf_load_time()", port=PORT) != previous,
                        "owned primary did not reload its HBA")

        start_command = "received replication command: START_REPLICATION"
        prefix_log = exec_in(primary, "cat", primary_log).count(start_command)
        change_hba(hba.replace(f"replication {ROLE} {HOSTS[1]}/32", f"replication {ROLE} {HOSTS[1]}/24"))
        with subprocess.Popen(list(map(str, line)), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=docker_env) as denied:
            try:
                await_value(lambda: exec_in(standby, "test", "-f", relay_local / "owner-ready") == "",
                            "owned refusal supervisor did not bind its Unix socket")
                start(standby, standby_db, standby_log)
                _, outcome = denied.communicate(timeout=8)
                denied_exit = denied.returncode
                assert denied.returncode == 0 and outcome == b"relay_refused\n"
            finally:
                if denied.poll() is None:
                    denied.kill()
                    denied.communicate(timeout=5)
        stop(standby, standby_db)
        broad_starts = exec_in(primary, "cat", primary_log).count(start_command) - prefix_log
        assert broad_starts == 0
        witness("over-broad /24 HBA rule", outcome=outcome.decode().strip(), exit=denied_exit,
                start_replication=broad_starts)
        change_hba(hba)
        sql_probe = stage_dir / "libexec/private-sql-bridge-probe"
        sql_helper = stage_dir / "lib/framework-db-pq/framework-pq-transport-helper"
        def sql_args(bundle):
            return ["env", "EIO_BACKEND=posix", "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib",
                    sql_probe, sql_helper, sql_local, *bundle]
        def refused_sql_login(name, bundle):
            start_at = len(exec_in(primary, "cat", primary_log))
            outcome = exec_in(standby, *sql_args(bundle)).strip()
            observed = exec_in(primary, "cat", primary_log)[start_at:]
            assert outcome == "refused", f"{name}: the SQL login was not refused"
            assert "FATAL:" in observed and "guard authorized" not in observed, f"{name}: no server refusal"
            witness(name, outcome=outcome, **sql_refusal_facts(observed, HOSTS[1]))
        if wrong_sql_bundle is not None:
            refused_sql_login("CA separation (SQL DN from the WAL CA)", wrong_sql_bundle)
        for name, bundle in crossed_sql_bundles:
            refused_sql_login(name, bundle)
        with ExitStack() as sessions:
            live = sessions.enter_context(subprocess.Popen(list(map(str, line)), stdout=subprocess.DEVNULL,
                                                           stderr=subprocess.PIPE, env=docker_env))
            sql_live = None
            try:
                await_value(lambda: exec_in(standby, "test", "-f", relay_local / "owner-ready") == "",
                            "owned supervisor did not bind its Unix socket")
                start(standby, standby_db, standby_log)
                def sender():
                    rows = psql(primary, primary_local, f"""SELECT r.pid FROM pg_stat_replication r
                        JOIN pg_stat_ssl s USING(pid) WHERE r.usename='{ROLE}' AND r.state='streaming'
                        AND r.client_addr='{HOSTS[1]}' AND s.ssl AND s.version='TLSv1.3'
                        AND s.cipher='TLS_AES_256_GCM_SHA384'""", port=PORT)
                    return rows if rows.isdecimal() else None
                initial = await_value(sender, "private TLS WAL sender did not enter CopyBoth")
                if args.qualify_sql:
                    command = [docker_cli, *docker_target, "exec", "-i", "--user", "65534:65534", standby,
                               *sql_args(sql_bundle), "--hold"]
                    sql_live = subprocess.Popen(list(map(str, command)), stdin=subprocess.PIPE,
                                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=docker_env)
                    assert select.select([sql_live.stdout], [], [], 8)[0] and sql_live.stdout.readline() == b"sql-live\n"
                    sql_peers = psql(primary, primary_local, f"""SELECT count(*) FROM pg_stat_activity a
                        JOIN pg_stat_ssl s USING(pid) WHERE a.usename='fw_guard_reader' AND a.datname='postgres'
                        AND a.client_addr='{HOSTS[1]}' AND s.ssl AND s.version='TLSv1.3'
                        AND s.cipher='TLS_AES_256_GCM_SHA384'""", port=PORT)
                    assert int(sql_peers) >= 1
                psql(primary, primary_local, "INSERT INTO public.fw_marker VALUES(2,'private-pair-replay')", port=PORT)
                flush = psql(primary, primary_local, "SELECT pg_current_wal_flush_lsn()", port=PORT)
                await_value(lambda: psql(standby, standby_local, f"""SELECT value FROM
                    (SELECT body AS value FROM public.fw_marker WHERE id=2) AS marker
                    WHERE pg_last_wal_receive_lsn()>='{flush}' AND pg_last_wal_replay_lsn()>='{flush}'""") == "private-pair-replay",
                    "private commit did not replay")
                assert sender() == initial
                if sql_live is not None:
                    before_denial = len(exec_in(primary, "cat", primary_log))
                    assert sql_live.communicate(b"continue\n", timeout=8) == (b"qualified\n", b"")
                    assert sql_live.returncode == 0
                    server_log = exec_in(primary, "cat", primary_log)[before_denial:]
                    assert re.search(r"(?m)^\S+ 42501 fw_guard_reader .*permission denied for table fw_guard_observation",
                                     server_log)
                starts = [line for line in exec_in(primary, "cat", primary_log).splitlines()
                          if start_command in line]
                assert len(starts) == prefix_log + 1
                start_time = float(starts[-1].split()[0])
                checks = [float(line.split()[0]) for line in exec_in(standby, "cat", QA / "floor.log").splitlines()
                          if 'FROM "public"."fw_private_pair_reader"' in line]
                # The broad-HBA control used one pre-launch read. A valid
                # stream adds two more before the first START_REPLICATION.
                assert sum(observed <= start_time for observed in checks) == 3
                standby_live = None
                if standby_checks is not None:
                    controls, hold, _, fence_arguments = standby_checks
                    controls(lambda statement: psql(primary, primary_local, statement, port=PORT),
                             standalone=not args.qualify_fence)
                    if args.qualify_fence:
                        qualify_fence(
                            app=app, docker_target=docker_target, docker_env=docker_env, stage=stage_dir,
                            writer_port=PORT, writer_passfile=writer_passfile, system=system, timeline=timeline,
                            **{key: fence_arguments[key] for key in ("pins", "candidate", "reader_socket")},
                            deploy_reader=PRIMARY_READER if deployment is not None else None,
                            local_peers=tuple(hooks.get("local_peers", ())),
                            exec_in=exec_in, run=run,
                            primary_sql=lambda statement: psql(primary, primary_local, statement, port=PORT),
                            standby_sql=lambda statement: psql(standby, standby_local, statement),
                            primary_log=lambda: exec_in(primary, "cat", primary_log),
                            standby_log=lambda: exec_in(standby, "cat", standby_log), await_value=await_value,
                        )
                    # The deployment view needs pg_control_system(), which the tenant checks
                    # revoke from the standby reader, so it runs first.
                    if deployment is not None:
                        deployment.during_stream()
                    if args.qualify_tenant:
                        qualify_tenant(
                            app=app, docker_target=docker_target, docker_env=docker_env, stage=stage_dir,
                            system=system, timeline=timeline,
                            retained=fence_arguments.get("retained"),
                            migrate=(lambda statement: hooks["migrate"](ctx, statement)) if "migrate" in hooks else None,
                            **{key: fence_arguments[key] for key in ("pins", "candidate", "reader_socket")},
                            exec_in=exec_in, await_value=await_value,
                            primary_sql=lambda statement: psql(primary, primary_local, statement, port=PORT),
                            standby_sql=lambda statement: psql(standby, standby_local, statement),
                            primary_log=lambda: exec_in(primary, "cat", primary_log),
                            standby_log=lambda: exec_in(standby, "cat", standby_log),
                        )
                    ctx.fence = fence_arguments
                    if "during_stream" in hooks:
                        hooks["during_stream"](ctx)
                    if "after_revocation" not in hooks:
                        standby_live = sessions.enter_context(hold())
                authority("UPDATE public.fw_wal_floor SET floor=7 WHERE endpoint_key='tested_primary'")
                _, outcome = live.communicate(timeout=8)
                assert live.returncode == 0 and outcome == b"generation_refused\n"
                await_value(lambda: psql(primary, primary_local, f"SELECT count(*) FROM pg_stat_replication WHERE usename='{ROLE}'",
                                          port=PORT) == "0", "revoked private sender did not stop")
                witness("revoked WAL generation", outcome=outcome.decode().strip(), exit=live.returncode,
                        senders=int(psql(primary, primary_local,
                                         f"SELECT count(*) FROM pg_stat_replication WHERE usename='{ROLE}'", port=PORT)))
                if "after_revocation" in hooks:
                    hooks["after_revocation"](ctx)
                    if standby_checks is not None:
                        standby_live = sessions.enter_context(standby_checks[1]())
                if standby_live is not None:
                    standby_checks[2](standby_live)
                if "after_promotion" in hooks:
                    hooks["after_promotion"](ctx)
            except (AssertionError, RuntimeError, subprocess.CalledProcessError):
                if live.poll() is not None:
                    _, diagnostic = live.communicate(timeout=1)
                    observed = diagnostic.decode().strip()
                    known = {"generation_refused", "relay_refused", "configuration", "floor_unavailable",
                             "floor_binding_missing", "unexpected_refusal", "staging_disabled"}
                    print(f"Owner exit {live.returncode}, result {observed if observed in known else 'unclassified'}",
                          file=sys.stderr)
                witnesses = [
                    ("private guard active", primary, primary_log, "FWPQ installed private-pair guard active"),
                    ("profile refused", primary, primary_log, "FWPQ login profile refused"),
                    ("physical authorized", primary, primary_log, "FWPQ installed physical WAL guard authorized"),
                    ("identified", primary, primary_log, "received replication command: IDENTIFY_SYSTEM"),
                    ("start", primary, primary_log, start_command),
                    ("TLS rejected", primary, primary_log, "could not accept SSL connection"),
                    ("binding reads", standby, QA / "floor.log", 'FROM "public"."fw_private_pair_reader"'),
                    ("receiver retry", standby, standby_log, "could not connect to the primary server"),
                ]
                for name, node, log, marker in witnesses:
                    print(f"{name}: {exec_in(node, 'cat', log).count(marker)}", file=sys.stderr)
                raise
            finally:
                if sql_live is not None and sql_live.poll() is None:
                    sql_live.kill()
                    sql_live.communicate(timeout=5)
                if live.poll() is None:
                    live.kill()
                    live.communicate(timeout=5)
        print("Owned Linux bridge admitted one observed private relay, replayed the commit, and closed it after revocation.")
        if args.qualify_sql:
            print("The installed SQL connector held its parameterized read during replay and witnessed SQLSTATE 42501.")
        if args.separate_storage:
            print("Each role kept a separate private volume and exposed only the approved cold backup and public anchors.")
        if args.qualify_standby:
            print("The separate app namespace read the enrolled recovering standby and refused role, HBA, and promotion drift.")
        if args.qualify_fence:
            print("One process-local fence refused a received but unreplayed write and returned it only through v5 after catch-up.")
        if deployment is not None:
            print("Installed v5 deployment probe qualified redacted approval, identity, deadline, lag and catch-up outcomes.")
        if engine.residuals:
            print(f"Residual {','.join(engine.residuals)}: {container_engine.NOOWNERS_STATEMENT}")
    finally:
        if hosts is not None:
            try:
                if nodes is not None and "secrets" in hooks:
                    hooks["secrets"](nodes)
            finally:
                # engine.cleanup removes only objects carrying this run's label and raises if a removal fails.
                removed = hosts.cleanup()
                hooks.get("cleaned", lambda removed: None)(removed)


if __name__ == "__main__":
    main()
