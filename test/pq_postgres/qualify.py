"""Test-only PostgreSQL direct-TLS client qualification on a private cluster."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
from time import monotonic, sleep


def run(argv, *, env, cwd, timeout=20, data=None):
    proc = subprocess.run(argv, cwd=cwd, env=env, input=data, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if proc.returncode:
        raise RuntimeError(f"{Path(argv[0]).name} failed ({proc.returncode})")
    return proc.stdout.strip()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pg-bindir", type=Path, required=True)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    args = parser.parse_args()
    pg = args.pg_bindir.resolve()
    prefix = args.openssl_prefix.resolve()
    sources = Path(__file__).resolve().parent
    native = sources.parents[1] / "lib/db_pq/native"
    env = {"PATH": os.defpath, "LC_ALL": "C", "OPENSSL_CONF": "/dev/null",
           "OPENSSL_MODULES": str(prefix / "lib/ossl-modules")}
    with tempfile.TemporaryDirectory(prefix="fw-pg-pq-", dir="/tmp") as tmp:
        work = Path(tmp)
        env["HOME"] = str(work)
        call = lambda argv, **kw: run(argv, env=env, cwd=work, **kw)
        ssl = lambda *args: call([prefix / "bin/openssl", *args])
        if call([pg / "postgres", "--version"]) != "postgres (PostgreSQL) 19.0":
            raise RuntimeError("Expected PostgreSQL 19.0")
        if not ssl("version").startswith("OpenSSL 3.5.10+ds.1 "):
            raise RuntimeError("Expected OpenSSL 3.5.10+ds.1")
        platform_libs = ["-ldl", "-pthread"] if sys.platform.startswith("linux") else []
        call(["cc", "-I"+str(native), "-std=c11", "-Wall", "-Wextra", "-Werror", "-I" + str(prefix / "include"),
              native / "profile.c", sources / "probe.c",
              prefix / "lib/libssl.a", prefix / "lib/libcrypto.a", *platform_libs, "-o", "probe"], timeout=60)

        def key(name, algorithm="ML-DSA-65"):
            ssl("genpkey", "-algorithm", algorithm, "-out", name + ".key")
            (work / (name + ".key")).chmod(0o600)

        def certificate(name, signer=None, ca=False):
            flags = ["basicConstraints=critical,CA:" + ("TRUE" if ca else "FALSE"),
                     "keyUsage=critical," + ("keyCertSign,cRLSign" if ca else "digitalSignature"),
                     "subjectKeyIdentifier=hash"]
            if signer:
                flags.append("authorityKeyIdentifier=keyid:always")
            if not ca:
                flags.extend(["extendedKeyUsage=serverAuth", "subjectAltName=DNS:db.test,IP:127.0.0.1"])
            common = ["-key", name + ".key", "-subj", "/CN=" + name]
            if signer:
                ssl("req", "-new", *common, "-out", name + ".csr")
                ext = work / (name + ".ext")
                ext.write_text("\n".join(flags) + "\n")
                ssl("x509", "-req", "-in", name + ".csr", "-days", "2", "-CA", signer + ".pem",
                    "-CAkey", signer + ".key", "-CAcreateserial", "-extfile", str(ext),
                    "-out", name + ".pem")
            else:
                options = [item for flag in flags for item in ("-addext", flag)]
                ssl("req", "-new", "-x509", *common, "-days", "2", *options, "-out", name + ".pem")

        for name in ("root", "other", "issuer", "leaf"):
            key(name)
        certificate("root", ca=True)
        certificate("other", ca=True)
        certificate("issuer", "root", ca=True)
        certificate("leaf", "issuer")
        key("mixed-issuer", "ML-DSA-44")
        certificate("mixed-issuer", "root", ca=True)
        def sign_variant(label, issuer, *options):
            ssl("x509", "-req", "-in", "leaf.csr", "-CA", issuer + ".pem", "-CAkey", issuer + ".key",
                "-CAcreateserial", "-extfile", "leaf.ext", *options, "-out", label + ".pem")

        sign_variant("mixed-leaf", "mixed-issuer", "-days", "2")
        sign_variant("expired", "issuer", "-not_before", "20200101000000Z", "-not_after", "20210101000000Z")
        ssl("verify", "-CAfile", "root.pem", "-untrusted", "mixed-issuer.pem", "mixed-leaf.pem")
        for name, certificate_file in (("root", "root.pem"), ("other", "other.pem"),
                                       ("rejected", str(sources / "rejected-test-root.pem"))):
            ssl("x509", "-in", certificate_file, "-outform", "DER", "-out", name + ".der")
        (work / "trailing.der").write_bytes((work / "root.der").read_bytes() + b"X")
        (work / "sock").mkdir(mode=0o700)
        call([pg / "initdb", "-D", "db", "--username=fw_profile_test", "--auth-local=trust",
              "--auth-host=scram-sha-256", "--no-sync", "--no-locale", "--encoding=UTF8"])
        hba = work / "db/pg_hba.conf"
        hba.write_text("local all all trust\nhostssl all all 127.0.0.1/32 scram-sha-256\n"
                       "hostnossl all all 127.0.0.1/32 reject\n")
        chain = (work / "leaf.pem").read_bytes() + (work / "issuer.pem").read_bytes()

        @contextmanager
        def server(group="MLKEM768", cipher="TLS_AES_256_GCM_SHA384", extra=b"",
                   served_chain=chain, version="TLSv1.3"):
            with socket.socket() as reserve:
                reserve.bind(("127.0.0.1", 0))
                port = reserve.getsockname()[1]
            (work / "served.pem").write_bytes(served_chain + extra)
            options = ["listen_addresses='127.0.0.1'", f"port={port}",
                       f"unix_socket_directories='{work}/sock'", "unix_socket_permissions=0700",
                       "ssl=on", f"ssl_cert_file='{work}/served.pem'", f"ssl_key_file='{work}/leaf.key'",
                       f"ssl_min_protocol_version='{version}'", f"ssl_max_protocol_version='{version}'",
                       f"ssl_groups='{group}'", f"ssl_tls13_ciphers='{cipher}'"]
            (work / "db/postgresql.auto.conf").write_text("\n".join(options) + "\n")
            try:
                try:
                    call([pg / "pg_ctl", "-D", "db", "-l", "server.log", "-t", "15", "-w", "start"])
                except RuntimeError:
                    log = (work / "server.log").read_text() if (work / "server.log").exists() else ""
                    categories = ("DH: could not set DH parameters", "could not load server certificate", "could not load private key",
                                  "could not set group", "could not bind", "private key file",
                                  "invalid value for parameter", "unrecognized configuration parameter",
                                  "could not set SSL", "could not create any TCP/IP sockets")
                    cause = next((c for c in categories if c in log), "unclassified startup failure")
                    raise RuntimeError(cause) from None
                yield port
            finally:
                if (work / "db/postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", "db", "-t", "15", "-m", "immediate", "-w", "stop"])

        def check(port, expected, anchor="root", kind="dns", identity="db.test"):
            result = subprocess.run([work / "probe", anchor + ".der", str(port), kind, identity],
                                    cwd=work, env=env, capture_output=True, text=True, timeout=10)
            code = 0 if expected == "verified_tls_postgresql_sasl" else 4
            if result.returncode != code or result.stdout.strip() != expected or result.stderr:
                actual = result.stdout.strip()
                labels = {"setup","anchor","handshake","certificate","pkix","negotiated","verified_tls_postgresql_sasl"}
                raise RuntimeError(f"Expected {expected}, received {actual if actual in labels else 'unknown'} ({result.returncode})")

        def observe_startup(expected, identity="db.test", alpn=True):
            # An independent TLS application peer counts decrypted client bytes.
            # The real PostgreSQL server checks below also require an actual SASL challenge.
            with socket.socket() as reserve:
                reserve.bind(("127.0.0.1", 0))
                port = reserve.getsockname()[1]
            command = [prefix / "bin/openssl", "s_server", "-quiet", "-naccept", "1",
                       "-accept", f"127.0.0.1:{port}", "-cert", "leaf.pem", "-key", "leaf.key",
                       "-cert_chain", "issuer.pem", "-tls1_3", "-groups", "MLKEM768",
                       "-sigalgs", "mldsa65", "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-no_ticket"]
            if alpn:
                command += ["-alpn", "postgresql"]
            proc = subprocess.Popen(command, cwd=work, env=env, stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            try:
                mechanisms = b"SCRAM-SHA-256\0\0"
                proc.stdin.write(b"R" + struct.pack("!II", 8 + len(mechanisms), 10) + mechanisms)
                proc.stdin.flush()
                deadline = monotonic() + 10
                while monotonic() < deadline and proc.poll() is None:
                    client = subprocess.run([work / "probe", "root.der", str(port), "dns", identity],
                                            cwd=work, env=env, capture_output=True, timeout=9)
                    if client.returncode != 3:
                        break
                    sleep(.03)
                else:
                    raise RuntimeError("Observation peer did not start")
                if client.stdout.strip() != expected.encode() or client.returncode != (0 if expected.startswith("verified") else 4):
                    raise RuntimeError("Unexpected client result at observation peer")
                output, _ = proc.communicate(timeout=4)
                parameters = b"user\0fw_profile_test\0database\0postgres\0\0"
                startup = struct.pack("!II", 8 + len(parameters), 196608) + parameters
                if output != (startup if client.returncode == 0 else b""):
                    raise RuntimeError("Decrypted startup byte count differed from verified outcome")
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=4)

        observe_startup("verified_tls_postgresql_sasl")
        observe_startup("pkix", identity="wrong.test")
        observe_startup("negotiated", alpn=False)
        with server() as port:
            check(port, "verified_tls_postgresql_sasl")
            check(port, "verified_tls_postgresql_sasl", kind="ip", identity="127.0.0.1")
            check(port, "pkix", identity="wrong.test")
            check(port, "pkix", identity="leaf")
            check(port, "pkix", kind="ip", identity="127.0.0.2")
            check(port, "pkix", anchor="other")
            check(port, "anchor", anchor="rejected")
            check(port, "anchor", anchor="trailing")
        with server(group="X25519") as port:
            check(port, "handshake")
        with server(group="X25519MLKEM768") as port:
            check(port, "handshake")
        with server(cipher="TLS_AES_128_GCM_SHA256") as port:
            check(port, "handshake")
        with server(group="X25519", version="TLSv1.2") as port:
            check(port, "handshake")
        with server(served_chain=(work / "expired.pem").read_bytes() + (work / "issuer.pem").read_bytes()) as port:
            check(port, "pkix")
        with server(served_chain=(work / "mixed-leaf.pem").read_bytes() + (work / "mixed-issuer.pem").read_bytes()) as port:
            check(port, "certificate")
        with server(extra=(sources / "rejected-test-root.pem").read_bytes()) as port:
            check(port, "certificate")
        print("PostgreSQL 19.0 direct TLS and SCRAM challenge verified with OpenSSL 3.5.10+ds.1.")
        print("Verified DNS/IP SANs, complete ML-DSA-65 path, issuer trust and rejection of an unused presented RSA certificate.")
        print("Wrong identity, anchor, issuer algorithm, expiry, TLS version, group, cipher and trailing trust data refused.")
        print("Independent TLS peer saw one exact startup after verification and zero application bytes on identity/ALPN refusal.")


if __name__ == "__main__":
    main()
