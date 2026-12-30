"""Isolated Eio/libpq integration against an actual certificate-authenticated PG19 backend."""
import argparse
from contextlib import contextmanager
from functools import partial
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
from time import monotonic, sleep
from pki_fixture import issue as issue_certificate
from qualify import run


def replication_startup_control(work, env, directory, credentials):
    # No database, certificates or replication principal exist at this receiver.
    # The SQL-shaped request proves the loopback observation can see egress.
    with socket.socket() as observer:
        observer.bind(("127.0.0.1", 0))
        observer.listen(1)
        observer.settimeout(4)
        port = str(observer.getsockname()[1])
        args = [work / "helper", directory, credentials, port]
        path = directory / ".s.PGSQL.5432"
        with subprocess.Popen(args, cwd=work, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            def submit(parameters, finish):
                with socket.socket(socket.AF_UNIX) as local:
                    local.settimeout(6)
                    local.connect(str(path))
                    local.sendall(struct.pack("!II", 8 + len(parameters), 196608) + parameters)
                    finish()
                    try:
                        data = local.recv(1)
                    except ConnectionResetError:
                        data = b""
                    if data:
                        raise RuntimeError("Unexpected SQL helper startup response")

            def observe_sql():
                connection, _ = observer.accept()
                connection.close()

            try:
                if not select.select([proc.stdout], [], [], 4)[0] or proc.stdout.read(1) != b"R":
                    raise RuntimeError("SQL helper did not announce readiness")
                fixed = b"user\0fw_driver\0database\0postgres\0"
                submit(fixed + b"replication\0true\0\0", lambda: None)
                if select.select([observer], [], [], 0)[0]:
                    raise RuntimeError("Physical startup caused TCP egress from the SQL-only helper")
                submit(fixed + b"\0", observe_sql)
            finally:
                output = proc.communicate(timeout=6)[0]
                if output or proc.returncode or os.path.lexists(path):
                    raise RuntimeError("SQL helper did not cleanly remove its socket")
    print("SQL helper refused physical replication startup before TCP; SQL control reached the owned observer.",
          flush=True)


def startup_controls(work, env):
    with tempfile.TemporaryDirectory(prefix="startup-", dir=work) as scratch:
        root = Path(scratch)
        candidate = root / "listener"
        credentials = root / "credentials"
        candidate.mkdir(mode=0o700); credentials.mkdir(mode=0o700)
        args = [work / "helper", candidate, credentials, "9"]
        path = candidate / ".s.PGSQL.5432"

        read_ready, write_ready = os.pipe()
        os.close(read_ready)
        try:
            failed = subprocess.run(args, cwd=work, env=env, stdin=subprocess.PIPE, stdout=write_ready,
                                    stderr=subprocess.PIPE, timeout=4)
        finally:
            os.close(write_ready)
        if failed.returncode != 2 or os.path.lexists(path):
            raise RuntimeError("Closed readiness pipe left an owned socket")

        def check_restart(directory):
            with subprocess.Popen([work / "helper", directory, credentials, "9"], cwd=work, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
                if not select.select([proc.stdout], [], [], 4)[0] or proc.stdout.read(1) != b"R":
                    raise RuntimeError("Helper restart was not acknowledged")
                output = proc.communicate(timeout=4)[0]
                if output or proc.returncode or os.path.lexists(directory/".s.PGSQL.5432"):
                    raise RuntimeError("Restarted helper failed to close")
        check_restart(candidate)

        # An unacknowledged socket has no trusted owner-side inode record.
        with socket.socket(socket.AF_UNIX) as old:
            old.bind(str(path))
        before = path.stat()
        refused = subprocess.run(args, cwd=work, env=env, input=b"", capture_output=True, timeout=4)
        after = path.stat()
        if refused.returncode != 2 or refused.stdout or (before.st_dev,before.st_ino) != (after.st_dev,after.st_ino):
            raise RuntimeError("Unacknowledged socket identity was not preserved")
        fresh = root / "fresh"
        fresh.mkdir(mode=0o700)
        check_restart(fresh)
        replication_startup_control(work, env, fresh, credentials)
        print("Closed announcement cleaned its recorded socket and restarted; unacknowledged socket preserved, fresh directory recovered.", flush=True)


def main():
    ap = argparse.ArgumentParser()
    for name in ("pg-bindir", "openssl-prefix", "server-openssl-prefix", "eio-probe"):
        ap.add_argument("--" + name, required=True, type=Path)
    ap.add_argument("--generation-probe", type=Path)
    ap.add_argument("--benchmark-generations", action="store_true")
    ap.add_argument("--operator-helper", type=Path)
    ap.add_argument("--long-lifetime", action="store_true")
    ap.add_argument("--startup-only", action="store_true")
    x = ap.parse_args()
    if x.benchmark_generations and not (x.generation_probe and x.operator_helper):
        ap.error("--benchmark-generations requires --generation-probe and --operator-helper")
    pg, ssl_prefix, server_ssl, probe = [p.resolve() for p in
                                         (x.pg_bindir, x.openssl_prefix, x.server_openssl_prefix, x.eio_probe)]
    src = Path(__file__).resolve().parent
    native = src.parents[1] / "lib/db_pq/native"
    with tempfile.TemporaryDirectory(prefix="fw-eio-pq-", dir="/tmp") as d:
        work = Path(d)
        env = {"PATH": os.defpath, "LC_ALL": "C", "HOME": d, "OPENSSL_CONF": "/dev/null"}
        call = lambda argv, **kw: run(argv, env=env, cwd=work, **kw)
        ssl = lambda *argv: call([ssl_prefix / "bin/openssl", *argv])
        if call([pg / "postgres", "--version"]) != "postgres (PostgreSQL) 19.0" or not ssl("version").startswith("OpenSSL 3.5.10+ds.1 "):
            raise RuntimeError("Unexpected driver qualification versions")
        linux = sys.platform.startswith("linux")
        ext = "guard.so" if linux else "guard.dylib"
        shared = ["-shared"] if linux else ["-bundle", "-undefined", "dynamic_lookup"]
        call(["cc", "-I"+str(native), "-std=c11", "-Wall", "-Wextra", "-Werror", "-DFWPQ_DRIVER_FIXTURE", "-I" + str(ssl_prefix / "include"),
              *[native / f for f in ("profile.c", "mutual.c", "driver_helper.c")], ssl_prefix / "lib/libssl.a",
              ssl_prefix / "lib/libcrypto.a", *(["-ldl", "-pthread"] if linux else []), "-o", "helper"], timeout=60)
        call(["cc", "-I"+str(native), "-fPIC", *shared, "-DFWPQ_DRIVER_FIXTURE", "-I" + call([pg / "pg_config", "--includedir-server"]),
              "-I" + str(server_ssl / "include"), src / "server_guard.c", "-L" + str(server_ssl / "lib"),
              "-lssl", "-lcrypto", "-o", ext], timeout=60)
        startup_controls(work, env)
        if x.startup_only: return
        issue = partial(issue_certificate, work, ssl)
        issue("server-root", "server-root")
        issue("client-root", "client-root")
        issue("server", "db", "server-root", "serverAuth")
        issue("client", "framework-driver", "client-root", "clientAuth")
        for name in ("credentials", "local", "transport"):
            (work / name).mkdir(mode=0o700)
        for source, name in (("server-root.der","server-authority.der"), ("client-root.der","authority.der"),
                             ("client.der","identity.der")):
            path = work / "credentials" / name
            shutil.copyfile(work / source, path)
            path.chmod(0o600)
        key = work / "credentials/identity.pk8"
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "client.key", "-outform", "DER", "-out", str(key)); key.chmod(0o600)
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0)); port = reserved.getsockname()[1]
        endpoint = work / "credentials/endpoint.port"
        endpoint.write_bytes(struct.pack("!H", port)); endpoint.chmod(0o600)
        call([pg / "initdb", "-D", "db", "--username=fw_admin", "--auth-local=trust", "--auth-host=reject",
              "--no-sync", "--no-locale", "--encoding=UTF8"], timeout=60)
        root = work / "db/fw-pq-client-anchor.der"
        shutil.copyfile(work / "client-root.der", root); root.chmod(0o600)
        (work / "db/pg_hba.conf").write_text("local all all trust\nhostssl postgres fw_driver 127.0.0.1/32 cert clientname=DN map=fw_pq\nhost all all 127.0.0.1/32 reject\n")
        (work / "db/pg_ident.conf").write_text("fw_pq CN=framework-driver fw_driver\n")
        (work / "db/postgresql.auto.conf").write_text("\n".join(["listen_addresses='127.0.0.1'", f"port={port}",
              f"unix_socket_directories='{work}/local'", "unix_socket_permissions=0700", "ssl=on", "ssl_sni=off",
              f"shared_preload_libraries='{work / ext}'", f"ssl_cert_file='{work}/server.pem'", f"ssl_key_file='{work}/server.key'",
              f"ssl_ca_file='{work}/client-root.pem'", "ssl_min_protocol_version='TLSv1.3'", "ssl_max_protocol_version='TLSv1.3'",
              "ssl_groups='MLKEM768'", "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'"]) + "\n")
        admin = [pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", str(work / "local"), "-p", str(port),
                 "-d", "postgres", "-U", "fw_admin"]
        sql = lambda command: call([*admin, "-c", command])
        def app(mode):
            return [probe, work / "transport", work / "credentials", str(port), work / "helper", mode]
        def invoke(args, timeout=30):
            proc = subprocess.run(args, cwd=work, env=env, capture_output=True, text=True, timeout=timeout)
            if proc.returncode:
                permitted = ["missing auth","unexpected downstream response","unexpected database outcome","DB operation failed",
                             "database","late cancellation","saturated pool callback","End_of_file","unexpected end",
                             "stale socket","timeout","helper unavailable","private transport", "helper_capacity"]
                categories = [k for k in permitted if k.lower() in proc.stderr.lower()]
                raise RuntimeError(f"Eio fixture failed ({proc.returncode}, {categories})")
            return proc.stdout.strip()

        @contextmanager
        def blocker(statement):
            proc = subprocess.Popen(admin, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, text=True, bufsize=1)
            try:
                proc.stdin.write("\\o /dev/null\nBEGIN;\n" + statement + ";\n\\echo ready\n"); proc.stdin.flush()
                while select.select([proc.stdout], [], [], 4)[0]:
                    line = proc.stdout.readline()
                    if line.strip() == "ready": break
                    if not line: raise RuntimeError("Private blocker exited")
                else: raise RuntimeError("Private blocker not ready")
                yield
            finally:
                proc.communicate("ROLLBACK;\n", timeout=5)
                if proc.returncode: raise RuntimeError("Private blocker failed")
        def await_sql(statement, value):
            deadline = monotonic() + 3.5
            while sql(statement) != value:
                if monotonic() > deadline: raise RuntimeError("Missing qualified database observation")
                sleep(.025)

        def line(proc):
            if not select.select([proc.stdout], [], [], 5)[0]:
                raise RuntimeError("Late fixture control")
            return proc.stdout.readline().strip()
        def proceed(proc):
            proc.stdin.write("continue\n"); proc.stdin.flush()
        def interactive(mode):
            return subprocess.Popen(app(mode), cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, text=True, bufsize=1)
        def children(pid):
            found = call(["pgrep", "-P", str(pid)]).split()
            if any(not v.isdecimal() for v in found): raise RuntimeError("Unexpected worker identifier")
            return list(map(int, found))

        try:
            call([pg / "pg_ctl", "-D", "db", "-l", "server.log", "-w", "-t", "20", "start"], timeout=25)
            sql("CREATE ROLE fw_driver LOGIN; REVOKE ALL ON DATABASE postgres FROM PUBLIC; GRANT CONNECT ON DATABASE postgres TO fw_driver;"
                "CREATE TABLE public.fw_driver_parent(id integer PRIMARY KEY); INSERT INTO public.fw_driver_parent VALUES (1),(2),(3),(4),(9);"
                "CREATE TABLE public.fw_driver_test(id integer PRIMARY KEY REFERENCES public.fw_driver_parent(id) DEFERRABLE INITIALLY DEFERRED, body text);"
                "INSERT INTO public.fw_driver_test VALUES (1,'marker'); "
                "GRANT USAGE ON SCHEMA public TO fw_driver; GRANT SELECT(id,body), INSERT(id,body), UPDATE(id) ON public.fw_driver_test TO fw_driver")
            log = work / "server.log"
            if x.generation_probe:
                from generation_controls import real_postgres
                real_postgres(work, env, ssl, sql, issue, x.generation_probe.resolve(), x.operator_helper.resolve(), port,
                              benchmark=x.benchmark_generations)
                return
            helper = work / "helper"
            helper.chmod(0o777)
            try:
                print(invoke(app("untrusted_helper")), flush=True)
            finally:
                helper.chmod(0o700)
            with interactive("separate_cleanup") as active:
                if line(active) != "observed": raise RuntimeError("Missing completed callback")
                supervised = children(active.pid)
                if len(supervised) != 1: raise RuntimeError("Expected one owned supervisor")
                os.kill(supervised[0], signal.SIGKILL)
                proceed(active)
                if active.communicate(timeout=5)[0].strip() != "application_result_preserved" or active.returncode:
                    raise RuntimeError("Shutdown masked the observed application result")
            print(invoke(app("composition")), flush=True)
            pos = len(log.read_text())
            print(invoke(app("smoke")), flush=True)
            if log.read_text()[pos:].count("FWPQ certificate role authorized") != 2:
                raise RuntimeError("Unauthorized or unexpected authenticated helper connection")
            with interactive("capacity") as active:
                tag, pid = line(active).split()
                if tag != "pending": raise RuntimeError("Missing capacity barrier")
                deadline = monotonic() + 2
                while len(children(int(pid))) != 2:
                    if monotonic() > deadline: raise RuntimeError("Incorrect worker cap")
                    sleep(.025)
                if sql("SELECT count(*) FROM pg_stat_activity WHERE usename='fw_driver'") != "0":
                    raise RuntimeError("Incomplete startups opened database sessions")
                proceed(active)
                if active.communicate(timeout=7)[0].strip() != "capacity_recovered" or active.returncode:
                    raise RuntimeError("Saturated helper failed to recover")
            with interactive("unsafe") as active:
                tag, pid = line(active).split()
                jobs = children(int(pid))
                if tag != "idle" or len(jobs) != 1: raise RuntimeError("Missing active worker")
                rss = [int(call(["ps", "-o", "rss=", "-p", str(i)])) for i in [int(pid), jobs[0]]]
                print(f"One active connection, supervisor RSS {rss[0]} KiB and worker RSS {rss[1]} KiB (includes shared pages).", flush=True)
                sql("ALTER ROLE fw_driver CREATEDB")
                proceed(active)
                if line(active) != "denied": raise RuntimeError("Unsafe role reached warm checkout")
                sql("ALTER ROLE fw_driver NOCREATEDB")
                proceed(active)
                if active.communicate(timeout=7)[0].strip() != "warm_role_revalidated" or active.returncode:
                    raise RuntimeError("Safe role was not restored")
            print(invoke(app("crash")), flush=True)
            with blocker("SELECT id FROM public.fw_driver_test WHERE id=1 FOR UPDATE"):
                print(invoke(app("cancel")), flush=True)
            await_sql("SELECT count(*) FROM pg_stat_activity WHERE usename='fw_driver'", "0")
            child = None
            frozen = None
            try:
                with blocker("SELECT id FROM public.fw_driver_parent WHERE id=9 FOR UPDATE"):
                    child = subprocess.Popen(app("commit"), cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
                    if not select.select([child.stdout], [], [], 5)[0]: raise RuntimeError("Driver process did not start")
                    prefix, numeric = child.stdout.readline().strip().split()
                    if prefix != "supervisor" or not numeric.isdecimal(): raise RuntimeError("Invalid helper identity")
                    await_sql("SELECT count(*) FROM pg_stat_activity WHERE usename='fw_driver' AND wait_event_type='Lock' AND upper(trim(query))='COMMIT'", "1")
                    children = call(["pgrep", "-P", numeric]).split()
                    if len(children) != 1: raise RuntimeError("Expected one owned worker")
                    frozen = int(children[0]); os.kill(frozen, signal.SIGSTOP)
                    # Observe the stop before releasing the final database constraint.
                    deadline = monotonic() + 1
                    while "T" not in call(["ps", "-o", "state=", "-p", str(frozen)]):
                        if monotonic() > deadline: raise RuntimeError("Worker did not stop")
                await_sql("SELECT count(*) FROM public.fw_driver_test WHERE id=9 AND body='durable'", "1")
                os.kill(frozen, signal.SIGKILL); frozen = None
                if child.communicate(timeout=6)[0].strip() != "commit_unknown_one_callback" or child.returncode:
                    raise RuntimeError("Missing commit_unknown evidence")
                print("Commit acknowledgement lost after independently observed durable write. Callback ran once.", flush=True)
            finally:
                if frozen is not None:
                    try: os.kill(frozen, signal.SIGKILL)
                    except ProcessLookupError: pass
                if child and child.poll() is None:
                    child.kill(); child.wait(timeout=4)
            if x.long_lifetime:
                print(invoke(app("lifetime"), timeout=75), flush=True)

            # A silent owned TCP endpoint sees the ClientHello followed by EOF
            # while the canceled Eio process and its supervisor are still alive.
            with socket.socket() as stalled:
                stalled.bind(("127.0.0.1", 0)); stalled.listen(1); stalled.settimeout(3)
                old_port, port = port, stalled.getsockname()[1]
                endpoint.write_bytes(struct.pack("!H", port))
                try:
                    with interactive("cold_cancel") as active:
                        connection, _ = stalled.accept()
                        with connection:
                            connection.settimeout(2)
                            with connection.makefile("rb", buffering=0) as raw:
                                def exact(n):
                                    data = bytearray()
                                    while len(data) < n:
                                        part = raw.read(n-len(data))
                                        if not part: raise RuntimeError("Missing ClientHello")
                                        data.extend(part)
                                    return bytes(data)
                                head = exact(5)
                                if head[0] != 22 or exact(int.from_bytes(head[3:], "big"))[0] != 1:
                                    raise RuntimeError("Unexpected first handshake record")
                                if raw.read(1): raise RuntimeError("Late bytes after bootstrap cancellation")
                        if line(active) != "cold_canceled": raise RuntimeError("Missing cold cancel")
                        proceed(active)
                        if active.communicate(timeout=3)[0] or active.returncode: raise RuntimeError("Cold cancellation cleanup failed")
                finally:
                    port = old_port
                    endpoint.write_bytes(struct.pack("!H", port))
            print("Cold cancellation closed the remote connection before credential release while the helper remained live.", flush=True)

            with socket.socket() as reserve:
                reserve.bind(("127.0.0.1",0)); fake = reserve.getsockname()[1]
            peer = subprocess.Popen([ssl_prefix / "bin/openssl", "s_server", "-quiet", "-naccept", "1",
                "-accept", f"127.0.0.1:{fake}", "-cert", "server.pem", "-key", "server.key", "-Verify", "2",
                "-verify_return_error", "-CAfile", "client-root.pem", "-tls1_3", "-groups", "MLKEM768",
                "-sigalgs", "mldsa65", "-alpn", "postgresql", "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-no_ticket"],
                cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            old_port, port = port, fake
            try:
                endpoint.write_bytes(struct.pack("!H", port))
                peer.stdin.write(b"R" + struct.pack("!II",8,3)); peer.stdin.flush()
                # Socket listener readiness is observable without consuming its single accepted session.
                deadline = monotonic() + 4
                while True:
                    with socket.socket() as bound:
                        try: bound.bind(("127.0.0.1", port))
                        except OSError: break
                    if monotonic() > deadline: raise RuntimeError("Challenge observer unavailable")
                    sleep(.025)
                print(invoke(app("challenge")), flush=True)
                got = peer.communicate(timeout=5)[0]
                params = b"user\0fw_driver\0database\0postgres\0application_name\0framework_runtime\0client_encoding\0UTF8\0\0"
                if got != struct.pack("!II", len(params)+8,196608) + params: raise RuntimeError("Unexpected credential fallback data")
            finally:
                if peer.poll() is None: peer.kill(); peer.wait(timeout=3)
                port = old_port
                endpoint.write_bytes(struct.pack("!H", port))

            print("Direct private IPC", invoke([probe, "direct", work / "local", str(port)]), flush=True)
            print("Verified helper", invoke(app("bench")), flush=True)
        finally:
            if (work / "db/postmaster.pid").exists():
                call([pg / "pg_ctl", "-D", "db", "-m", "immediate", "-w", "-t", "15", "stop"])

if __name__ == "__main__":
    main()
