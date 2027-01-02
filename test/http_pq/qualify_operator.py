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

from qualify import DNS, Fixture, issue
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
             floor="0", initial="1", environment="test", release_fault=False, retained=None,
             enrolled_routes=False):
    env = fixture.env.copy()
    env["FRAMEWORK_TEST_PQ_ENROLLED_ROUTES"] = "1" if enrolled_routes else "0"
    env.pop("FRAMEWORK_TEST_PQ_FLOOR_DIRECTORY", None)
    if retained is not None:
        env["FRAMEWORK_TEST_PQ_FLOOR_DIRECTORY"] = str(retained)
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


def provision(fixture, worker, helper, work, approvals, directory):
    with operator(fixture, worker, helper, work, approvals, retained=directory, initial="record") as child:
        data, errors = child.communicate(timeout=6)
        assert child.returncode == 0 and not errors and data.startswith(b"v1 0 ") and len(data) == 70
    roster = "".join(f"{seq} {seal} {key}\n" for seq, _, seal, key in sorted(approvals, key=lambda row: int(row[0])))
    anchor = hashlib.sha256(("dsprout-http-floor-v1\n" + "a"*64 + "\nhttp.fixture.test\n" + roster).encode()).hexdigest()
    assert data == b"v1 0 " + hashlib.sha256((anchor + "\nv1 0").encode()).hexdigest().encode() + b"\n"
    file = directory / "revocations-v1"
    with file.open("xb") as output:
        os.fchmod(output.fileno(), 0o600)
        output.write(data)
    return file


def qualification_routes(fixture, worker, helper, work, approvals, snapshot):
    with operator(fixture, worker, helper, work, approvals, enrolled_routes=True) as child:
        port = readiness(child, snapshot=snapshot)

        def check(credential, expected, claimed):
            headers = (f"Host: {DNS}:{port}\r\nX-Client-Id: {claimed}\r\n"
                       f"X-Forwarded-Client-Cert: {claimed}\r\n")
            peer = fixture.client(port, request=head(port, "/health", headers=headers),
                                  credential=credential)
            if expected is None:
                assert not peer.stdout
            else:
                response(peer.stdout, 200, f"enrolled-{expected}".encode())

        check("client", 1, 2)
        check("unenrolled", None, 1)
        command(child, "ACTIVATE", 4, "ENROLLMENT_MISMATCH")
        check("client", 1, 2)
        with peer(fixture, port, "/hold", "hold-routes.trace") as pending:
            assert line(child) == b"ENTER"
            control(child, b"ACTIVATE 2")
            assert line(child) == b"LEFT"
            assert line(child) == b"ACTIVATE OK"
            assert not pending.communicate(timeout=5)[0]
        check("client", None, 2)
        check("unenrolled", 2, 1)
        command(child, "REVOKE", 2, "OK")
        check("unenrolled", None, 3)
        command(child, "ACTIVATE", 3, "OK")
        check("third", 3, 1)
        control(child, b"STOP")
        outcome(child)
    assert not list(work.iterdir())
    print("Enrolled public routes followed three verified peers across cutover and revocation.", flush=True)


def qualification_byte(fixture, worker, helper, work, approvals, snapshot):
    directory = fixture.work / "byte-floor"
    directory.mkdir(mode=0o700)
    journal = provision(fixture, worker, helper, work, approvals, directory)
    with operator(fixture, worker, helper, work, approvals, retained=directory) as child:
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
    assert journal.read_bytes().splitlines()[-1].startswith(b"v1 2 ")
    print("installed bytecode activated and durably revoked distinct peers on real mutual TLS", flush=True)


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


def qualification_retained(fixture, worker, helper, work, approvals):
    directory = fixture.work / "retained"
    directory.mkdir(mode=0o700)

    def refused(expected=b"RESULT MISSING_FLOOR", *, roster=approvals, **options):
        with operator(fixture, worker, helper, work, roster, retained=directory, **options) as child:
            outcome(child, expected)

    refused(b"RESULT PRODUCTION_REFUSED", environment="production")
    refused()
    assert not list(directory.iterdir())
    journal = provision(fixture, worker, helper, work, approvals, directory)
    initial = journal.read_bytes()
    refused(floor="1")
    refused(roster=approvals[:3])
    for invalid in (b"", b"0\n", initial[:-1], initial + initial,
                    initial.replace(b"v1 0 ", b"v1 1 "), initial + b"x" * 65536):
        journal.write_bytes(invalid)
        refused()
        assert journal.read_bytes() == invalid
    journal.write_bytes(initial)
    journal.chmod(0o640)
    refused()
    journal.chmod(0o600)
    directory.chmod(0o755)
    refused()
    directory.chmod(0o700)
    alias = directory / "alias"
    alias.hardlink_to(journal)
    refused()
    alias.unlink()
    journal.rename(alias)
    journal.symlink_to(alias)
    refused()
    journal.unlink()
    alias.rename(journal)

    # Lose custody during rotation with an old request inside the handler.
    # No activation or continuation may succeed after a persistence failure.
    with operator(fixture, worker, helper, work, approvals, retained=directory) as child:
        port = readiness(child)
        with peer(fixture, port, "/hold", "floor-retirement.trace") as pending:
            assert line(child) == b"ENTER"
            journal.chmod(0o640)
            control(child, b"ACTIVATE 2")
            assert line(child) == b"LEFT"
            assert line(child) == b"ACTIVATE FLOOR_UNCONFIRMED"
            assert not pending.communicate(timeout=5)[0]
        journal.chmod(0o600)
        command(child, "REVOKE", 1, "FLOOR_UNCONFIRMED")
        command(child, "ACTIVATE", 2, "FLOOR_UNCONFIRMED")
        exchange(fixture, port, credential="client")
        control(child, b"STOP")
        outcome(child, b"RESULT FLOOR_UNCONFIRMED")
    assert journal.read_bytes() == initial

    # A hard stop can leave the owned helper snapshot behind. The journal
    # must survive independently and the advisory lock must be released.
    with tempfile.TemporaryDirectory(dir=fixture.work) as scratch:
        with operator(fixture, worker, helper, Path(scratch), approvals, retained=directory) as child:
            port = readiness(child)
            refused(b"RESULT BUSY")
            command(child, "ACTIVATE", 4, "ENROLLMENT_MISMATCH")
            assert journal.read_bytes() == initial
            exchange(fixture, port, accepted=True, credential="client")
            command(child, "ACTIVATE", 2, "OK")
            assert journal.read_bytes().splitlines()[-1].startswith(b"v1 1 ")
            command(child, "REVOKE", 2, "OK")
            retained = journal.read_bytes()
            assert retained.splitlines()[-1].startswith(b"v1 2 ")
            command(child, "REVOKE", 1, "OK")
            assert journal.read_bytes() == retained
            # Leave without STOP. owned_probe kills this private process group.
        assert child.returncode < 0
    refused(b"RESULT SUPERSEDED", initial="2")
    # Deleting an interior record must break the digest chain even when
    # the final sequence looks high enough.
    journal.write_bytes(initial + retained.splitlines(keepends=True)[-1])
    refused()
    journal.write_bytes(initial)
    refused(floor="2")
    journal.write_bytes(retained)
    with operator(fixture, worker, helper, work, approvals[::-1], retained=directory, initial="3") as child:
        port = readiness(child)
        exchange(fixture, port, accepted=True, credential="third")
        # Change a byte without changing permissions, inode or length. A
        # failed retention check must withdraw even a higher active peer.
        damaged = retained.replace(b"v1 2 ", b"v1 0 ")
        journal.write_bytes(damaged)
        command(child, "REVOKE", 1, "FLOOR_UNCONFIRMED")
        command(child, "ACTIVATE", 4, "FLOOR_UNCONFIRMED")
        exchange(fixture, port, credential="third")
        control(child, b"STOP")
        outcome(child, b"RESULT FLOOR_UNCONFIRMED")
        assert journal.read_bytes() == damaged
    refused()
    assert not list(work.iterdir())
    print("Private revocation journal survived a hard stop, rejected rollback below the minimum and sealed on drift.")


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
    qualification_routes(fixture, worker, helper, work, approvals, snapshot)
    if not bytecode:
        qualification_retained(fixture, worker, helper, work, approvals)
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
