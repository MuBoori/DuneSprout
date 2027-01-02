"""Controlled loopback client for one public read. Only synthetic peers."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time

from qualify import DNS, Fixture, baseline, issue, server
from qualify_dispatch import response
from qualify_listener import control, line
from qualify_operator import command, generation, operator, outcome, provision, readiness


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


# A TLS 1.3 client may observe the server's refusal of its certificate
# during the handshake or on the first HTTP exchange. Check the server
# counter in either case. A wrong server pin must fail on the client.
STALE_CLIENT = (b"TLS_REFUSED", b"HTTP_REFUSED")


def accepted(result, body=b"reading=41"):
    assert result.returncode == 0 and not result.stderr, (result.returncode, result.stderr[:80])
    response(result.stdout, 200, body)


def denied(result, *reasons):
    assert result.returncode == 1 and not result.stdout, (result.returncode, len(result.stdout))
    assert result.stderr in [reason+b"\n" for reason in reasons], result.stderr[:80]


def count(child, n):
    control(child, b"READS")
    assert line(child) == f"READS {n}".encode()


def peers(child, started, live):
    """Wait for actual helper scopes. A transient excess also fails via peak."""
    deadline = time.monotonic() + 3
    while True:
        control(child, b"PEERS")
        report = line(child)
        name, total, active, peak = report.split()
        assert name == b"PEERS" and int(peak) <= 2 and int(total) <= started, report
        if (int(total), int(active), int(peak)) == (started, live, 2):
            return
        assert time.monotonic() < deadline, report
        time.sleep(0.02)


def bounded_admission(child, read, read_connected, old, new, recovered):
    # Connect each waiting socket while both helper slots are occupied.
    # Start the fixed TLS client on that same socket after the change.
    port = readiness(child)

    def connect():
        return socket.create_connection(("127.0.0.1", port), timeout=4)

    with connect() as first, connect() as second:
        peers(child, 2, 2)
        with connect() as waiting:
            peers(child, 2, 2)
            count(child, 0)
            first.close()
            accepted(read_connected(waiting, **old))
            count(child, 1)
            peers(child, 3, 1)
    peers(child, 3, 0)

    # Leave both connections silent until the listener expires them.
    start = time.monotonic()
    with connect() as first, connect() as second:
        peers(child, 5, 2)
        for idle in (first, second):
            assert idle.recv(1) == b""
            assert 2.0 <= time.monotonic() - start < 4.5
        peers(child, 5, 0)
        count(child, 1)

    with connect() as first, connect() as second:
        peers(child, 7, 2)
        with connect() as waiting:
            peers(child, 7, 2)
            command(child, "ACTIVATE", 2, "OK")
            assert first.recv(1) == second.recv(1) == b""
            # Trust the successor server to isolate stale client rejection.
            denied(read_connected(waiting, **dict(old, peer="successor")), *STALE_CLIENT)
            peers(child, 8, 0)
            count(child, 1)
    accepted(read(port, **new))
    peers(child, 9, 0)
    count(child, 2)

    with connect() as first, connect() as second:
        peers(child, 11, 2)
        command(child, "REVOKE", 2, "OK")
        assert first.recv(1) == second.recv(1) == b""
        peers(child, 11, 0)
        denied(read(port, **new), b"TLS_REFUSED")
        peers(child, 11, 0)
        count(child, 2)
    command(child, "ACTIVATE", 3, "OK")
    accepted(read(port, **recovered))
    peers(child, 12, 0)
    count(child, 3)
    with connect() as first, connect() as second:
        peers(child, 14, 2)
        control(child, b"STOP")
        outcome(child)
        assert first.recv(1) == second.recv(1) == b""


def restore(fixture, worker, helper, roster, backup, journal, minimum, read, old, new, recovered):
    # Model a replacement host with new paths and inodes. The controller's
    # acknowledged retirement is independent of both copies of the journal.
    root = fixture.work / "restored"
    root.mkdir(mode=0o700)
    run = root / "run"
    run.mkdir(mode=0o700)
    restored = [(seq, shutil.copytree(directory, root / seq), seal, key)
                for seq, directory, seal, key in roster]

    def start(directory, initial, approvals=restored):
        return operator(fixture, worker, helper, run, approvals, floor=minimum,
                        retained=directory, initial=initial, enrolled_routes=True)

    stale = root / "stale"
    stale.mkdir(mode=0o700)
    stale_file = stale / journal.name
    stale_file.write_bytes(backup)
    stale_file.chmod(0o600)
    # Even selecting a higher generation must not silently repair stale state.
    with start(stale, "3") as child:
        outcome(child, b"RESULT MISSING_FLOOR")
    assert stale_file.read_bytes() == backup and not list(run.iterdir())

    current = root / "reconciled"
    current.mkdir(mode=0o700)
    copy = current / journal.name
    shutil.copy2(journal, copy)
    with start(current, "2", restored[:2]) as child:
        outcome(child, b"RESULT MISSING_FLOOR")
    with start(current, "2") as child:
        outcome(child, b"RESULT SUPERSEDED")
    with start(current, "3") as child:
        port = readiness(child)
        # Both retired clients trust the replacement server for this check.
        for identity in (old, new):
            denied(read(port, **dict(identity, peer=recovered["peer"])), *STALE_CLIENT)
        count(child, 0)
        accepted(read(port, **recovered), b"enrolled-3 reading=41")
        count(child, 1)
        control(child, b"STOP")
        outcome(child)
    assert copy.read_bytes() == journal.read_bytes() and not list(run.iterdir())
    print("Controlled restore rejected stale state, denied 2 retired clients and served 1 recovery read.")


def cutover(args, fixture, run, read, read_connected):
    # Three approvals, one listener. Each pinned client has its own key,
    # and the first cutover also changes the server leaf under the same CA.
    work = fixture.work
    issue(work, fixture.ssl, "replacement", "replacement", "client-root", "clientAuth")
    issue(work, fixture.ssl, "recovery", "recovery", "client-root", "clientAuth")
    for name in ("replacement", "recovery"):
        fixture.ssl("pkcs8", "-topk8", "-nocrypt", "-in", name+".key",
                    "-outform", "DER", "-out", name+".pk8")
    first = generation(fixture, 1, "initial-material", "client")
    fixture.put("server.der", "successor.der")
    fixture.put("server.pk8", "successor.pk8")
    second = generation(fixture, 2, "replacement-material", "replacement")
    third = generation(fixture, 3, "recovery-material", "recovery")
    roster = [first, second, third]
    old = dict(peer="server", local="client", key="client")
    new = dict(peer="successor", local="replacement", key="replacement")
    recovered = dict(peer="successor", local="recovery", key="recovery")

    def during_request(child, port, pool, identity, operation):
        control(child, b"PAUSE_NEXT")
        assert line(child) == b"PAUSE_NEXT OK"
        pending = pool.submit(read, port, **identity)
        assert line(child) == b"ENTER"
        accepted(read(port, **identity))
        assert not pending.done()
        control(child, operation)
        assert line(child) == b"LEFT"
        assert line(child) == operation.split()[0] + b" OK"
        denied(pending.result(timeout=5), b"HTTP_REFUSED")

    worker, helper = args.operator.resolve(), args.helper.resolve()
    directory = fixture.work / "client-floor"
    directory.mkdir(mode=0o700)
    journal = provision(fixture, worker, helper, run, roster, directory)
    with operator(fixture, worker, helper, run, roster, environment="production") as child:
        outcome(child, b"RESULT PRODUCTION_REFUSED")
    assert not list(run.iterdir())

    with operator(fixture, worker, helper, run, roster) as child:
        bounded_admission(child, read, read_connected, old, new, recovered)
    assert not list(run.iterdir())
    print("Controlled admission verified 14 peer helpers, peak 2, 3 reads and clean shutdown.")

    with operator(fixture, worker, helper, run, roster, retained=directory) as child, ThreadPoolExecutor(max_workers=1) as pool:
        port = readiness(child)
        accepted(read(port, **old))
        count(child, 1)
        denied(read(port, **new), b"PEER_REFUSED")
        count(child, 1)
        during_request(child, port, pool, old, b"ACTIVATE 2")
        count(child, 3)
        denied(read(port, **old), b"PEER_REFUSED")
        denied(read(port, **dict(old, peer="successor")), *STALE_CLIENT)
        denied(read(port, **dict(new, peer="server")), b"PEER_REFUSED")
        count(child, 3)
        accepted(read(port, **new))
        backup = journal.read_bytes()
        assert backup.splitlines()[-1].startswith(b"v1 1 ")
        retire_through = "2"
        during_request(child, port, pool, new, b"REVOKE " + retire_through.encode())
        assert journal.read_bytes().startswith(backup + b"v1 2 ")
        count(child, 6)
        command(child, "ACTIVATE", 2, "SUPERSEDED")
        for pins in (old, new, recovered):
            denied(read(port, **pins), b"TLS_REFUSED")
        count(child, 6)
        command(child, "ACTIVATE", 3, "OK")
        denied(read(port, **new), *STALE_CLIENT)
        accepted(read(port, **recovered))
        count(child, 7)
        control(child, b"STOP")
        outcome(child)
    assert not list(run.iterdir())

    # Restart with the original operator minimum. The retained state alone
    # must rule out the retired generation.
    with operator(fixture, worker, helper, run, roster, retained=directory, initial="2") as child:
        outcome(child, b"RESULT SUPERSEDED")
    with operator(fixture, worker, helper, run, roster, retained=directory, initial="3") as child:
        port = readiness(child)
        denied(read(port, **new), *STALE_CLIENT)
        accepted(read(port, **recovered))
        count(child, 1)
        control(child, b"STOP")
        outcome(child)
    assert not list(run.iterdir())
    print("Controlled client verified cutover, revocation, handler counts and restart with a retained floor.")
    restore(fixture, worker, helper, roster, backup, journal, retire_through, read, old, new, recovered)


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

    def read_connected(sock, *, peer="server", anchor="server-root", local="client", key="client", env=None):
        data = bytearray()
        for name in (peer+".der", anchor+".der", local+".der", "client-root.der", key+".pk8"):
            value = (work / name).read_bytes()
            data += struct.pack("!I", len(value)) + value
        sock.setblocking(True)
        fd = sock.fileno()
        return subprocess.run([binary, str(fd)], input=data, pass_fds=(fd,),
                              cwd=work, env=fixture.env if env is None else env, capture_output=True, timeout=7)

    def read(port, **options):
        with socket.create_connection(("127.0.0.1", port), timeout=3) as sock:
            return read_connected(sock, **options)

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
    cutover(args, fixture, run, read, read_connected)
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
    for flag in ("worker", "operator", "helper", "openssl-prefix", "source", "cert-policy", "rsa-certificate"):
        parser.add_argument("--"+flag, required=True, type=Path)
    parser.add_argument("compiler", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not args.openssl_prefix.is_absolute():
        raise SystemExit("Set FRAMEWORK_OPENSSL_PREFIX to the absolute pinned OpenSSL prefix")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="fw-controlled-") as directory:
        qualify(args, Path(directory).resolve())
