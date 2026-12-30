"""Controlled loopback client for one public read. Only synthetic peers."""
import argparse
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

from qualify import DNS, Fixture, baseline, issue, server
from qualify_dispatch import response


def comparison(fixture):
    with baseline(fixture, chain="extra-rsa.pem") as port:
        result = fixture.client(port)
        return b"HTTP/1.0 200 ok" in result.stdout


def compile_probe(args, binary):
    prefix = args.openssl_prefix
    library = next(prefix / name for name in ("lib", "lib64") if (prefix / name / "libssl.a").is_file())
    libraries = ["-ldl", "-pthread"] if sys.platform.startswith("linux") else []
    subprocess.run([*args.compiler[1:], "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-I", prefix / "include", "-I", args.cert_policy.parent, args.source,
                    library / "libssl.a", library / "libcrypto.a", *libraries, "-o", binary],
                   stdin=subprocess.DEVNULL, check=True, timeout=60)


def qualify(args, work):
    binary = work / "client"
    compile_probe(args, binary)
    fixture = Fixture(work, args.openssl_prefix / "bin/openssl")
    fixture.setup(args.rsa_certificate.resolve())
    fixture.env["FRAMEWORK_ENV"] = "test"
    fixture.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "client.key", "-outform", "DER", "-out", "client.pk8")
    fixture.ssl("x509", "-in", "extra-rsa.pem", "-outform", "DER", "-out", "rejected.der")
    issue(work, fixture.ssl, "successor", DNS, "server-root", "serverAuth", dns=DNS)
    issue(work, fixture.ssl, "past", DNS, "server-root", "serverAuth", dns=DNS, expired=True)
    run = work / "private-run"
    run.mkdir(mode=0o700)

    def read(port, *, peer="server", anchor="server-root", local="client", key="client", env=None):
        data = bytearray()
        for name in (peer+".der", anchor+".der", local+".der", "client-root.der", key+".pk8"):
            value = (work / name).read_bytes()
            data += struct.pack("!I", len(value)) + value
        with socket.create_connection(("127.0.0.1", port), timeout=3) as sock:
            sock.setblocking(True)
            fd = sock.fileno()
            return subprocess.run([binary, str(fd)], input=data, pass_fds=(fd,),
                                  cwd=work, env=fixture.env if env is None else env, capture_output=True, timeout=7)

    def owned():
        return server(fixture, args.worker.resolve(), extra=(args.helper.resolve(), run, DNS))

    def refused(result, reason):
        assert (result.returncode, result.stdout, result.stderr) == (1, b"", reason+b"\n"), (
            result.returncode, len(result.stdout), result.stderr[:80])

    # The comparison must actually serve HTTP with this extra certificate.
    assert comparison(fixture), "control peer did not exhibit the generic PKIX gap"
    with baseline(fixture, chain="extra-rsa.pem") as port:
        refused(read(port), b"PEER_REFUSED")
    with baseline(fixture, chain="other-root.pem") as port:
        refused(read(port), b"PEER_REFUSED")
    with baseline(fixture, certificate="successor") as port:
        refused(read(port), b"PEER_REFUSED")
    with baseline(fixture, mutual=False) as port:
        refused(read(port), b"PROFILE_REFUSED")
    with baseline(fixture, alpn="h2") as port:
        refused(read(port), b"TLS_REFUSED")

    for opts in (dict(peer="past"), dict(peer="bad-san"), dict(anchor="other-root"),
                 dict(anchor="rejected"), dict(local="expired"), dict(local="unenrolled"), dict(key="server")):
        with owned() as (child, port):
            refused(read(port, **opts), b"MATERIAL_REFUSED")
            out, err = child.communicate(timeout=6)
            assert child.returncode == 1 and not err and out.startswith(b"TYPED_HANDLER 0\n"), opts

    # Rotate the server between fresh listener processes. Neither the old
    # nor the new leaf implicitly authorizes the other under a common root.
    fixture.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "successor.key", "-outform", "DER", "-out", "successor.pk8")
    for current, other in (("server", "successor"), ("successor", "server")):
        fixture.put("server.der", current+".der")
        fixture.put("server.pk8", current+".pk8")
        with owned() as (child, port):
            refused(read(port, peer=other), b"PEER_REFUSED")
            out, err = child.communicate(timeout=6)
            assert child.returncode == 1 and not err and out == b"TYPED_HANDLER 0\nTLS_REFUSED\n"
        with owned() as (child, port):
            result = read(port, peer=current)
            assert result.returncode == 0 and not result.stderr, result.stderr[:80]
            response(result.stdout, 200, b"reading=41")
            out, err = child.communicate(timeout=6)
            assert child.returncode == 0 and not err and out == b"TYPED_HANDLER 1\nADMITTED\n"

    with socket.socket() as idle:
        idle.bind(("127.0.0.1", 0))
        idle.listen(3)
        idle.settimeout(2)
        clean = {k: v for k, v in fixture.env.items() if k != "FRAMEWORK_ENV"}
        for environment in (clean, dict(clean, FRAMEWORK_ENV="production")):
            result = read(idle.getsockname()[1], env=environment)
            assert result.returncode == 2 and not result.stdout and not result.stderr, (
                result.returncode, len(result.stdout), result.stderr[:92])
            with idle.accept()[0] as rejected:
                rejected.settimeout(2)
                assert rejected.recv(1) == b""
        started = time.monotonic()
        result = read(idle.getsockname()[1])
        assert result.returncode == -signal.SIGALRM and not result.stdout
        assert 3.9 <= time.monotonic() - started < 7
    print("Controlled client verified two pinned generations, refused other peers before HTTP and bounded a stalled handshake.")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("requires assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("worker", "helper", "openssl-prefix", "source", "cert-policy", "rsa-certificate"):
        parser.add_argument("--"+flag, required=True, type=Path)
    parser.add_argument("compiler", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.openssl_prefix.is_absolute():
        raise SystemExit("Set FRAMEWORK_OPENSSL_PREFIX to the absolute pinned OpenSSL prefix")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="fw-controlled-") as directory:
        qualify(args, Path(directory).resolve())
