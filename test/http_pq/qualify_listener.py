"""Verify successive and concurrent mutual-PQ HTTP connections on owned loopback."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess
import tempfile
from time import monotonic

from qualify import DNS, Fixture
from qualify_dispatch import head, response
from startup import Startup, owned_probe


def line(child, timeout=5):
    assert select.select([child.stdout], [], [], timeout)[0], "owned listener report timeout"
    return child.stdout.readline().strip()


def arguments(worker, fixture, helper, work, port, maximum):
    return [worker, fixture.material, helper, work, DNS, str(port), str(maximum)]


@contextmanager
def listener(worker, fixture, helper, work, *, port=0, maximum=2, snapshot=None):
    with owned_probe(arguments(worker, fixture, helper, work, port, maximum),
                     stdin=subprocess.PIPE, env=fixture.env) as child:
        with Startup(child, "owned listener", timeout=5, snapshot=snapshot) as startup:
            assigned = startup.port()
        yield child, assigned


@contextmanager
def peer(fixture, port, path, trace, *, request=None, **tls):
    with subprocess.Popen(fixture.client_args(port, trace=trace, **tls), cwd=fixture.work, env=fixture.env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            child.stdin.write(head(port, path) if request is None else request)
            child.stdin.close()
            child.stdin = None
            yield child
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=4)


def control(child, command):
    child.stdin.write(command + b"\n")
    child.stdin.flush()


def stopped(child, expected=b"STOPPED"):
    stdout, stderr = child.communicate(timeout=6)
    assert stdout == expected + b"\n" and not stderr, (stdout, stderr)
    assert child.returncode == (0 if expected == b"STOPPED" else 1)


def before_bind(worker, fixture, helper, work, expected, *, maximum=2, environment="test"):
    env = fixture.env.copy()
    if environment is None:
        env.pop("FRAMEWORK_ENV")
    else:
        env["FRAMEWORK_ENV"] = environment
    with subprocess.Popen(arguments(worker, fixture, helper, work, 0, maximum),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=env) as child:
        try:
            child.wait(timeout=8)
            stopped(child, expected)
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=4)
    assert not list(work.iterdir())


def reading(fixture, port, number):
    wire = fixture.client(port, request=head(port, f"/reading/{number}")).stdout
    response(wire, 200, f"reading={number}".encode())


def stop_during_handler(child, fixture, port):
    with peer(fixture, port, "/hold/3", "shutdown.trace") as active:
        assert line(child) == b"ENTER 3"
        control(child, b"STOP")
        assert line(child) == b"LEFT 3"
        stopped(child)
        assert not active.communicate(timeout=5)[0]


def qualify(worker, fixture, installed_helper, *, bytecode):
    fixture.env["FRAMEWORK_ENV"] = "test"
    if stubs := os.environ.get("CAML_LD_LIBRARY_PATH"):
        fixture.env["CAML_LD_LIBRARY_PATH"] = stubs
    work = fixture.work / "run"
    work.mkdir(mode=0o700)
    helper = fixture.work / "helper"
    shutil.copyfile(installed_helper, helper)
    helper.chmod(0o500)
    if bytecode:
        with listener(worker, fixture, helper, work, snapshot=(work, helper.stat().st_size)) as (child, port):
            reading(fixture, port, 41)
            reading(fixture, port, 42)
            stop_during_handler(child, fixture, port)
        assert not list(work.iterdir())
        print("installed bytecode accepted successive PQ clients and released an active handler", flush=True)
        return

    before_bind(worker, fixture, helper, work, b"PRODUCTION_REFUSED", environment=None)
    before_bind(worker, fixture, helper, work, b"CONFIG_REFUSED", maximum=0)
    before_bind(worker, fixture, helper, work, b"CONFIG_REFUSED", maximum=9)
    fixture.material.chmod(0o755)
    try:
        before_bind(worker, fixture, helper, work, b"CREDENTIALS_REFUSED")
    finally:
        fixture.material.chmod(0o700)
    server_key = fixture.material / "server.pk8"
    server_key.chmod(0o644)
    try:
        before_bind(worker, fixture, helper, work, b"CREDENTIALS_REFUSED")
    finally:
        server_key.chmod(0o600)
    print("production, invalid bounds and unsafe enrollment refused before bind", flush=True)

    with listener(worker, fixture, helper, work) as (child, port):
        reading(fixture, port, 41)
        original = fixture.work / "original"
        helper.rename(original)
        helper.write_bytes(b"bytes that could never admit a helper")
        helper.chmod(0o500)
        reading(fixture, port, 42)
        assert len(list(work.iterdir())) == 1
        print("successive TLS peers used the one verified helper snapshot", flush=True)

        with peer(fixture, port, "/hold/1", "hold1.trace") as first:
            assert line(child) == b"ENTER 1"
            with peer(fixture, port, "/hold/2", "hold2.trace") as second:
                assert line(child) == b"ENTER 2"
                with peer(fixture, port, "/reading/303", "queued.trace") as queued:
                    assert not select.select([queued.stdout], [], [], 0.3)[0]
                    control(child, b"RELEASE 1")
                    assert line(child) == b"LEFT 1"
                    response(first.communicate(timeout=5)[0], 200, b"held=1")
                    response(queued.communicate(timeout=5)[0], 200, b"reading=303")
                    control(child, b"RELEASE 2")
                    assert line(child) == b"LEFT 2"
                    response(second.communicate(timeout=5)[0], 200, b"held=2")
        print("two active slots blocked a third request until one released", flush=True)

        with socket.create_connection(("127.0.0.1", port), timeout=4) as slow:
            start = monotonic()
            reading(fixture, port, 44)
            assert not select.select([slow], [], [], 0)[0], "slow socket already ended before fast response"
            assert slow.recv(1) == b""
            assert 2.0 <= monotonic() - start < 4.5
        print("an idle TLS peer expired independently of a fast authenticated request", flush=True)

        for options in ({"credential": "unenrolled"}, {"sni": "other.fixture.test"},
                        {"groups": "X25519"}, {"sigalgs": "rsa_pss_rsae_sha256"},
                        {"request": head(port, headers="Host: other.fixture.test:1\r\n")}):
            request_options = {"request": head(port), **options}
            assert not fixture.client(port, **request_options).stdout
            reading(fixture, port, 45)
        print("wrong peers, profile offers and Host stayed connection-local", flush=True)

        with peer(fixture, port, "/hold/3", "handler-timeout.trace") as timed:
            assert line(child) == b"ENTER 3"
            assert line(child) == b"LEFT 3"
            assert not timed.communicate(timeout=5)[0]
        reading(fixture, port, 46)
        print("an expired typed request cancelled its own handler and released its slot", flush=True)

        stop_during_handler(child, fixture, port)
        assert not list(work.iterdir())
        with socket.socket() as refused:
            refused.settimeout(1)
            assert refused.connect_ex(("127.0.0.1", port)) != 0
    print("stop revoked an active response and released the listener and helper snapshot", flush=True)

    helper.unlink()
    original.rename(helper)
    with listener(worker, fixture, helper, work, port=port) as (child, rebound):
        assert rebound == port
        reading(fixture, rebound, 55)
        fixture.put("client.der", "unenrolled.der")
        try:
            switched = fixture.client(rebound, request=head(rebound), credential="unenrolled")
            assert not switched.stdout
            stopped(child, b"CREDENTIALS_REFUSED")
        finally:
            fixture.put("client.der", "client.der")
    assert not list(work.iterdir())
    print("same port rebound and a valid replacement enrollment could not change its sealed identity", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", required=True, type=Path)
    parser.add_argument("--helper", required=True, type=Path)
    parser.add_argument("--openssl-prefix", required=True, type=Path)
    parser.add_argument("--rsa-certificate", required=True, type=Path)
    parser.add_argument("--installed-byte", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="fw-http-pq-listener-") as directory:
        fixture = Fixture(Path(directory).resolve(), args.openssl_prefix.resolve() / "bin/openssl")
        fixture.setup(args.rsa_certificate.resolve())
        qualify(args.worker.resolve(), fixture, args.helper.resolve(), bytecode=args.installed_byte)


if __name__ == "__main__":
    main()
