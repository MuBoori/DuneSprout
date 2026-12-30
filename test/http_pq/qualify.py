"""Qualify the uninstalled one-connection HTTP profile on owned loopback."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pq_postgres"))
from pki_fixture import issue
from startup import Startup, owned_probe


DNS = "http.fixture.test"
CIPHER = "TLS_AES_256_GCM_SHA384"
RESPONSE = (b"HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 2\r\n"
            b"cache-control: no-store\r\nconnection: close\r\n\r\nok")


class Fixture:
    def __init__(self, work, openssl):
        self.work = work
        self.openssl = openssl
        self.env = {"PATH": os.defpath, "LC_ALL": "C", "OPENSSL_CONF": "/dev/null"}
        if os.environ.get("EIO_BACKEND") == "posix":
            self.env["EIO_BACKEND"] = "posix"
        self.material = work / "material"
        self.material.mkdir(mode=0o700)

    def setup(self, rsa_certificate):
        for name in ("server-root", "client-root", "other-root"):
            issue(self.work, self.ssl, name, name)
        issue(self.work, self.ssl, "mixed-root", "mixed-root", algorithm="ML-DSA-44")
        issue(self.work, self.ssl, "server", DNS, "server-root", "serverAuth", dns=DNS)
        issue(self.work, self.ssl, "bad-san", DNS, "server-root", "serverAuth", dns="other.fixture.test")
        issue(self.work, self.ssl, "server-mixed", DNS, "mixed-root", "serverAuth", dns=DNS)
        for name, root, purpose, expired in (
            ("client", "client-root", "clientAuth", False),
            ("unenrolled", "client-root", "clientAuth", False),
            ("untrusted", "other-root", "clientAuth", False),
            ("expired", "client-root", "clientAuth", True),
            ("wrong-purpose", "client-root", "serverAuth", False),
            ("mixed", "mixed-root", "clientAuth", False),
        ):
            issue(self.work, self.ssl, name, name, root, purpose, expired=expired)
        self.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "server.key", "-outform", "DER", "-out", "server.pk8")
        self.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "bad-san.key", "-outform", "DER", "-out", "bad-san.pk8")
        self.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "server-mixed.key", "-outform", "DER", "-out", "server-mixed.pk8")
        self.put("server-root.der", "server-root.der")
        self.put("client-root.der", "client-root.der")
        self.put("server.der", "server.der")
        self.put("client.der", "client.der")
        self.put("server.pk8", "server.pk8")
        shutil.copyfile(rsa_certificate, self.work / "extra-rsa.pem")

    def put(self, destination, source):
        shutil.copyfile(self.work / source, self.material / destination)
        (self.material / destination).chmod(0o600)

    def ssl(self, *args):
        subprocess.run([self.openssl, *args], cwd=self.work, env=self.env,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=True, timeout=8)

    def client_args(self, port, *, sni=DNS, credential="client", protocol="-tls1_3",
                    groups="MLKEM768", sigalgs="mldsa65", ciphers=CIPHER, alpn="http/1.1",
                    verify_name=DNS, trace="client.trace", extra=()):
        args = [self.openssl, "s_client", "-quiet", "-ign_eof", "-connect", f"127.0.0.1:{port}",
                "-verify_hostname", verify_name, "-verify_return_error", "-x509_strict", "-check_ss_sig",
                "-CAfile", "server-root.pem", "-no-CApath", "-no-CAstore", "-no_ticket",
                "-groups", groups, "-sigalgs", sigalgs, "-ciphersuites", ciphers,
                "-trace", "-msgfile", trace]
        args += [protocol] if protocol else []
        args += ["-servername", sni] if sni is not None else ["-noservername"]
        args += ["-alpn", alpn] if alpn is not None else []
        if credential:
            args += ["-cert", credential + ".pem", "-key", credential + ".key"]
        return [*args, *extra]

    def client(self, port, *, host=DNS, host_port=None, request=None, **tls):
        if request is None:
            destination = port if host_port is None else host_port
            request = f"GET /health HTTP/1.1\r\nHost: {host}:{destination}\r\nConnection: close\r\n\r\n".encode("ascii")
        return subprocess.run(self.client_args(port, **tls), cwd=self.work, env=self.env, input=request,
                              capture_output=True, timeout=8)


@contextmanager
def baseline(fixture, *, chain=None, certificate="server", alpn="http/1.1", mutual=True):
    """Owned comparison used only to reproduce the missing HTTP authority checks."""
    report = fixture.work / "baseline-ready.log"
    args = [fixture.openssl, "s_server", "-accept", "127.0.0.1:0", "-naccept", "1", "-www",
            "-cert", certificate + ".pem", "-key", certificate + ".key", "-verify_return_error",
            "-verifyCAfile", "client-root.pem", "-tls1_3", "-groups", "MLKEM768", "-sigalgs", "mldsa65",
            "-ciphersuites", CIPHER, "-alpn", alpn, "-no_ticket", "-num_tickets", "0", "-no_cache"]
    if mutual:
        args += ["-Verify", "1"]
    if chain:
        args += ["-cert_chain", chain]
    with report.open("wb") as output, subprocess.Popen(args, cwd=fixture.work, env=fixture.env,
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.DEVNULL) as child:
        try:
            until = time.monotonic() + 5
            while time.monotonic() < until:
                ready = re.search(rb"^ACCEPT 127\.0\.0\.1:(\d+)$", report.read_bytes(), re.M)
                if ready:
                    yield int(ready[1])
                    return
                if child.poll() is not None:
                    break
                time.sleep(0.02)
            raise AssertionError("owned comparison failed to bind")
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=4)


def red(fixture):
    failures = []
    for label, options in (("wrong SNI", {"sni": "other.fixture.test"}),
                           ("wrong Host", {"host": "other.fixture.test"})):
        with baseline(fixture) as port:
            result = fixture.client(port, **options)
            if b"HTTP/1.0 200 ok" in result.stdout:
                failures.append(label)
                print(f"RED: ordinary pinned mTLS served HTTP despite {label}", flush=True)
    assert len(failures) == 2, "both authority gaps must be observable in the comparison"
    raise SystemExit(1)


@contextmanager
def server(fixture, binary, *, extra=(), readiness_timeout=5, stdin=subprocess.DEVNULL,
           snapshot=None, isolate=True):
    with owned_probe([binary, fixture.material, *extra], stdin=stdin, env=fixture.env, isolate=isolate) as child:
        with Startup(child, "owned endpoint", timeout=readiness_timeout, snapshot=snapshot) as startup:
            port = startup.port()
        yield child, port


def outcome(child, expected):
    stdout, stderr = child.communicate(timeout=6)
    assert stdout == expected + b"\n" and not stderr, (expected, stdout, stderr)
    assert child.returncode == (0 if expected == b"ADMITTED" else 1)


def qualify(fixture, binary):
    def exchange(label, expected, **options):
        with server(fixture, binary) as (child, port):
            client = fixture.client(port, **options)
            outcome(child, expected)
            assert client.stdout == (RESPONSE if expected == b"ADMITTED" else b""), label
        print(label, flush=True)

    def fixed_trace():
        trace = (fixture.work / "client.trace").read_text()
        hello = re.search(r"(?m)^    ServerHello, Length=\d+\n([\s\S]+?)(?=^Received TLS Record)", trace)
        assert hello and "cipher_suite {0x13, 0x02} " + CIPHER in hello[1]
        assert re.search(r"extension_type=supported_versions\(43\)[^\n]+\n\s+TLS 1\.3 \(772\)", hello[1])
        assert re.search(r"extension_type=key_share\(51\)[^\n]+\n\s+NamedGroup: MLKEM768 \(513\)", hello[1])
        proofs = re.findall(r"(?m)^    CertificateVerify, Length=\d+\n\s+Signature Algorithm: mldsa65 \(0x0905\)$", trace)
        assert len(proofs) == 2
        assert "NewSessionTicket" not in trace and "early_data(42)" not in trace and "psk(41)" not in trace

    exchange("mutual fixed profile admitted", b"ADMITTED")
    fixed_trace()
    # Both fixture certificates last two days. Advance only the verifier's
    # clock, so the endpoint can still bind with valid local material.
    after_expiry = str(int(time.time()) + 3 * 86400)
    with server(fixture, binary) as (child, port):
        client = fixture.client(port, extra=("-attime", after_expiry))
        outcome(child, b"TLS_REFUSED")
        assert client.returncode != 0 and not client.stdout
        assert b"certificate has expired" in client.stderr, "missing client expiry rejection"
    print("client rejected expired server path before HTTP", flush=True)
    exchange("compatible alternative offers did not become negotiated fallback", b"ADMITTED", protocol=None,
             groups="MLKEM768:X25519", ciphers=CIPHER + ":TLS_AES_128_GCM_SHA256", alpn="h2,http/1.1")
    fixed_trace()
    with baseline(fixture) as port:
        result = fixture.client(port, extra=("-cert_chain", "extra-rsa.pem"))
        assert b"HTTP/1.0 200 ok" in result.stdout, "ordinary PKIX control did not accept the unused RSA certificate"
    print("ordinary PKIX accepted the unused RSA certificate control", flush=True)
    for name, options in (
        ("missing SNI", {"sni": None}), ("wrong SNI", {"sni": "other.fixture.test"}),
        ("client required a different server SAN", {"verify_name": "other.fixture.test"}),
        ("missing ALPN", {"alpn": None}), ("wrong ALPN", {"alpn": "h2"}),
        ("legacy TLS", {"protocol": "-tls1_2", "groups": "X25519"}),
        ("classical-only", {"groups": "X25519"}), ("hybrid-only", {"groups": "X25519MLKEM768"}),
        ("RSA signature only", {"sigalgs": "rsa_pss_rsae_sha256"}),
        ("alternate PQ signature", {"sigalgs": "mldsa44"}),
        ("alternate cipher", {"ciphers": "TLS_AES_128_GCM_SHA256"}),
        ("missing client certificate", {"credential": None}),
        ("un-enrolled client", {"credential": "unenrolled"}), ("untrusted client", {"credential": "untrusted"}),
        ("expired client", {"credential": "expired"}), ("wrong-purpose client", {"credential": "wrong-purpose"}),
        ("mixed client issuer", {"credential": "mixed", "extra": ("-cert_chain", "mixed-root.pem")}),
        ("unused RSA chain element", {"extra": ("-cert_chain", "extra-rsa.pem")}),
    ):
        exchange(name, b"TLS_REFUSED", **options)
    exchange("offered PSK", b"TLS_REFUSED", extra=("-psk_identity", "fixture-only", "-psk", "00" * 32))
    assert "psk(41)" in (fixture.work / "client.trace").read_text(), "client did not offer PSK"
    exchange("wrong Host after successful TLS", b"HTTP_REFUSED", host="other.fixture.test")
    exchange("wrong Host port after successful TLS", b"HTTP_REFUSED", host_port=1)
    exchange("unexpected plaintext framing", b"HTTP_REFUSED", request=b"GET /else HTTP/1.1\r\n")
    exchange("partial request exceeds one connection deadline", b"TIMED_OUT", request=b"GET ")
    with server(fixture, binary) as (child, port):
        with socket.create_connection(("127.0.0.1", port), timeout=4) as stalled:
            outcome(child, b"TIMED_OUT")
            assert stalled.recv(1) == b""
    print("idle handshake exceeded one connection deadline", flush=True)
    with server(fixture, binary) as (child, port):
        with socket.create_connection(("127.0.0.1", port), timeout=4) as cleartext:
            cleartext.sendall(f"GET /health HTTP/1.1\r\nHost: {DNS}:{port}\r\nConnection: close\r\n\r\n".encode())
            outcome(child, b"TLS_REFUSED")
            assert b"HTTP/" not in cleartext.recv(256)
    print("plain HTTP never reached dispatch", flush=True)

    def startup_refused():
        result = subprocess.run([binary, fixture.material], env=fixture.env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (1, b"CONFIG_REFUSED\n", b"")

    for label, files in (
        ("wrong DNS SAN", {"server.der": "bad-san.der", "server.pk8": "bad-san.pk8"}),
        ("mixed server issuer", {"server.der": "server-mixed.der", "server.pk8": "server-mixed.pk8",
                                 "server-root.der": "mixed-root.der"}),
        ("wrong server private key", {"server.pk8": "bad-san.pk8"}),
        ("expired enrolled client", {"client.der": "expired.der"}),
        ("mixed enrolled client root", {"client.der": "mixed.der", "client-root.der": "mixed-root.der"}),
        ("wrong enrolled certificate purpose", {"client.der": "wrong-purpose.der"}),
    ):
        for target, source in files.items():
            fixture.put(target, source)
        startup_refused()
        for target in files:
            fixture.put(target, target)
        print(label + " refused before bind", flush=True)
    key = fixture.material / "server.pk8"
    key.chmod(0o644)
    startup_refused()
    key.unlink()
    key.symlink_to(fixture.work / "server.pk8")
    startup_refused()
    key.unlink()
    fixture.put("server.pk8", "server.pk8")
    print("public-mode and symlinked private keys refused before bind", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    parser.add_argument("--rsa-certificate", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--server", type=Path)
    mode.add_argument("--red", action="store_true")
    args = parser.parse_args()
    openssl = args.openssl_prefix.resolve() / "bin/openssl"
    with tempfile.TemporaryDirectory(prefix="fw-http-pq-") as directory:
        fixture = Fixture(Path(directory), openssl)
        fixture.setup(args.rsa_certificate.resolve())
        if args.red:
            red(fixture)
        qualify(fixture, args.server.resolve())


if __name__ == "__main__":
    main()
