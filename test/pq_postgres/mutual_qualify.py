"""Owned PostgreSQL 19 certificate-login and TLS client-proof timing controls."""
import argparse
import os
from pathlib import Path
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from time import monotonic, sleep
from qualify import run
from functools import partial
from pki_fixture import issue as issue_certificate


def port_number():
    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        return reserved.getsockname()[1]


def main():
    cli = argparse.ArgumentParser()
    for flag in ("pg-bindir", "openssl-prefix", "server-openssl-prefix"):
        cli.add_argument("--" + flag, required=True, type=Path)
    args = cli.parse_args()
    sources = Path(__file__).resolve().parent
    native = sources.parents[1] / "lib/db_pq/native"
    pg, prefix, server_ssl = [p.resolve() for p in (args.pg_bindir, args.openssl_prefix, args.server_openssl_prefix)]
    with tempfile.TemporaryDirectory(prefix="fw-mutual-", dir="/tmp") as directory:
        work = Path(directory)
        env = {"PATH": os.defpath, "LC_ALL": "C", "HOME": directory, "OPENSSL_CONF": "/dev/null"}
        call = lambda argv, **kw: run(argv, env=env, cwd=work, **kw)
        ssl = lambda *argv: call([prefix / "bin/openssl", *argv])
        if (call([pg / "postgres", "--version"]) != "postgres (PostgreSQL) 19.0"
                or not ssl("version").startswith("OpenSSL 3.5.10+ds.1 ")
                or not call([server_ssl / "bin/openssl", "version"]).startswith("OpenSSL 3.5.10+ds.1 ")):
            raise RuntimeError("Unexpected qualification versions")
        linux = sys.platform.startswith("linux")
        extra = ["-ldl", "-pthread"] if linux else []
        extension = "fw_guard.so" if linux else "fw_guard.dylib"
        shared = ["-shared"] if linux else ["-bundle", "-undefined", "dynamic_lookup"]
        call(["cc", "-I"+str(native), "-std=c11", "-Wall", "-Wextra", "-Werror", "-I" + str(prefix / "include"),
              native / "profile.c", native / "mutual.c", sources / "mutual_probe.c",
              prefix / "lib/libssl.a", prefix / "lib/libcrypto.a", *extra, "-o", "probe"], timeout=60)
        call(["cc", "-I"+str(native), "-fPIC", *shared, "-I" + call([pg / "pg_config", "--includedir-server"]),
              "-I" + str(server_ssl / "include"), sources / "server_guard.c", "-L" + str(server_ssl / "lib"),
              "-lssl", "-lcrypto", "-o", extension], timeout=60)

        issue = partial(issue_certificate, work, ssl)
        issue("server-root", "server-root")
        issue("client-root", "client-root")
        issue("server", "server", "server-root", "serverAuth")
        issue("client", "framework-reader", "client-root", "clientAuth")
        for name in ("credentials", "sock"):
            (work / name).mkdir(mode=0o700)
        for name, destination in (("client.der", "identity.der"), ("client-root.der", "authority.der"),
                                  ("server-root.der", "server-authority.der")):
            dest = work / "credentials" / destination
            shutil.copyfile(work / name, dest)
            dest.chmod(0o600)
        key = work / "credentials/identity.pk8"
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", "client.key", "-outform", "DER", "-out", str(key))
        key.chmod(0o600)
        call([pg / "initdb", "-D", "db", "--username=fw_admin", "--auth-local=trust", "--auth-host=reject",
              "--no-sync", "--no-locale", "--encoding=UTF8"])
        anchor = work / "db/fw-pq-client-anchor.der"
        shutil.copyfile(work / "client-root.der", anchor)
        anchor.chmod(0o600)
        (work / "db/pg_hba.conf").write_text(
            "local all all trust\nhostssl postgres fw_reader,fw_other 127.0.0.1/32 cert clientname=DN map=fw_pq\n"
            "host all all 127.0.0.1/32 reject\n")
        (work / "db/pg_ident.conf").write_text("fw_pq CN=framework-reader fw_reader\n")
        port = port_number()
        config = work / "db/postgresql.auto.conf"
        settings = ["listen_addresses='127.0.0.1'", f"port={port}", f"unix_socket_directories='{work}/sock'",
                    "unix_socket_permissions=0700", f"shared_preload_libraries='{work / extension}'",
                    "ssl=on", "ssl_sni=off", f"ssl_cert_file='{work}/server.pem'",
                    f"ssl_key_file='{work}/server.key'", f"ssl_ca_file='{work}/client-root.pem'",
                    "ssl_min_protocol_version='TLSv1.3'", "ssl_max_protocol_version='TLSv1.3'",
                    "ssl_groups='MLKEM768'", "ssl_tls13_ciphers='TLS_AES_256_GCM_SHA384'"]
        config.write_text("\n".join(settings) + "\n")
        log = work / "server.log"
        def start():
            call([pg / "pg_ctl", "-D", "db", "-l", str(log), "-w", "-t", "20", "start"], timeout=25)
        def stop():
            if (work / "db/postmaster.pid").exists():
                call([pg / "pg_ctl", "-D", "db", "-m", "immediate", "-w", "-t", "15", "stop"])
        def probe(at, mode, expected, dns="db.test", retry=False, authorized_port=None):
            endpoint = work / "credentials/endpoint.port"
            endpoint.write_bytes(struct.pack("!H", at if authorized_port is None else authorized_port))
            endpoint.chmod(0o600)
            deadline = monotonic() + 10
            while True:
                proc = subprocess.run([work / "probe", str(at), "credentials", dns, mode],
                                      env=env, cwd=work, capture_output=True, text=True, timeout=12)
                if proc.returncode != 3 or not retry or monotonic() > deadline: break
                sleep(.04)
            actual = proc.stdout.strip()
            if proc.returncode or actual != expected or proc.stderr:
                raise RuntimeError(f"Expected {expected}, got {actual if re.fullmatch('[a-z_0-9= ]+',actual) else 'unknown'} ({proc.returncode})")

        def pg_marker(after, marker, n):
            count = log.read_text()[after:].count(marker)
            if count != n: raise RuntimeError(f"Expected {n} {marker} markers, saw {count}")

        def reload(configuration):
            offset = len(log.read_text())
            config.write_text("\n".join(configuration) + "\n")
            call([pg / "pg_ctl", "-D", "db", "reload"])
            deadline = monotonic() + 5
            while "FWPQ client trust store initialized" not in log.read_text()[offset:]:
                if monotonic() > deadline: raise RuntimeError("Trust store did not refresh")
                sleep(.04)

        def observe(dns, alpn, approved, selected, server="server"):
            recorder_port = port_number()
            record = work / "received-trace"
            record.unlink(missing_ok=True)
            argv = [prefix / "bin/openssl", "s_server", "-quiet", "-ign_eof", "-naccept", "1",
                    "-accept", f"127.0.0.1:{recorder_port}", "-cert", server + ".pem", "-key", server + ".key",
                    "-Verify", "2", "-verify_return_error", "-CAfile", "client-root.pem", "-tls1_3",
                    "-groups", "MLKEM768", "-sigalgs", "mldsa65", "-ciphersuites", "TLS_AES_256_GCM_SHA384",
                    "-no_ticket", "-msg", "-msgfile", str(record)]
            if alpn: argv += ["-alpn", "postgresql"]
            peer = subprocess.Popen(argv, cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            try:
                label = "tls_finished" if approved else "refused"
                probe(recorder_port, "wire", f"{label} key_selected={selected} proof_built={int(approved)} release_started={int(approved)}",
                      dns=dns, retry=True)
                peer.communicate(timeout=6)
                messages = re.findall(r"^<<< .*?Handshake .*?, ([A-Za-z]+)$", record.read_text(), re.MULTILINE)
                if messages.count("ClientHello") != 1 or any(messages.count(m) != int(approved)
                        for m in ("Certificate", "CertificateVerify", "Finished")):
                    raise RuntimeError("Received handshake counts differed: " + ",".join(messages))
            finally:
                if peer.poll() is None:
                    peer.kill()
                    peer.wait(timeout=4)

        def interrupted_flight():
            # This private relay models an interrupted stock TLS server flight. OpenSSL
            # 3.5.10+ds.1 sends the SHA-384 Finished in its own unpadded 69-byte TLSCiphertext.
            def record(sock):
                def exact(length):
                    data = bytearray()
                    while len(data) < length:
                        part = sock.recv(length - len(data))
                        if not part: raise RuntimeError("Incomplete observer record")
                        data.extend(part)
                    return bytes(data)
                header = exact(5)
                n = int.from_bytes(header[3:], "big")
                if n == 0 or n > 16640: raise RuntimeError("Unexpected observer record length")
                return header + exact(n)

            peer_port = port_number()
            trace = work / "interrupted-trace"
            argv = [prefix / "bin/openssl", "s_server", "-quiet", "-naccept", "1", "-accept", f"127.0.0.1:{peer_port}",
                    "-cert", "server.pem", "-key", "server.key", "-Verify", "2", "-verify_return_error",
                    "-CAfile", "client-root.pem", "-tls1_3", "-groups", "MLKEM768", "-sigalgs", "mldsa65",
                    "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-alpn", "postgresql", "-no_ticket",
                    "-msg", "-msgfile", str(trace)]
            peer = subprocess.Popen(argv, env=env, cwd=work, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            try:
                with socket.socket() as listener:
                    listener.bind(("127.0.0.1", 0)); listener.listen(1); listener.settimeout(8)
                    def relay():
                        downstream, _ = listener.accept()
                        with downstream:
                            downstream.settimeout(5)
                            hello = record(downstream)
                            deadline = monotonic() + 3
                            while True:
                                try:
                                    upstream = socket.create_connection(("127.0.0.1", peer_port), timeout=5)
                                    break
                                except ConnectionRefusedError:
                                    if monotonic() > deadline: raise
                                    sleep(.03)
                            with upstream:
                                upstream.sendall(hello)
                                for _ in range(16):
                                    message = record(upstream)
                                    if message[0] == 23 and len(message) == 5 + 69:
                                        downstream.shutdown(socket.SHUT_WR)
                                        if downstream.recv(1): raise RuntimeError("Client transmitted after interrupted server flight")
                                        return
                                    downstream.sendall(message)
                                raise RuntimeError("Complete server flight unobserved")
                    with ThreadPoolExecutor(max_workers=1) as executor:
                        result = executor.submit(relay)
                        probe(listener.getsockname()[1], "wire", "refused key_selected=1 proof_built=0 release_started=0")
                        result.result(timeout=9)
                peer.communicate(timeout=5)
                messages = trace.read_text()
                if not re.search(r"^>>> .*Handshake .*?, Finished$", messages, re.MULTILINE):
                    raise RuntimeError("Server Finished generation unobserved")
                if re.search(r"^<<< .*Handshake .*?, (Certificate|CertificateVerify|Finished)$", messages, re.MULTILINE):
                    raise RuntimeError("Unexpected client credential at interrupted peer")
            finally:
                if peer.poll() is None:
                    peer.kill()
                    peer.wait(timeout=4)

        def ordinary_client(certificate=None, extra=None, role="fw_reader"):
            # Separate public OpenSSL client presents fixture variants withheld by the reviewed chooser.
            argv = [prefix / "bin/openssl", "s_client", "-quiet", "-verify_return_error", "-verify_hostname", "db.test",
                    "-CAfile", "server-root.pem", "-connect", f"127.0.0.1:{port}", "-servername", "db.test", "-tls1_3",
                    "-groups", "MLKEM768", "-sigalgs", "mldsa65:mldsa44", "-ciphersuites", "TLS_AES_256_GCM_SHA384",
                    "-alpn", "postgresql"]
            if certificate: argv += ["-cert", certificate + ".pem", "-key", certificate + ".key"]
            if extra: argv += ["-cert_chain", extra]
            params = b"user\0" + role.encode("ascii") + b"\0database\0postgres\0\0"
            data = struct.pack("!II", len(params) + 8, 196608) + params + b"X" + struct.pack("!I", 4)
            proc = subprocess.run(argv, cwd=work, env=env, input=data, capture_output=True, timeout=10)
            if proc.stdout.startswith(b"R" + struct.pack("!II", 8, 0)):
                return "login"
            if proc.stdout.startswith(b"E") and b"C28000\0" in proc.stdout:
                return "role_denied"
            if not proc.stdout and proc.returncode:
                return "tls_denied"
            raise RuntimeError("Unexpected alternate-client authorization exchange")

        def alternate(cert, extra, outcome, path, refused, role="fw_reader"):
            offset = len(log.read_text())
            actual = ordinary_client(cert, extra, role)
            if actual != outcome: raise RuntimeError(f"Expected {outcome} for {cert}, got {actual}")
            pg_marker(offset, "FWPQ client certificate path checked", path)
            pg_marker(offset, "FWPQ client certificate profile refused", refused)
            pg_marker(offset, "FWPQ certificate role authorized", int(outcome == "login"))

        interrupted_flight()
        print("Interrupted server Finished: key selected, no local CertificateVerify generated, zero client bytes after ClientHello.", flush=True)
        observe("db.test", True, True, 1)
        observe("wrong.test", True, False, 0)
        issue("other-server", "other-server", "server-root", "serverAuth", dns="other.test")
        observe("other.test", True, False, 0, server="other-server")
        observe("db.test", False, False, 0)
        print("Independent peer received exactly one client Certificate, CertificateVerify and Finished on success; identity and ALPN refusals transmitted zero of each.", flush=True)

        try:
            start()
            call([pg / "psql", "-X", "-v", "ON_ERROR_STOP=1", "-h", str(work / "sock"), "-p", str(port),
                  "-d", "postgres", "-U", "fw_admin", "-c",
                  "CREATE ROLE fw_reader LOGIN; CREATE ROLE fw_other LOGIN; "
                  "REVOKE ALL ON DATABASE postgres FROM PUBLIC; GRANT CONNECT ON DATABASE postgres TO fw_reader; "
                  "CREATE SCHEMA fw_guard; CREATE TABLE fw_guard.marker(visible text, restricted text); "
                  "INSERT INTO fw_guard.marker VALUES ('seen','private'); "
                  "GRANT USAGE ON SCHEMA fw_guard TO fw_reader; GRANT SELECT(visible) ON fw_guard.marker TO fw_reader"])
            pos = len(log.read_text())
            probe(port, "query", "reader_query_and_denial key_selected=1 proof_built=1 release_started=1")
            pg_marker(pos, "FWPQ client certificate path checked", 1)
            pg_marker(pos, "FWPQ certificate role authorized", 1)
            alternate("client", None, "role_denied", 1, 0, role="fw_other")
            probe(port, "query", "refused key_selected=0 proof_built=0 release_started=0",
                  authorized_port=1 if port != 1 else 2)
            key.chmod(0o644)
            probe(port, "query", "refused key_selected=0 proof_built=0 release_started=0")
            key.chmod(0o600)
            saved = work / "credentials/saved.pk8"
            key.rename(saved)
            key.symlink_to(saved.name)
            probe(port, "query", "refused key_selected=0 proof_built=0 release_started=0")
            key.unlink()
            ssl("pkcs8", "-topk8", "-nocrypt", "-in", "server.key", "-outform", "DER", "-out", str(key))
            key.chmod(0o600)
            probe(port, "query", "refused key_selected=0 proof_built=0 release_started=0")
            saved.replace(key)
            probe(port, "query", "refused key_selected=0 proof_built=0 release_started=0", dns="wrong.test")
            alternate("client", None, "login", 1, 0)
            alternate(None, None, "role_denied", 0, 0)
            issue("mixed", "mixed", "client-root", algorithm="ML-DSA-44")
            issue("mixed-client", "framework-reader", "mixed", "clientAuth")
            ssl("verify", "-purpose", "sslclient", "-CAfile", "client-root.pem", "-untrusted", "mixed.pem", "mixed-client.pem")
            alternate("mixed-client", "mixed.pem", "tls_denied", 0, 1)
            alternate("client", str(sources / "rejected-test-root.pem"), "tls_denied", 0, 1)
            issue("expired-client", "framework-reader", "client-root", "clientAuth", expired=True)
            alternate("expired-client", None, "tls_denied", 0, 0)
            issue("wrong-purpose", "framework-reader", "client-root", "serverAuth")
            alternate("wrong-purpose", None, "tls_denied", 0, 0)
            issue("other-root", "other-root")
            issue("untrusted-client", "framework-reader", "other-root", "clientAuth")
            alternate("untrusted-client", None, "tls_denied", 0, 0)
            issue("other-subject", "other-person", "client-root", "clientAuth")
            alternate("other-subject", None, "role_denied", 1, 0)
            # Ordinary PKIX accepts either root once the operator broadens the PG CA bundle.
            # The extension retains its exact process-lifetime identity anchor across reload.
            (work / "both-roots.pem").write_bytes((work / "client-root.pem").read_bytes() + (work / "other-root.pem").read_bytes())
            ssl("verify", "-purpose", "sslclient", "-CAfile", "both-roots.pem", "untrusted-client.pem")
            reload([line.replace("/client-root.pem", "/both-roots.pem") for line in settings])
            alternate("untrusted-client", None, "tls_denied", 0, 1)
            probe(port, "query", "reader_query_and_denial key_selected=1 proof_built=1 release_started=1")
            reload(settings)
            alternate("client", None, "login", 1, 0)
            ident = work / "db/pg_ident.conf"
            original_ident = ident.read_text()
            ident.write_text(original_ident + "fw_pq CN=other-person fw_reader\nfw_pq CN=framework-reader fw_other\n")
            reload(settings)
            alternate("other-subject", None, "role_denied", 1, 0)
            alternate("client", None, "role_denied", 1, 0, role="fw_other")
            hba = work / "db/pg_hba.conf"
            original_hba = hba.read_text()
            hba.write_text(original_hba.replace("cert clientname=DN map=fw_pq", "trust"))
            reload(settings)
            alternate(None, None, "role_denied", 0, 0)
            ident.write_text(original_ident)
            hba.write_text(original_hba)
            reload(settings)
            alternate("client", None, "login", 1, 0)
            stop()
            config.write_text("\n".join(settings + ["ssl_sni=on"]) + "\n")
            try:
                start()
            except RuntimeError:
                if "FWPQ incompatible server configuration" not in log.read_text(): raise
            else:
                raise RuntimeError("Server started with incompatible SNI context selection")
            print("Trusted client anchor survived live CA-store reloads; SNI-incompatible startup was refused.", flush=True)
            print("Server rejected an ordinary-valid mixed client chain and unused RSA certificate in the presented list, expired or wrong-purpose leaves, untrusted issuer, missing certificate and unmapped subject.", flush=True)
            print("Certificate login verified both database principals, permitted SELECT, denied restricted column (42501) and denied unmapped role (28000).", flush=True)
        except Exception:
            if log.exists():
                categories = ("could not load library", "could not access file", "FWPQ incompatible server configuration",
                              "FWPQ cannot read client anchor", "FWPQ cannot initialize", "FWPQ client certificate path checked",
                              "FWPQ client certificate profile refused", "FWPQ certificate role authorized", "FWPQ login profile refused",
                              "could not accept SSL connection", "certificate authentication failed", "could not bind", "DH: could not set")
                print("Server observations", [c for c in categories if c in log.read_text()], file=sys.stderr)
            raise
        finally:
            stop()

if __name__ == "__main__":
    main()
