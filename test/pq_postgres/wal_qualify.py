"""Qualify only physical startup/authentication using a disposable PG19 primary."""

import argparse
from contextlib import contextmanager
from functools import partial
import os
from pathlib import Path
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
from time import monotonic, sleep

from pki_fixture import issue
from qualify import run

ROLE = "fw_wal_receiver"
CN = "framework-wal-receiver"
DNS = "wal-primary.db.test"
FIXED = [("user", ROLE), ("database", "replication"), ("application_name", "framework_wal_receiver")]


def startup(fields):
    payload = b"".join(key.encode("ascii") + b"\0" + value.encode("ascii") + b"\0"
                       for key, value in fields) + b"\0"
    return struct.pack("!II", len(payload) + 8, 196608) + payload


def reserve_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("pg-bindir", "openssl-prefix", "server-openssl-prefix"):
        parser.add_argument("--" + key, required=True, type=Path)
    variants = parser.add_mutually_exclusive_group()
    variants.add_argument("--stream", action="store_true", help="Exercise the disposable physical standby")
    variants.add_argument("--supervise", action="store_true", help="Exercise bounded supervision of an owned standby")
    parser.add_argument("--reseed", action="store_true", help="Qualify an explicit fresh cold seed after retention loss")
    parser.add_argument("--measure-listener-floor", action="store_true",
                        help="Measure paced replay and active floor statements in the owned listener")
    parser.add_argument("--qualify-seed-recovery", action="store_true", help="Qualify offline boot WAL staging")
    parser.add_argument("--rotate-receiver", action="store_true", help="Qualify acknowledged listener rotation")
    parser.add_argument("--listen-receiver", action="store_true", help="Qualify the installed listening service")
    parser.add_argument("--observe-receiver", action="store_true", help="Qualify early standby SQL receiver observation")
    parser.add_argument("--installed-owner", type=Path,
                        help="Qualify the stage-installed inherited socket owner")
    parser.add_argument("--installed-relay", type=Path, help="Use the stage-installed physical relay for policy adoption")
    parser.add_argument("--physical-packer", type=Path, help="Qualify purpose-bound WAL credentials with the installed packer")
    parser.add_argument("--adopt-policy", action="store_true",
                        help="Adopt the independently compiled WAL operator policy during supervision")
    parser.add_argument("--measure-replay", action="store_true", help="Measure durable writes through verified standby visibility")
    args = parser.parse_args()
    if args.qualify_seed_recovery and (not args.listen_receiver or args.rotate_receiver or args.measure_listener_floor):
        parser.error("--qualify-seed-recovery requires the installed observed listener alone")
    if args.rotate_receiver and (not args.listen_receiver or args.measure_listener_floor):
        parser.error("--rotate-receiver requires --listen-receiver without floor measurement")
    if args.measure_listener_floor and not args.listen_receiver:
        parser.error("--measure-listener-floor requires --listen-receiver")
    if args.listen_receiver and not args.observe_receiver:
        parser.error("--listen-receiver requires --observe-receiver")
    if args.observe_receiver and not args.installed_owner:
        parser.error("--observe-receiver requires --installed-owner")
    if (args.installed_relay or args.installed_owner) and not args.adopt_policy:
        parser.error("Installed relay and owner qualification requires --adopt-policy")
    if args.installed_owner and (args.installed_relay or args.measure_replay):
        parser.error("--installed-owner is a separate qualification scenario")
    if args.measure_replay and not args.adopt_policy:
        parser.error("--measure-replay requires --adopt-policy")
    if args.adopt_policy and not (args.supervise and args.physical_packer):
        parser.error("--adopt-policy requires --supervise and --physical-packer")
    if args.reseed and not args.stream:
        parser.error("--reseed requires --stream")
    pg, client_ssl, server_ssl = (path.resolve() for path in
                                   (args.pg_bindir, args.openssl_prefix, args.server_openssl_prefix))
    src = Path(__file__).resolve().parent
    native = src.parents[1] / "lib/db_pq/native"
    with tempfile.TemporaryDirectory(prefix="fw-pq-wal-", dir="/tmp") as scratch:
        work = Path(scratch).resolve()
        env = {"PATH": os.defpath, "LC_ALL": "C", "HOME": str(work), "OPENSSL_CONF": "/dev/null"}
        call = lambda argv, **kw: run(argv, env=env, cwd=work, **kw)
        ssl = lambda *argv: call([client_ssl / "bin/openssl", *argv])
        if (call([pg / "postgres", "--version"]) != "postgres (PostgreSQL) 19.0"
                or not ssl("version").startswith("OpenSSL 3.5.10+ds.1 ")):
            raise RuntimeError("Unexpected qualified toolchain")

        linux = sys.platform.startswith("linux")
        library = "wal_guard.so" if linux else "wal_guard.dylib"
        shared = ["-shared"] if linux else ["-bundle", "-undefined", "dynamic_lookup"]
        definitions = ["-DFWPQ_WAL_FIXTURE", "-I" + str(native)]
        call(["cc", "-fPIC", *shared, *definitions, "-I" + call([pg / "pg_config", "--includedir-server"]),
              "-I" + str(server_ssl / "include"), src / "server_guard.c", "-L" + str(server_ssl / "lib"),
              "-lssl", "-lcrypto", "-o", library], timeout=60)
        binaries = [("wal-probe", []), ("sql-control", ["-DFWPQ_WAL_SERVER_CONTROL=1"]),
                    ("logical-control", ["-DFWPQ_WAL_SERVER_CONTROL=2"])]
        if args.physical_packer:
            binaries.append(("wal-bound-probe", ["-DFWPQ_WAL_BOUND_BUNDLE"]))
        if args.stream:
            binaries.append(("wal-stream", ["-DFWPQ_WAL_STREAM"]))
        if args.supervise:
            binaries.append(("wal-supervised", ["-DFWPQ_WAL_STREAM", "-DFWPQ_WAL_SUPERVISED"]))
        if args.adopt_policy:
            binaries.append(("wal-bound-supervised",
                             ["-DFWPQ_WAL_STREAM", "-DFWPQ_WAL_SUPERVISED", "-DFWPQ_WAL_BOUND_BUNDLE"]))
        for exe, mode in binaries:
            call(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", *definitions, *mode,
                  "-I" + str(client_ssl / "include"), native / "wal_relay.c", native / "profile.c", native / "mutual.c", native / "generation.c",
                  client_ssl / "lib/libssl.a", client_ssl / "lib/libcrypto.a",
                  *(["-ldl", "-pthread"] if linux else []), "-o", exe], timeout=60)

        credentials = work / "credentials"
        credentials.mkdir(mode=0o700)
        physical = startup([*FIXED, ("replication", "true")])

        def probe(exe, port, *, data=b"", expected=0, result="", system="1", timeline="1",
                  material=credentials, pinned_port=None):
            endpoint = material / "endpoint.port"
            endpoint.write_bytes(struct.pack("!H", port if pinned_port is None else pinned_port))
            endpoint.chmod(0o600)
            command = [work / exe, material, str(port)]
            if exe == "wal-probe":
                command += [system, timeline]
            p = subprocess.run(command, cwd=work, env=env, input=data, capture_output=True, timeout=10)
            if p.returncode != expected or p.stdout.decode("ascii").strip() != result or p.stderr:
                raise RuntimeError(f"Unexpected {exe} result: status {p.returncode}, {p.stdout[:90]!r}")

        with socket.socket() as observer:
            observer.bind(("127.0.0.1", 0))
            observer.listen(1)
            port = observer.getsockname()[1]
            malformed = (
                startup(FIXED),
                startup([*FIXED, ("replication", "database")]),
                startup([*FIXED, ("replication", "false")]),
                startup([*FIXED, ("replication", "true"), ("replication", "true")]),
                startup([*FIXED, ("replication", "true"), ("options", "-c search_path=public")]),
                startup([("user", "unrelated"), *FIXED[1:], ("replication", "true")]),
                startup([("database", "postgres"), FIXED[0], FIXED[2], ("replication", "true")]),
                physical[:-1], physical + b"x", struct.pack("!II", 257, 196608),
                struct.pack("!II", 8, 80877103),
                struct.pack("!IIII", 16, 80877102, 0, 0),
                physical[:4] + struct.pack("!I", 196610) + physical[8:],
            )
            for frame in malformed:
                probe("wal-probe", port, data=frame, expected=2, result="physical_startup_refused")
                if select.select([observer], [], [], 0)[0]:
                    raise RuntimeError("Rejected StartupMessage caused TCP egress")
            probe("wal-probe", port, data=physical, expected=2, result="endpoint_refused",
                  pinned_port=1 if port != 1 else 2)
            if select.select([observer], [], [], 0)[0]:
                raise RuntimeError("Mismatched port binding caused TCP egress")
        print("Physical startup and endpoint gates refused malformed or unapproved requests before TCP.", flush=True)

        make = partial(issue, work, ssl)
        make("primary-root", "wal primary authority")
        make("wal-server", "wal primary", "primary-root", "serverAuth", dns=DNS)
        make("wrong-server", "wal primary", "primary-root", "serverAuth", dns="elsewhere.db.test")
        make("rsa-server", "wal primary", "primary-root", "serverAuth", dns=DNS, algorithm="RSA")
        make("client-root", "wal receiver authority")
        make("wal-client", CN, "client-root", "clientAuth")
        for input_, output in (("primary-root.der", "server-authority.der"),
                               ("client-root.der", "authority.der"), ("wal-client.der", "identity.der")):
            shutil.copyfile(work / input_, credentials / output)
            (credentials / output).chmod(0o600)
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "wal-client.key", "-outform", "DER",
            "-out", str(credentials / "identity.pk8"))
        (credentials / "identity.pk8").chmod(0o600)
        if args.physical_packer:
            packer = args.physical_packer.resolve()
            helper = packer.parents[1] / "lib/framework-db-pq/framework-pq-transport-helper"

            def pack(path, port, *, role=ROLE, sequence="7", purpose=True):
                args_ = [packer, "--address", "127.0.0.1", "--port", str(port), "--dns", DNS,
                         "--role", role, "--database", "replication", "--client-cn", CN,
                         "--server-ca", credentials / "server-authority.der",
                         "--client-ca", credentials / "authority.der", "--client-cert", credentials / "identity.der",
                         "--client-key", credentials / "identity.pk8", "--sequence", sequence, "--output", path]
                if purpose:
                    args_ += ["--purpose", "wal-receiver"]
                digest = call(args_)
                if not re.fullmatch(r"[a-f0-9]{96}", digest):
                    raise RuntimeError("Invalid installed packer result")
                return digest

            def bound(path, digest, *, system="1", timeline="1", sequence="7", code=2,
                      result="physical_bundle_refused"):
                command = [work / "wal-bound-probe", path, digest, system, timeline, sequence]
                probe_result = subprocess.run(command, cwd=work, env=env, input=physical,
                                              capture_output=True, timeout=10)
                if (probe_result.returncode, probe_result.stdout.decode().strip(), probe_result.stderr) != (code, result, b""):
                    raise RuntimeError("Unexpected purpose-bound physical admission decision")

            with socket.socket() as observer:
                observer.bind(("127.0.0.1", 0))
                observer.listen(1)
                observer_port = observer.getsockname()[1]
                physical_path, sql_path = work / "physical.bundle", work / "sql.bundle"
                approved_digest = pack(physical_path, observer_port)
                sql_digest = pack(sql_path, observer_port, purpose=False)
                wrong_role = work / "wrong-role.bundle"
                wrong_role_digest = pack(wrong_role, observer_port, role="fw_other")
                wrong_sequence = work / "wrong-generation.bundle"
                wrong_sequence_digest = pack(wrong_sequence, observer_port, sequence="8")
                substituted = work / "substituted.bundle"
                shutil.copyfile(physical_path, substituted)
                altered = bytearray(substituted.read_bytes())
                altered[-1] ^= 1
                substituted.write_bytes(altered)
                substituted.chmod(0o600)
                alias = work / "alias.bundle"
                alias.symlink_to(physical_path)
                for path, digest in ((substituted, approved_digest), (sql_path, sql_digest),
                                     (wrong_role, wrong_role_digest), (wrong_sequence, wrong_sequence_digest),
                                     (alias, approved_digest), (physical_path, sql_digest)):
                    bound(path, digest)
                    if select.select([observer], [], [], 0)[0]:
                        raise RuntimeError("Rejected physical bundle caused TCP egress")
                physical_path.chmod(0o640)
                bound(physical_path, approved_digest)
                if select.select([observer], [], [], 0)[0]:
                    raise RuntimeError("Nonprivate physical bundle caused TCP egress")
                physical_path.chmod(0o600)
                helper_dir = work / "sql-helper-local"
                helper_dir.mkdir(mode=0o700)
                result = subprocess.run([helper, helper_dir, physical_path, approved_digest, "7", ROLE, "replication"],
                                        cwd=work, env=env, input=b"", capture_output=True, timeout=5)
                if result.returncode != 2 or result.stdout or result.stderr or any(helper_dir.iterdir()):
                    raise RuntimeError("SQL helper accepted an identically pinned physical-purpose bundle")
            print("Purpose, digest, role, sequence and private file refusals occurred before TCP.", flush=True)
            if args.adopt_policy:
                from wal_policy_fixture import cleanup_controls
                cleanup_controls(env)
                prefix = packer.parents[1]
                local_env = dict(os.environ, OCAMLPATH=str(prefix / "lib"))
                location = run(["ocamlfind", "query", "framework-db-pq.operator"], cwd=work, env=local_env)
                if Path(location).resolve() != prefix / "lib/framework-db-pq/operator":
                    raise RuntimeError("Policy consumer did not resolve the separately installed operator")
                if (prefix / "lib/framework-kit").exists():
                    raise RuntimeError("Policy consumer stage unexpectedly contains Kit")
                policy_source = work / "wal_policy_consumer.ml"
                shutil.copyfile(src / policy_source.name, policy_source)
                policy_consumer = work / "wal-policy-consumer"
                run(["ocamlfind", "ocamlopt", "-thread", "-alias-deps", "-w", "+8+74", "-warn-error", "+8+74",
                     "-package", "framework-db-pq.operator,eio_main", "-linkpkg", policy_source, "-o", policy_consumer],
                    cwd=work, env=local_env, timeout=45)
                repository = work / "ordinary_policy.ml"
                repository.write_text("let _start = Framework_db_pq_operator.Wal_receiver.start\n")
                denied = subprocess.run(["ocamlfind", "ocamlopt", "-package", "framework-db", "-c", repository],
                                        cwd=work, env=local_env, capture_output=True, text=True, timeout=15)
                if denied.returncode == 0 or "Unbound module Framework_db_pq_operator" not in denied.stderr:
                    raise RuntimeError("Ordinary database package received the optional policy authority")
        make("untrusted-root", "unapproved receiver authority")
        make("untrusted-client", CN, "untrusted-root", "clientAuth")
        make("untrusted-server", "wal primary", "untrusted-root", "serverAuth", dns=DNS)
        untrusted = work / "untrusted"
        untrusted.mkdir(mode=0o700)
        for input_, output in (("primary-root.der", "server-authority.der"),
                               ("untrusted-root.der", "authority.der"),
                               ("untrusted-client.der", "identity.der")):
            shutil.copyfile(work / input_, untrusted / output)
            (untrusted / output).chmod(0o600)
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "untrusted-client.key",
            "-outform", "DER", "-out", str(untrusted / "identity.pk8"))
        (untrusted / "identity.pk8").chmod(0o600)

        @contextmanager
        def wrong_peer(certificate, signature_algorithms, group):
            port = reserve_port()
            trace = work / "peer-handshake.trace"
            trace.unlink(missing_ok=True)
            with subprocess.Popen([client_ssl / "bin/openssl", "s_server", "-quiet", "-ign_eof", "-naccept", "1",
                                   "-accept", f"127.0.0.1:{port}", "-cert", certificate + ".pem",
                                   "-key", certificate + ".key", "-Verify", "2", "-verify_return_error",
                                   "-CAfile", "client-root.pem", "-tls1_3", "-groups", group,
                                   "-sigalgs", signature_algorithms, "-alpn", "postgresql",
                                   "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-no_ticket", "-msg", "-msgfile", trace],
                                  cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL) as server:
                try:
                    deadline = monotonic() + 4
                    while True:
                        if server.poll() is not None:
                            raise RuntimeError("Negative TLS peer failed to start")
                        with socket.socket() as check:
                            try:
                                check.bind(("127.0.0.1", port))
                            except OSError:
                                break
                        if monotonic() >= deadline:
                            raise RuntimeError("Negative TLS peer not ready")
                        sleep(0.02)
                    yield port
                    server.communicate(timeout=6)
                    messages = trace.read_text()
                    received = re.findall(r"^<<< .*?Handshake .*?, ([A-Za-z]+)$", messages, re.MULTILINE)
                    if received.count("ClientHello") != 1 or any(
                            name in received for name in ("Certificate", "CertificateVerify", "Finished")):
                        raise RuntimeError("Unapproved TLS peer observed unexpected client handshake messages")
                    if certificate in ("wrong-server", "untrusted-server") and not re.search(
                            r"^>>> .*?Handshake .*?, Certificate$", messages, re.MULTILINE):
                        raise RuntimeError("Certificate refusal control did not present its server certificate")
                finally:
                    if server.poll() is None:
                        server.terminate()
                        server.wait(timeout=5)

        for label, algorithms, group in (("wrong-server", "mldsa65", "MLKEM768"),
                                         ("untrusted-server", "mldsa65", "MLKEM768"),
                                         ("rsa-server", "rsa_pss_rsae_sha384", "MLKEM768"),
                                         ("wal-server", "mldsa65", "X25519")):
            with wrong_peer(label, algorithms, group) as port:
                probe("wal-probe", port, data=physical, expected=3, result="tls_refused_before_proof")
        print("Wrong name, unapproved server authority, RSA and conventional key exchange "
              "were refused before client proof.", flush=True)

        port = reserve_port()
        local = work / "local"
        local.mkdir(mode=0o700)
        call([pg / "initdb", "-D", "db", "--username=fw_admin", "--auth-local=trust",
              "--auth-host=reject", "--no-sync", "--no-locale", "--encoding=UTF8"], timeout=55)
        shutil.copyfile(work / "client-root.der", work / "db/fw-pq-client-anchor.der")
        (work / "db/fw-pq-client-anchor.der").chmod(0o600)
        cfg = [
            "listen_addresses='127.0.0.1'", f"port={port}", f"unix_socket_directories='{local}'",
            "unix_socket_permissions=0700", f"shared_preload_libraries='{work / library}'",
            "ssl=on", "ssl_sni=off", f"ssl_cert_file='{work / 'wal-server.pem'}'",
            f"ssl_key_file='{work / 'wal-server.key'}'", f"ssl_ca_file='{work / 'client-root.pem'}'",
            "ssl_min_protocol_version='TLSv1.3'", "ssl_max_protocol_version='TLSv1.3'",
            "ssl_groups='MLKEM768'", "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'",
            "fsync=on", "wal_level=replica", "log_connections='receipt'",
        ]
        (work / "db/postgresql.auto.conf").write_text("\n".join(cfg) + "\n")
        (work / "db/pg_ident.conf").write_text(f"fw_pq CN={CN} {ROLE}\n")
        # The additional postgres rule exists only to deliver the authenticated
        # fixture's nonphysical negative controls to the server-side guard.
        (work / "db/pg_hba.conf").write_text(
            f"local all fw_admin trust\nhostssl replication {ROLE} 127.0.0.1/32 cert clientname=DN map=fw_pq\n"
            f"hostssl postgres {ROLE} 127.0.0.1/32 cert clientname=DN map=fw_pq\n"
            "host all all 127.0.0.1/32 reject\n")
        try:
            call([pg / "pg_ctl", "-D", "db", "-l", "server.log", "-w", "-t", "20", "start"], timeout=25)

            def sql(statement):
                return call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", local, "-p", str(port),
                             "-U", "fw_admin", "-d", "postgres", "-c", statement], timeout=12)

            sql(f"""CREATE ROLE {ROLE} LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
              REVOKE ALL ON DATABASE postgres FROM PUBLIC;
              REVOKE ALL ON SCHEMA public FROM PUBLIC""")
            if sql(f"""SELECT rolcanlogin AND rolreplication AND NOT rolsuper AND NOT rolcreatedb
              AND NOT rolcreaterole AND NOT rolbypassrls
              AND NOT has_database_privilege(oid,'postgres','CONNECT,CREATE,TEMP')
              AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members WHERE member=pg_roles.oid)
              FROM pg_catalog.pg_roles WHERE rolname='{ROLE}'""") != "t":
                raise RuntimeError("Replication role has unexpected privileges")
            system, timeline = sql("""SELECT (pg_control_system()).system_identifier,
                                       (pg_control_checkpoint()).timeline_id""").split("|")
            if not re.fullmatch(r"[0-9]{1,20}", system) or not re.fullmatch(r"[0-9]{1,10}", timeline):
                raise RuntimeError("Invalid owned control identity")
            probe("sql-control", port, result="server_refused_nonphysical_mode")
            probe("logical-control", port, result="server_refused_nonphysical_mode")
            probe("wal-probe", port, data=physical, expected=4, material=untrusted,
                  system=system, timeline=timeline)
            other_system = "2" if system == "1" else "1"
            other_timeline = "2" if timeline == "1" else "1"
            probe("wal-probe", port, data=physical, expected=4,
                  system=other_system, timeline=timeline)
            probe("wal-probe", port, data=physical, expected=4,
                  system=system, timeline=other_timeline)
            probe("wal-probe", port, data=physical, result="physical_principal_identified",
                  system=system, timeline=timeline)
            sql(f"ALTER ROLE {ROLE} NOREPLICATION")
            probe("wal-probe", port, data=physical, expected=4, system=system, timeline=timeline)
            log = (work / "server.log").read_text()
            if log.count("FWPQ physical replication principal authorized") != 3 or log.count(
                    "FWPQ login profile refused") != 3:
                raise RuntimeError("Server did not enforce the physical principal boundary")
            print("Owned PostgreSQL admitted only the certified physical principal. The probe refused SQL, "
                  "logical mode, revoked replication, unapproved client authority, a different system identifier "
                  "and a different timeline.", flush=True)
            if args.physical_packer:
                sql(f"ALTER ROLE {ROLE} REPLICATION")
                physical_path = work / "live-physical.bundle"
                approved_digest = pack(physical_path, port)
                bound(physical_path, approved_digest, system=system, timeline=timeline,
                      code=0, result="physical_principal_identified")
                bound(physical_path, approved_digest, system=other_system, timeline=timeline, code=4, result="")
                bound(physical_path, approved_digest, system=system, timeline=other_timeline, code=4, result="")
                sql(f"ALTER ROLE {ROLE} NOREPLICATION")
                bound(physical_path, approved_digest, system=system, timeline=timeline, code=4, result="")
                print("The installed packer bound actual credentials to the PG19 physical session and fresh identity pins.", flush=True)
            if args.stream or args.supervise:
                from wal_stream_fixture import streaming
                sql(f"ALTER ROLE {ROLE} REPLICATION")
                prepare_seed = None
                if args.adopt_policy:
                    from wal_policy_fixture import scenario
                    live_sql = work / "live-sql.bundle"
                    live_sql_digest = pack(live_sql, port, role="fw_sql", sequence="6", purpose=False)
                    if args.observe_receiver:
                        from wal_receiver_observer_fixture import provision, scenario as observer_scenario
                        prefix = args.installed_owner.resolve().parent.parent
                        provision(sql, pg, call, local, port, env,
                                  prefix / "share/framework-db-pq-wal/observer/standby-identity.sql")
                        if args.rotate_receiver:
                            from wal_receiver_observer_fixture import DATABASE
                            call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", local,
                                  "-p", str(port), "-U", "fw_admin", "-d", DATABASE, "-f",
                                  prefix / "share/framework-db-pq-wal/observer/rotation-identity.sql"])
                        if args.qualify_seed_recovery:
                            from wal_receiver_observer_fixture import DATABASE
                            call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", local,
                                  "-p", str(port), "-U", "fw_admin", "-d", DATABASE, "-f",
                                  prefix / "share/framework-db-pq-wal/observer/seed-readiness.sql"])
                            from wal_seed_fixture import Hot_seed, scenario as seed_scenario
                            seed = Hot_seed(work, pg, call, sql, env, local, port)
                            prepare_seed = seed.prepare
                            exercise = seed_scenario(args.installed_owner.resolve(), physical_path, approved_digest,
                                                     live_sql, live_sql_digest, seed)
                        elif args.listen_receiver:
                            from wal_listener_fixture import scenario as listener_scenario
                            exercise = listener_scenario(args.installed_owner.resolve(), physical_path,
                                                         approved_digest, live_sql, live_sql_digest, policy_consumer,
                                                         measure_floor=args.measure_listener_floor,
                                                         rotation_pack=pack if args.rotate_receiver else None)
                        else:
                            exercise = observer_scenario(args.installed_owner.resolve(), physical_path, approved_digest,
                                                         live_sql, live_sql_digest)
                    elif args.installed_owner:
                        from wal_owner_fixture import scenario as owner_scenario
                        exercise = owner_scenario(args.installed_owner.resolve(), physical_path, approved_digest,
                                                  live_sql, live_sql_digest)
                    else:
                        exercise = scenario(policy_consumer, physical_path, approved_digest, live_sql, live_sql_digest,
                                            measure_replay=args.measure_replay, installed_relay=args.installed_relay.resolve() if args.installed_relay else None)
                elif args.supervise:
                    from wal_supervisor_fixture import exercise
                else:
                    exercise = None
                streaming(work, env, pg, call, sql, credentials, port, system, timeline, physical,
                          reseed=args.reseed, scenario=exercise, observer=args.observe_receiver, prepare_seed=prepare_seed)
        finally:
            if (work / "db/postmaster.pid").exists():
                call([pg / "pg_ctl", "-D", "db", "-m", "fast", "-w", "-t", "15", "stop"], timeout=20)


if __name__ == "__main__":
    main()
