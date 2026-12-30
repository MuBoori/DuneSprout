"""Load the installed-builder artifact in owned PostgreSQL and use the installed connector."""
import argparse
from contextlib import contextmanager
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
from time import monotonic, sleep

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/pq_postgres"))
from pki_fixture import issue


def call(command, *, cwd, env, success=True, timeout=75):
    result = subprocess.run(command, cwd=cwd, env=env, capture_output=True,
                            text=True, timeout=timeout)
    if (result.returncode == 0) != success:
        raise AssertionError((Path(command[0]).name, result.returncode, result.stderr[-2000:]))
    return result


def start_optional(run, start, log):
    try:
        run(start)
    except AssertionError as error:
        raise AssertionError(log.read_text()[-1800:]) from error


def membership_controls(run, sql, log, observe, positive):
    def admin(statement):
        return run([*sql, "-c", statement]).stdout.strip()

    def refused(label):
        before = log.read_text()
        observe(label, *positive, "refused")
        after = log.read_text()
        assert after.count("FWPQ SQL guard login refused") == before.count("FWPQ SQL guard login refused") + 1, label
        assert after.count("FWPQ installed SQL guard authorized") == before.count("FWPQ installed SQL guard authorized"), label

    admin("""CREATE ROLE fw_read_group NOLOGIN;
        GRANT SELECT(marker) ON public.fw_guard_observation TO fw_read_group;
        GRANT fw_read_group TO fw_guard_reader WITH SET FALSE, INHERIT TRUE;
        REVOKE SELECT(marker) ON public.fw_guard_observation FROM fw_guard_reader""")
    observe("sql-inherited-reader", *positive, "qualified")
    admin("""GRANT SELECT(marker) ON public.fw_guard_observation TO fw_guard_reader;
        REVOKE fw_read_group FROM fw_guard_reader;
        CREATE ROLE fw_elevated_group NOLOGIN BYPASSRLS;
        CREATE ROLE fw_blocked_group NOLOGIN;
        CREATE ROLE fw_set_group NOLOGIN;
        GRANT fw_elevated_group TO fw_blocked_group, fw_set_group WITH SET TRUE, INHERIT FALSE;
        GRANT fw_blocked_group TO fw_guard_reader WITH SET FALSE, INHERIT TRUE""")
    assert admin("""SELECT pg_has_role('fw_guard_reader','fw_elevated_group','MEMBER')::text ||
          '|' || pg_has_role('fw_guard_reader','fw_elevated_group','SET')::text""") == "true|false"
    observe("sql-inert-attribute", *positive, "qualified")
    admin("GRANT fw_set_group TO fw_guard_reader WITH SET TRUE, INHERIT FALSE")
    assert admin("SELECT pg_has_role('fw_guard_reader','fw_elevated_group','SET')::text") == "true"
    refused("sql-elevated-diamond")
    admin("""REVOKE fw_set_group, fw_blocked_group FROM fw_guard_reader;
        GRANT fw_blocked_group TO fw_guard_reader WITH ADMIN TRUE, SET FALSE, INHERIT FALSE""")
    assert admin("""SELECT pg_has_role('fw_guard_reader','fw_blocked_group','MEMBER WITH ADMIN OPTION')::text ||
          '|' || pg_has_role('fw_guard_reader','fw_elevated_group','SET')::text""") == "true|false"
    refused("sql-admin-intermediary")
    admin("REVOKE fw_blocked_group FROM fw_guard_reader")
    observe("sql-groups-revoked", *positive, "qualified")

    roles = [f"fw_guard_chain_{index}" for index in range(32)]
    admin("; ".join(f"CREATE ROLE {role} NOLOGIN" for role in roles))
    members = ["fw_guard_reader", *roles]
    admin("; ".join(f"GRANT {role} TO {members[index]}" for index, role in enumerate(roles[:-1])))
    observe("sql-role-limit", *positive, "qualified")
    admin(f"GRANT {roles[-1]} TO {roles[-2]}")
    refused("sql-role-limit-exceeded")
    admin(f"REVOKE {roles[0]} FROM fw_guard_reader")

    nodes = [f"fw_guard_mesh_{index}" for index in range(17)]
    admin("; ".join(f"CREATE ROLE {role} NOLOGIN" for role in nodes))
    admin(f"GRANT {', '.join(nodes)} TO fw_guard_reader")
    grants = [f"GRANT {left} TO {right}" for index, left in enumerate(nodes) for right in nodes[index + 1:]]
    admin("; ".join(grants[:111]))
    observe("sql-edge-limit", *positive, "qualified")
    admin(grants[111])
    refused("sql-edge-limit-exceeded")
    admin(f"REVOKE {', '.join(nodes)} FROM fw_guard_reader")
    observe("sql-membership-restored", *positive, "qualified")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bindir", type=Path, required=True)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    parser.add_argument("--server-openssl-prefix", type=Path, required=True)
    parser.add_argument("--profile", choices=("dev", "release"), default="release")
    parser.add_argument("--jobs", type=int, choices=range(1, 4), default=3)
    parser.add_argument("--replay", action="store_true",
                        help="Qualify installed WAL replay and private relay staging on a real standby")
    parser.add_argument("--private-relay-stage", action="store_true",
                        help="Explicitly request the private staging checks included in --replay")
    args = parser.parse_args()
    if args.private_relay_stage and not args.replay:
        parser.error("--private-relay-stage requires --replay")
    with (tempfile.TemporaryDirectory(prefix="fw-pg-guard-", dir="/tmp") as temporary,
          tempfile.TemporaryDirectory(prefix=".fw-pg-guard-build-", dir=ROOT) as build):
        owned = Path(temporary).resolve()
        stage = owned / "stage"
        env = dict(os.environ, FRAMEWORK_OPENSSL_PREFIX=str(args.openssl_prefix.resolve()))
        env.pop("DUNE_BUILD_DIR", None)
        env.pop("OCAMLPATH", None)
        build = Path(build)
        options = ["--root", ".", "--build-dir", build.name, "--profile", args.profile]
        packages = ["framework-core", "framework-db", "framework-db-pq", "framework-db-pq-server"]
        if args.replay:
            packages.append("framework-db-pq-wal")
        call(["dune", "build", *options, "-j", str(args.jobs), *[p + ".install" for p in packages]], cwd=ROOT, env=env)
        call(["dune", "install", *options, "--prefix", stage, *packages], cwd=ROOT, env=env)
        env["OCAMLPATH"] = str(stage / "lib")
        resolved = call(["ocamlfind", "query", "framework-db-pq.operator"], cwd=owned, env=env)
        assert Path(resolved.stdout.strip()).resolve().is_relative_to(stage)
        source = owned / "probe.ml"
        shutil.copyfile(ROOT / "test/pq_sql_server/probe.ml", source)
        probe = owned / "probe"
        call(["ocamlfind", "ocamlopt", "-thread", "-w", "+8+74", "-warn-error", "+8+74",
              "-package", "framework-db-pq.operator,eio.unix,eio_main", "-linkpkg",
              source, "-o", probe], cwd=owned, env=env)
        projection_source = owned / "projection.ml"
        shutil.copyfile(ROOT / "test/pq_sql_server/private_pair_projection.ml", projection_source)
        projection = owned / "projection"
        call(["ocamlfind", "ocamlopt", "-thread", "-w", "+8+74", "-warn-error", "+8+74",
              "-package", "framework-db-pq.operator", "-linkpkg",
              projection_source, "-o", projection], cwd=owned, env=env)
        standby_source = owned / "standby_reader_probe.ml"
        shutil.copyfile(ROOT / "test/pq_sql_server/standby_reader_probe.ml", standby_source)
        standby_flags = ["ocamlfind", "ocamlopt", "-thread", "-w", "+8+74", "-warn-error", "+8+74",
                         "-package", "framework-db-pq.operator,eio_main"]
        call([*standby_flags, "-linkpkg", standby_source, "-o", owned / "standby_reader_probe"],
             cwd=owned, env=env)
        negative = owned / "standby_reader_negative.ml"
        for expression, diagnostic in (
            ("let leak (reader : R.t) = O.use reader", "O.connector"),
            ("let leak = R.use", "Unbound value R.use"),
        ):
            negative.write_text("module O = Framework_db_pq_operator\nmodule R = O.Standby_reader\n" + expression + "\n")
            refused = call([*standby_flags, "-c", negative], cwd=owned, env=env, success=False)
            assert diagnostic in refused.stderr
        stage_probe = None
        if args.replay:
            stage_source = owned / "private_relay_stage.ml"
            shutil.copyfile(ROOT / "test/pq_sql_server/private_relay_stage.ml", stage_source)
            stage_probe = owned / "private_relay_stage"
            call(["ocamlfind", "ocamlopt", "-thread", "-w", "+8+74", "-warn-error", "+8+74",
                  "-package", "framework-db-pq-wal.startup,eio_main", "-linkpkg",
                  stage_source, "-o", stage_probe], cwd=owned, env=env)
        qualify(args, owned, stage, probe, projection, stage_probe)


def qualify(args, owned, stage, probe, projection, stage_probe):
    pg, client_ssl, server_ssl = (path.resolve() for path in
        (args.pg_bindir, args.openssl_prefix, args.server_openssl_prefix))
    env = {"PATH": os.defpath, "LC_ALL": "C", "HOME": str(owned), "OPENSSL_CONF": "/dev/null"}
    run = partial(call, cwd=owned, env=env)
    ssl = lambda *arguments: run([client_ssl / "bin/openssl", *arguments])
    builder = stage / "bin/framework-pq-build-server-guard"
    deployment = owned / "deployment"
    deployment.mkdir(mode=0o700)
    arguments = ["--pg-config", pg / "pg_config", "--openssl-prefix", server_ssl,
                 "--output-directory", deployment]
    wrong = run([builder, "--pg-config", pg / "postgres", *arguments[2:]], success=False)
    assert "expected PostgreSQL 19.0 build tools" in wrong.stderr
    assert not list(deployment.iterdir())
    run([builder, *arguments])
    guard = deployment / "framework_pq_sql_guard.so"
    manifest = deployment / "framework_pq_sql_guard.provenance.json"
    record = json.loads(manifest.read_text())
    assert record["postgresql"] == "19.0" and record["openssl"] == "3.5.10+ds.1"
    assert record["profile"] == "pq_sql_server_v1"
    assert record["supported_profiles"] == [
        "pq_sql_server_v1", "pq_sql_physical_loopback_v2",
        "pq_private_pair_staging_v3", "pq_sql_physical_private_v4", "pq_standby_reader_private_v5",
    ]
    predicate = owned / "private-pair-predicate"
    installed_source = stage / "share/framework-db-pq-server"
    assert record["sha256"]["private_pair_policy"] == hashlib.sha256(
        (installed_source / "private_pair.h").read_bytes()).hexdigest()
    run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-I" + str(installed_source),
         ROOT / "test/pq_sql_server/private_pair_predicate.c", "-o", predicate])
    run([predicate])
    assert record["sha256"]["artifact"] == hashlib.sha256(guard.read_bytes()).hexdigest()
    assert record["sha256"]["postgres"] == hashlib.sha256((pg / "postgres").read_bytes()).hexdigest()
    assert str(owned) not in manifest.read_text() and str(pg) not in manifest.read_text()
    duplicate = run([builder, *arguments], success=False)
    assert "already exists" in duplicate.stderr
    assert record == json.loads(manifest.read_text())

    certificate = partial(issue, owned, ssl)
    certificate("server-ca", "guard-server-ca")
    certificate("server", "guard-server", "server-ca", "serverAuth", dns="guard.db.test")
    certificate("clients", "guard-client-ca")
    certificate("other-ca", "guard-other-ca")
    certificate("client", "guard-client", "clients", "clientAuth")
    certificate("wrong-dn", "wrong-dn", "clients", "clientAuth")
    certificate("wrong-anchor", "guard-client", "other-ca", "clientAuth")
    for name in ("server-ca", "clients", "other-ca", "client", "wrong-dn", "wrong-anchor"):
        (owned / (name + ".der")).chmod(0o600)
    for name in ("client", "wrong-dn", "wrong-anchor"):
        key = owned / (name + ".pk8")
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", owned / (name + ".key"), "-outform", "DER", "-out", key)
        key.chmod(0o600)

    data = owned / "db"
    sockets = owned / "local"
    sockets.mkdir(mode=0o700)
    log = owned / "server.log"
    run([pg / "initdb", "-D", data, "-U", "fw_admin", "--auth-local=trust",
         "--auth-host=reject", "--no-locale", "--encoding=UTF8"])
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        port = reserved.getsockname()[1]
    hba = data / "pg_hba.conf"
    rules = ("local all fw_admin trust\n"
             "hostssl postgres fw_guard_reader 127.0.0.1/32 cert clientname=DN map=fw_pq\n"
             "host all all 127.0.0.1/32 reject\n"
             "host replication all 127.0.0.1/32 reject\n")
    hba.write_text(rules)
    (data / "pg_ident.conf").write_text("fw_pq CN=guard-client fw_guard_reader\n"
                                      "fw_pq CN=wrong-dn fw_guard_reader\n")
    anchor = data / "fw-pq-client-anchor.der"
    shutil.copyfile(owned / "clients.der", anchor)
    anchor.chmod(0o600)
    native_policy = data / "fw-pq-sql-policy.conf"
    policy = ("version=1\nrole=fw_guard_reader\ndatabase=postgres\nclient_cn=guard-client\n"
              f"client_anchor_sha384={hashlib.sha384(anchor.read_bytes()).hexdigest()}\n")
    native_policy.write_text(policy)
    native_policy.chmod(0o600)
    config = data / "postgresql.auto.conf"
    default = "\n".join([
        "listen_addresses='127.0.0.1'", f"port={port}", f"unix_socket_directories='{sockets}'",
        "unix_socket_permissions=0700", f"shared_preload_libraries='{guard}'", "ssl=on",
        "ssl_sni=off", f"ssl_cert_file='{owned}/server.pem'", f"ssl_key_file='{owned}/server.key'",
        f"ssl_ca_file='{owned}/clients.pem'", "ssl_min_protocol_version='TLSv1.3'",
        "ssl_max_protocol_version='TLSv1.3'", "ssl_groups='MLKEM768'",
        "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'", "fsync=on", ""
    ])
    config.write_text(default)
    start = [pg / "pg_ctl", "-D", data, "-l", log, "-w", "-t", "10", "start"]
    stop = [pg / "pg_ctl", "-D", data, "-w", "-t", "10", "-m", "immediate", "stop"]
    try:
        native_policy.chmod(0o644)
        run(start, success=False)
        assert "FWPQ SQL guard private input refused" in log.read_text()
        native_policy.chmod(0o600)
        native_policy.write_text(policy + "role=alternate\n")
        run(start, success=False)
        assert "FWPQ SQL guard policy refused" in log.read_text()
        native_policy.write_text(policy)
        config.write_text(default.replace("ssl_groups='MLKEM768'", "ssl_groups='X25519'"))
        run(start, success=False)
        assert "FWPQ SQL guard TLS configuration refused" in log.read_text()
        config.write_text(default)
        native_policy.write_text(policy.rsplit("=", 1)[0] + "=" + "0" * 96 + "\n")
        run(start, success=False)
        assert "FWPQ SQL guard client anchor refused" in log.read_text()
        native_policy.write_text(policy)
        config.write_text(default.replace("/server.pem", "/client.pem").replace("/server.key", "/client.key"))
        run(start, success=False)
        assert "FWPQ SQL guard server certificate refused" in log.read_text()
        config.write_text(default)
        start_optional(run, start, log)
        assert "FWPQ installed SQL guard active" in log.read_text()
        sql = [pg / "psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-h", sockets,
               "-p", str(port), "-U", "fw_admin", "-d", "postgres"]
        assert run([*sql, "-c", "SHOW shared_preload_libraries"]).stdout.strip() == str(guard)
        run([*sql, "-c", """CREATE ROLE fw_guard_reader LOGIN;
           CREATE TABLE public.fw_guard_observation(marker text, hidden text);
           INSERT INTO public.fw_guard_observation VALUES ('qualified','ungranted');
           GRANT SELECT(marker) ON public.fw_guard_observation TO fw_guard_reader"""])
        helper = stage / "lib/framework-db-pq/framework-pq-transport-helper"
        packer = stage / "bin/framework-pq-pack-generation"
        parent = owned / "operator"
        parent.mkdir(mode=0o700)

        def pack(label, client, anchor_name, cn, dns, *, physical=False, sequence=1,
                 address="127.0.0.1", target_port=port, server_anchor="server-ca"):
            bundle = owned / (label + ".bundle")
            role, db = ("fw_wal_receiver", "replication") if physical else ("fw_guard_reader", "postgres")
            purpose = ["--purpose", "wal-receiver"] if physical else []
            approval = run([packer, "--sequence", str(sequence), "--address", address, "--port", str(target_port),
                           "--dns", dns, "--role", role, "--database", db,
                           "--client-cn", cn, "--server-ca", owned / (server_anchor + ".der"),
                           "--client-ca", owned / (anchor_name + ".der"),
                           "--client-cert", owned / (client + ".der"), "--client-key",
                           owned / (client + ".pk8"), "--output", bundle, *purpose]).stdout.strip()
            return bundle, approval

        def observe(label, client, anchor_name, cn, dns, outcome):
            bundle, approval = pack(label, client, anchor_name, cn, dns)
            observed = run([probe, helper, parent, bundle, approval]).stdout.strip()
            assert observed == outcome, (label, observed, outcome)

        positive = ("client", "clients", "guard-client", "guard.db.test")
        observe("approved", *positive, "qualified")
        observe("wrong-name", *positive[:3], "other.db.test", "refused")
        observe("wrong-dn", "wrong-dn", "clients", "wrong-dn", "guard.db.test", "refused")
        observe("wrong-anchor", "wrong-anchor", "other-ca", "guard-client", "guard.db.test", "refused")
        assert log.read_text().count("FWPQ installed SQL guard authorized") == 1
        for attribute in ("REPLICATION", "CREATEDB", "CREATEROLE", "BYPASSRLS"):
            run([*sql, "-c", f"ALTER ROLE fw_guard_reader {attribute}"])
            try:
                before = log.read_text().count("FWPQ SQL guard login refused")
                observe("sql-role-" + attribute.lower(), *positive, "refused")
                assert log.read_text().count("FWPQ SQL guard login refused") == before + 1, attribute
            finally:
                run([*sql, "-c", f"ALTER ROLE fw_guard_reader NO{attribute}"])

        hba.write_text("local all fw_guard_reader trust\n" +
                       "host postgres fw_guard_reader 127.0.0.1/32 trust\n" + rules)
        reload_hba(run, pg, data, sql)
        local = [*sql, "-c", "SELECT 'refused'"]
        local[local.index("fw_admin")] = "fw_guard_reader"
        plaintext = [pg / "psql", "-XqAt", "-d",
                     f"host=127.0.0.1 port={port} dbname=postgres user=fw_guard_reader "
                     "sslmode=disable gssencmode=disable", "-c", "SELECT 'refused'"]
        assert "FWPQ SQL guard login refused" in run(local, success=False).stderr
        assert "FWPQ SQL guard login refused" in run(plaintext, success=False).stderr
        assert log.read_text().count("FWPQ installed SQL guard authorized") == 1
        hba.write_text(rules)
        reload_hba(run, pg, data, sql)
        membership_controls(run, sql, log, observe, positive)
        restart_without_catalog_cache(run, pg, data, start)
        observe("cold-sql", *positive, "qualified")
        run(stop)
        combined(args, owned, stage, data, pg, sockets, run, env, ssl, certificate, config, default,
                 hba, rules, log, start, stop, sql, native_policy, policy, port, pack, observe, probe,
                 helper, parent, stage_probe)
        run(stop)
        from private_pair_staging import staged_private_pair
        staged_private_pair(owned, data, sockets, log, run, ssl, projection, native_policy, config, start, port)
    finally:
        if (data / "postmaster.pid").exists():
            run(stop)
    print("PG19 loaded the staged SQL guard. Installed connector authenticated; startup, peer and non-certificate controls refused.")


def restart_without_catalog_cache(run, pg, data, start):
    # An admin SQL readiness probe would rebuild the shared index descriptors.
    run([pg / "pg_ctl", "-D", data, "-w", "-m", "fast", "stop"])
    run(start)
    assert not (data / "global/pg_internal.init").exists()


def reload_hba(run, pg, data, sql):
    before_reload = run([*sql, "-c", "SELECT pg_conf_load_time()"]).stdout
    run([pg / "pg_ctl", "-D", data, "reload"])
    deadline = monotonic() + 5
    while run([*sql, "-c", "SELECT pg_conf_load_time()"]).stdout == before_reload:
        assert monotonic() < deadline, "owned HBA reload did not settle"
        sleep(0.01)


@contextmanager
def held_sql(probe, helper, parent, bundle, approval, env, owned):
    with subprocess.Popen([probe, helper, parent, bundle, approval, "--hold"], env=env, cwd=owned,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as live:
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(live.stdout, selectors.EVENT_READ)
                assert selector.select(10), "SQL admission did not reach the overlap barrier"
            assert live.stdout.readline().strip() == b"sql-live"
            yield
            assert live.poll() is None
            live.stdin.write(b"continue\n")
            live.stdin.flush()
            assert live.communicate(timeout=8) == (b"qualified\n", b"")
            assert live.returncode == 0
        finally:
            if live.poll() is None:
                live.kill()
                live.communicate(timeout=5)


def combined(args, owned, stage, data, pg, sockets, run, env, ssl, certificate, config, default,
             hba, rules, log, start, stop, sql, native_policy, policy, port, pack, observe, probe,
             helper, parent, stage_probe):
    wal_role, wal_cn, dns = "fw_wal_receiver", "framework-wal-receiver", "wal-primary.db.test"
    certificate("wal-server", "guard-server", "server-ca", "serverAuth", dns=dns)
    certificate("wal", wal_cn, "other-ca", "clientAuth")
    certificate("cross-wal", wal_cn, "clients", "clientAuth")
    certificate("cross-sql", "guard-client", "other-ca", "clientAuth")
    clients = ["wal", "cross-wal", "cross-sql"]
    if stage_probe is not None:
        certificate("wrong-wal-name", "other-wal-peer", "other-ca", "clientAuth")
        clients.append("wrong-wal-name")
    for name in clients:
        (owned / (name + ".der")).chmod(0o600)
        key = owned / (name + ".pk8")
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", owned / (name + ".key"),
            "-outform", "DER", "-out", key)
        key.chmod(0o600)
    authorities = owned / "combined-ca.pem"
    authorities.write_bytes((owned / "clients.pem").read_bytes() + (owned / "other-ca.pem").read_bytes())
    config.write_text(default.replace("/server.pem", "/wal-server.pem")
                      .replace("/server.key", "/wal-server.key").replace("/clients.pem", "/combined-ca.pem"))
    combined_rules = rules.replace("map=fw_pq\n", "map=fw_pq_sql\n").replace(
        "host all all 127.0.0.1/32 reject\n",
        f"hostssl replication {wal_role} 127.0.0.1/32 cert clientname=DN map=fw_pq_wal\n"
        f"hostssl postgres {wal_role} 127.0.0.1/32 cert clientname=DN map=fw_pq_wal\n"
        "host all all 127.0.0.1/32 reject\n")
    hba.write_text(combined_rules)
    (data / "pg_ident.conf").write_text("fw_pq_sql CN=guard-client fw_guard_reader\n"
                                       f"fw_pq_wal CN={wal_cn} {wal_role}\n")
    wal_anchor = data / "fw-pq-wal-client-anchor.der"
    def provision(source):
        shutil.copyfile(owned / source, wal_anchor)
        wal_anchor.chmod(0o600)
        native_policy.write_text(policy.replace("version=1", "version=2") +
            f"wal_role={wal_role}\nwal_client_cn={wal_cn}\n"
            f"wal_client_anchor_sha384={hashlib.sha384(wal_anchor.read_bytes()).hexdigest()}\n")

    # A new self-signed certificate around the SQL CA's key is still the
    # same trust authority. DER inequality cannot admit it as the WAL CA.
    ssl("req", "-new", "-x509", "-key", "clients.key", "-subj", "/CN=independent-name",
        "-days", "2", "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign", "-out", "same-key.pem")
    ssl("x509", "-in", "same-key.pem", "-outform", "DER", "-out", "same-key.der")
    assert (owned / "same-key.der").read_bytes() != (owned / "clients.der").read_bytes()
    provision("same-key.der")
    run(start, success=False)
    assert "FWPQ combined guard authorities overlap" in log.read_text()
    provision("other-ca.der")
    start_optional(run, start, log)
    assert "FWPQ installed combined guard active" in log.read_text()
    run([*sql, "-c", f"""CREATE ROLE {wal_role} LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
        REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
        GRANT CONNECT ON DATABASE postgres TO fw_guard_reader"""])
    identity = run([*sql, "-c", "SELECT (pg_control_system()).system_identifier,"
                    " (pg_control_checkpoint()).timeline_id"]).stdout.strip().split("|")
    assert len(identity) == 2 and all(value.isdecimal() for value in identity)

    # The existing loopback physical probe exercises the real authenticated
    # startup and IDENTIFY_SYSTEM path with a bundle from the installed packer.
    # Its nonphysical controls use the same TLS profile and exactly one
    # alternate PostgreSQL startup mode each.
    native = ROOT / "lib/db_pq/native"
    ssl_prefix = args.openssl_prefix.resolve()
    common = ["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-DFWPQ_WAL_FIXTURE",
              "-I" + str(ssl_prefix / "include"),
              *[native / name for name in ("wal_relay.c", "profile.c", "mutual.c", "generation.c")],
              ssl_prefix / "lib/libssl.a", ssl_prefix / "lib/libcrypto.a",
              *(["-ldl", "-pthread"] if sys.platform.startswith("linux") else [])]
    physical = owned / "wal-bound-probe"
    run([*common, "-DFWPQ_WAL_BOUND_BUNDLE", "-o", physical])
    modes = owned / "mode-credentials"
    modes.mkdir(mode=0o700)
    for name, target in (("wal.der", "identity.der"), ("wal.pk8", "identity.pk8"),
                         ("other-ca.der", "authority.der"), ("server-ca.der", "server-authority.der")):
        shutil.copyfile(owned / name, modes / target)
        (modes / target).chmod(0o600)
    (modes / "endpoint.port").write_bytes(struct.pack("!H", port))
    (modes / "endpoint.port").chmod(0o600)
    mode_refusals = log.read_text().count("FWPQ login profile refused")
    for mode in (1, 2):
        exe = owned / f"nonphysical-{mode}"
        run([*common, f"-DFWPQ_WAL_SERVER_CONTROL={mode}", "-o", exe])
        assert run([exe, modes, str(port)]).stdout.strip() == "server_refused_nonphysical_mode"
    assert log.read_text().count("FWPQ login profile refused") == mode_refusals + 2

    fields = [("user", wal_role), ("database", "replication"),
              ("application_name", "framework_wal_receiver"), ("replication", "true")]
    startup = b"".join(key.encode() + b"\0" + value.encode() + b"\0" for key, value in fields) + b"\0"
    startup = struct.pack("!II", len(startup) + 8, 196608) + startup

    def identify(label, client, authority, expected):
        bundle, approval = pack(label, client, authority, wal_cn, dns, physical=True)
        result = subprocess.run([physical, bundle, approval, *identity, "1"], cwd=owned, env=env,
                                input=startup, capture_output=True, timeout=10)
        assert (result.returncode, result.stdout.strip()) == expected, (label, result.returncode)
        assert not result.stderr

    bundle, approval = pack("v2-sql", "client", "clients", "guard-client", dns)
    for label, selector in (("subnet", "127.0.0.0/8"), ("samehost", "samehost")):
        hba.write_text(combined_rules.replace("127.0.0.1/32 cert", selector + " cert"))
        reload_hba(run, pg, data, sql)
        before = log.read_text().count("FWPQ login profile refused")
        observe("v2-sql-hba-" + label, "client", "clients", "guard-client", dns, "refused")
        identify("v2-wal-hba-" + label, "wal", "other-ca", (4, b""))
        assert log.read_text().count("FWPQ login profile refused") == before + 2
    hba.write_text(combined_rules)
    reload_hba(run, pg, data, sql)
    with held_sql(probe, helper, parent, bundle, approval, env, owned):
        identify("v2-wal", "wal", "other-ca", (0, b"physical_principal_identified"))

    before = log.read_text().count("FWPQ login profile refused")
    observe("v2-cross-sql", "cross-sql", "other-ca", "guard-client", dns, "refused")
    identify("v2-cross-wal", "cross-wal", "clients", (4, b""))
    assert log.read_text().count("FWPQ login profile refused") == before + 2
    run([*sql, "-c", "CREATE ROLE fw_sql_group NOLOGIN; GRANT fw_sql_group TO fw_guard_reader"])
    observe("v2-sql-unrelated-group", "client", "clients", "guard-client", dns, "qualified")
    for label, member in (("direct", "fw_guard_reader"), ("indirect", "fw_sql_group")):
        run([*sql, "-c", f"GRANT {wal_role} TO {member}"])
        before = log.read_text().count("FWPQ login profile refused")
        observe("v2-sql-wal-" + label, "client", "clients", "guard-client", dns, "refused")
        assert log.read_text().count("FWPQ login profile refused") == before + 1
        run([*sql, "-c", f"REVOKE {wal_role} FROM {member}"])
        observe("v2-sql-restored-" + label, "client", "clients", "guard-client", dns, "qualified")
    run([*sql, "-c", "CREATE ROLE fw_extra_membership NOLOGIN"])
    changes = [(flag.lower(), f"ALTER ROLE {wal_role} {flag}", f"ALTER ROLE {wal_role} NO{flag}")
               for flag in ("CREATEDB", "CREATEROLE", "BYPASSRLS")]
    changes.append(("membership", f"GRANT fw_extra_membership TO {wal_role}",
                    f"REVOKE fw_extra_membership FROM {wal_role}"))
    refusals = log.read_text().count("FWPQ login profile refused")
    for label, grant, revoke in changes:
        run([*sql, "-c", grant])
        identify("v2-wal-" + label, "wal", "other-ca", (4, b""))
        run([*sql, "-c", revoke])
    assert log.read_text().count("FWPQ login profile refused") == refusals + len(changes)
    restart_without_catalog_cache(run, pg, data, start)
    identify("v2-wal-restored", "wal", "other-ca", (0, b"physical_principal_identified"))
    run([*sql, "-c", f"ALTER ROLE {wal_role} NOREPLICATION"])
    identify("v2-revoked-wal", "wal", "other-ca", (4, b""))
    observe("v2-sql-still-live", "client", "clients", "guard-client", dns, "qualified")
    assert log.read_text().count("FWPQ installed physical WAL guard authorized") == 2
    print("One owned PG19 primary admitted overlapping SQL and certified physical identity checks; cross-purpose controls refused.")
    if args.replay:
        from combined_replay import qualify_replay
        run([*sql, "-c", f"ALTER ROLE {wal_role} REPLICATION"])
        physical_bundle = pack("v2-wal-stream", "wal", "other-ca", wal_cn, dns, physical=True, sequence=7)
        private_stage = None
        if stage_probe is not None:
            from private_pair_staging import anchor_spki
            def private_bundle(label, *, address="172.30.249.10", target_port=port,
                               server_anchor="server-ca", who="wal", authority="other-ca", name=dns,
                               client_name=wal_cn):
                return pack("v3-" + label, who, authority, client_name, name, physical=True, sequence=7,
                            address=address, target_port=target_port, server_anchor=server_anchor)
            cases = [
                ("valid", private_bundle("valid"), "staging_disabled"),
                ("wrong address", private_bundle("address", address="172.30.249.12"), "relay_refused"),
                ("loopback", physical_bundle, "relay_refused"),
                ("wrong port", private_bundle("port", target_port=1), "relay_refused"),
                ("wrong server name", private_bundle("dns", name="other.db.test"), "relay_refused"),
                ("wrong server anchor", private_bundle("server-ca", server_anchor="clients"), "relay_refused"),
                ("wrong WAL anchor", private_bundle("wal-ca", who="cross-wal", authority="clients"), "relay_refused"),
                ("wrong client name", private_bundle("wal-cn", who="wrong-wal-name", client_name="other-wal-peer"),
                 "relay_refused"),
            ]
            roots = anchor_spki(owned, ssl)
            private_stage = (stage_probe, cases, roots)
        qualify_replay(owned, stage, pg, sockets, env, run, sql, port, identity, startup, physical_bundle,
                       (bundle, approval), lambda: held_sql(probe, helper, parent, bundle, approval, env, owned),
                       private_stage=private_stage)


if __name__ == "__main__":
    main()
