"""Exercise enrollment cutover and revocation with owned mutual-PQ clients."""

import argparse
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess
import tempfile
import time

from qualify import Fixture, issue
from qualify_dispatch import head, response
from qualify_listener import control, line, peer
from startup import Startup, owned_probe


ORDER = ("server.der", "server-root.der", "client.der", "client-root.der")


def generation(fixture, sequence, name, leaf):
    directory = fixture.work / name
    directory.mkdir(mode=0o700)
    for material in (*ORDER, "server.pk8"):
        source = fixture.work / (leaf + ".der") if material == "client.der" else fixture.material / material
        target = directory / material
        shutil.copyfile(source, target)
        target.chmod(0o600)
    fingerprints = [hashlib.sha256((directory / name).read_bytes()).digest() for name in ORDER]
    certificate = hashlib.sha256(b"".join(fingerprints)).hexdigest()
    pub = fixture.work / (name + "-pub.pem")
    spki = fixture.work / (name + "-spki.der")
    fixture.ssl("x509", "-inform", "DER", "-in", directory / "client.der", "-pubkey", "-noout", "-out", pub)
    fixture.ssl("pkey", "-pubin", "-in", pub, "-outform", "DER", "-out", spki)
    key = hashlib.sha256(spki.read_bytes()).hexdigest()
    return str(sequence), directory, certificate, key


@contextmanager
def operator(fixture, worker, helper, work, approvals, *,
             floor="0", initial="1", environment="test", release_fault=False):
    env = fixture.env.copy()
    if environment is not None:
        env["FRAMEWORK_ENV"] = environment
    if release_fault:
        env["FRAMEWORK_TEST_PQ_RELEASE_FAULT"] = "1"
    arguments = [worker, helper, work, floor, initial, *(item for entry in approvals for item in entry)]
    with owned_probe(arguments, stdin=subprocess.PIPE, env=env) as child:
        yield child


def outcome(child, expected=b"RESULT OK"):
    stdout, stderr = child.communicate(timeout=6)
    assert stdout == expected + b"\n" and not stderr, (stdout, stderr)
    assert child.returncode == (0 if expected == b"RESULT OK" else 1)


def readiness(child, *, timeout=5, snapshot=None, label="owned operator"):
    with Startup(child, label, timeout=timeout, snapshot=snapshot) as startup:
        return startup.port()


def exchange(fixture, port, *, accepted=None, credential, **offers):
    client = fixture.client(port, request=head(port, "/health"), credential=credential, **offers)
    if accepted:
        response(client.stdout, 200, b"enrolled")
    else:
        assert not client.stdout


def command(child, verb, number, result):
    control(child, f"{verb} {number}".encode())
    assert line(child) == f"{verb} {result}".encode()


def finished_handshake(child):
    expires = time.monotonic() + 1.5
    diagnostic = b""
    while time.monotonic() < expires:
        remaining = max(0, expires - time.monotonic())
        if not select.select([child.stderr], [], [], remaining)[0]:
            break
        data = os.read(child.stderr.fileno(), 4096)
        if not data:
            break
        diagnostic += data
        if b"CONNECTION ESTABLISHED" in diagnostic:
            return
    raise AssertionError("the pending peer did not complete mutual TLS")


def qualification_byte(fixture, worker, helper, work, approvals, snapshot):
    with operator(fixture, worker, helper, work, approvals) as child:
        port = readiness(child, snapshot=snapshot)
        exchange(fixture, port, accepted=True, credential="client")
        command(child, "ACTIVATE", 2, "OK")
        exchange(fixture, port, credential="client")
        exchange(fixture, port, accepted=True, credential="unenrolled")
        command(child, "REVOKE", 2, "OK")
        exchange(fixture, port, credential="unenrolled")
        control(child, b"STOP")
        outcome(child)
    assert not list(work.iterdir())
    print("installed bytecode activated and revoked distinct enrolled peers on real mutual TLS", flush=True)


def qualification_concurrency(fixture, worker, helper, work, approvals, *, snapshot):
    for scenario in ("RACE_FLOOR", "CANCEL_WARMUP", "CANCEL_DRAIN"):
        with operator(fixture, worker, helper, work, approvals) as child:
            port = readiness(child, timeout=12, snapshot=snapshot, label=f"owned operator {scenario}")
            if scenario == "CANCEL_DRAIN":
                control(child, b"ARM_DRAIN")
                assert line(child) == b"ARM_DRAIN OK"
                with peer(fixture, port, "/hold", "cancel-drain.trace") as pending:
                    assert line(child) == b"ENTER"
                    control(child, b"CANCEL_DRAIN")
                    assert line(child) == b"LEFT"
                    assert line(child) == b"CANCEL_DRAIN OK"
                    assert not pending.communicate(timeout=5)[0]
                exchange(fixture, port, credential="client")
                exchange(fixture, port, accepted=True, credential="unenrolled")
                command(child, "ACTIVATE", 2, "SUPERSEDED")
            else:
                control(child, scenario.encode())
                assert line(child) == f"{scenario} OK".encode()
                exchange(fixture, port, credential="unenrolled")
                if scenario == "CANCEL_WARMUP":
                    exchange(fixture, port, accepted=True, credential="client")
                    command(child, "ACTIVATE", 2, "OK")
                    exchange(fixture, port, accepted=True, credential="unenrolled")
                else:
                    exchange(fixture, port, credential="client")
                    command(child, "ACTIVATE", 2, "SUPERSEDED")
            command(child, "ACTIVATE", 3, "OK")
            exchange(fixture, port, accepted=True, credential="third")
            control(child, b"STOP")
            outcome(child)
        assert not list(work.iterdir())
        print(f"verified operator concurrency scenario {scenario}", flush=True)


def qualification_cleanup_failure(fixture, worker, helper, work, approvals):
    with operator(fixture, worker, helper, work, approvals, release_fault=True) as child:
        port = readiness(child)
        with peer(fixture, port, "/hold", "release-fault.trace") as pending:
            assert line(child) == b"ENTER"
            control(child, b"REVOKE 1")
            assert line(child) == b"LEFT"
            assert line(child) == b"REVOKE CLEANUP_FAILED"
            assert not pending.communicate(timeout=5)[0]
        command(child, "REVOKE", 1, "CLEANUP_FAILED")
        command(child, "ACTIVATE", 2, "CLEANUP_FAILED")
        exchange(fixture, port, credential="unenrolled")
        control(child, b"STOP")
        outcome(child, b"RESULT CLEANUP_FAILED")
    assert not list(work.iterdir())
    print("injected peer release failure remained sticky across later revoke and activate", flush=True)


def qualify(fixture, worker, helper, *, bytecode):
    if stubs := os.environ.get("CAML_LD_LIBRARY_PATH"):
        fixture.env["CAML_LD_LIBRARY_PATH"] = stubs
    work = fixture.work / "operator"
    work.mkdir(mode=0o700)
    issue(fixture.work, fixture.ssl, "third", "third", "client-root", "clientAuth")
    # Produce a distinct certificate with the original enrolled private key.
    fixture.ssl("req", "-new", "-key", "client.key", "-subj", "/CN=reissued", "-out", "reissued.csr")
    fixture.ssl("x509", "-req", "-in", "reissued.csr", "-CA", "client-root.pem", "-CAkey", "client-root.key",
                "-CAcreateserial", "-extfile", "unenrolled.ext", "-days", "2", "-out", "reissued.pem")
    fixture.ssl("x509", "-in", "reissued.pem", "-outform", "DER", "-out", "reissued.der")
    first = generation(fixture, 1, "first", "client")
    second = generation(fixture, 2, "second", "unenrolled")
    third = generation(fixture, 3, "third-material", "third")
    reused = generation(fixture, 4, "reused", "reissued")
    assert reused[2] != first[2] and reused[3] == first[3]
    forged = (*reused[:3], "0" * 64)
    approvals = [first, second, third, forged]
    snapshot = (work, helper.stat().st_size) if bytecode else None
    qualification_concurrency(fixture, worker, helper, work, approvals, snapshot=snapshot)
    if bytecode:
        qualification_byte(fixture, worker, helper, work, approvals, snapshot)
        return

    for roster, floor, initial, environment, expected in (
        (approvals, "missing", "1", "test", b"RESULT MISSING_FLOOR"),
        (approvals, "2", "1", "test", b"RESULT SUPERSEDED"),
        (approvals, "0", "1", None, b"RESULT PRODUCTION_REFUSED"),
        ([first, reused], "0", "1", "test", b"RESULT INVALID_ROSTER"),
        ([first, ("1", *second[1:])], "0", "1", "test", b"RESULT INVALID_ROSTER"),
    ):
        with operator(fixture, worker, helper, work, roster, floor=floor, initial=initial,
                      environment=environment) as child:
            outcome(child, expected)
        assert not list(work.iterdir())
    print("missing and persisted floors, production, duplicate sequence and reused keys refused before bind",
          flush=True)

    with operator(fixture, worker, helper, work, approvals) as child:
        port = readiness(child)
        attempted_control = fixture.client(port, request=head(port, "/self-revoke"))
        response(attempted_control.stdout, 200, b"BUSY")
        exchange(fixture, port, accepted=True, credential="client")
        command(child, "ACTIVATE", 4, "ENROLLMENT_MISMATCH")
        bad_key = second[1] / "server.pk8"
        shutil.copyfile(fixture.work / "bad-san.pk8", bad_key)
        try:
            command(child, "ACTIVATE", 2, "CREDENTIALS_REFUSED")
            exchange(fixture, port, accepted=True, credential="client")
        finally:
            shutil.copyfile(fixture.work / "server.pk8", bad_key)
        print("request self-revocation, a mislabeled reused key and a failed candidate left the active peer available",
              flush=True)

        with peer(fixture, port, "/hold", "hold-a.trace") as pending:
            assert line(child) == b"ENTER"
            with peer(fixture, port, "/health", "partial-a.trace",
                      request=b"GET /health HTTP/1.1\r\n", extra=("-brief",)) as partial:
                finished_handshake(partial)
                control(child, b"ACTIVATE 2")
                assert line(child) == b"LEFT"
                assert line(child) == b"ACTIVATE OK"
                assert not partial.communicate(timeout=5)[0]
            assert not pending.communicate(timeout=5)[0]
        exchange(fixture, port, credential="client")
        exchange(fixture, port, accepted=True, credential="unenrolled")
        exchange(fixture, port, credential="unenrolled", sigalgs="rsa_pss_rsae_sha256")
        exchange(fixture, port, credential="unenrolled", protocol="-tls1_2", groups="X25519")
        command(child, "ACTIVATE", 1, "SUPERSEDED")
        command(child, "ACTIVATE", 2, "SUPERSEDED")
        print("cutover waited for old handler and authenticated partial-peer cleanup before returning", flush=True)

        with peer(fixture, port, "/hold", "hold-b.trace", credential="unenrolled") as pending:
            assert line(child) == b"ENTER"
            control(child, b"REVOKE 2")
            assert line(child) == b"LEFT"
            assert line(child) == b"REVOKE OK"
            assert not pending.communicate(timeout=5)[0]
        exchange(fixture, port, credential="unenrolled")
        exchange(fixture, port, credential="third")
        command(child, "REVOKE", 1, "OK")
        command(child, "ACTIVATE", 2, "SUPERSEDED")
        command(child, "ACTIVATE", 3, "OK")
        exchange(fixture, port, credential="unenrolled")
        exchange(fixture, port, accepted=True, credential="third")
        with socket.create_connection(("127.0.0.1", port), timeout=4) as raw:
            raw.sendall(head(port, "/health"))
            try:
                assert b"HTTP" not in raw.recv(4096)
            except ConnectionResetError:
                pass
        control(child, b"STOP")
        outcome(child)
        assert not list(work.iterdir())
        print("revocation drained the active response, closed admission and allowed only a higher enrollment",
              flush=True)

    with operator(fixture, worker, helper, work, approvals, floor="2", initial="3") as child:
        port = readiness(child)
        exchange(fixture, port, credential="client")
        exchange(fixture, port, credential="unenrolled")
        exchange(fixture, port, accepted=True, credential="third")
        control(child, b"STOP")
        outcome(child)
    assert not list(work.iterdir())
    print("restart used the supplied floor and served only the approved higher generation", flush=True)
    qualification_cleanup_failure(fixture, worker, helper, work, approvals)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", required=True, type=Path)
    parser.add_argument("--helper", required=True, type=Path)
    parser.add_argument("--openssl-prefix", required=True, type=Path)
    parser.add_argument("--rsa-certificate", required=True, type=Path)
    parser.add_argument("--installed-byte", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="fw-http-pq-operator-") as directory:
        fixture = Fixture(Path(directory).resolve(), args.openssl_prefix.resolve() / "bin/openssl")
        fixture.setup(args.rsa_certificate.resolve())
        qualify(fixture, args.worker.resolve(), args.helper.resolve(), bytecode=args.installed_byte)


if __name__ == "__main__":
    main()
