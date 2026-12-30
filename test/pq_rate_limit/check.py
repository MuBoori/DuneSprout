"""Qualify least-privileged PostgreSQL quotas across mutual-PQ HTTP connections."""

from pathlib import Path
import os
import select
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

tests = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(tests / "http_pq"), str(tests)]
from qualify import DNS, Fixture, server
from qualify_listener import peer
from test_account_catalog import psql, require_owned_environment


def rows():
    return psql("ADMIN", "SELECT policy,peer,attempts FROM fw_public_limit_buckets ORDER BY policy,peer")


def request(port, claimed, *, path="/limited", host=DNS):
    return (f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\n"
            f"Forwarded: for={claimed}\r\nX-Forwarded-For: {claimed}\r\n\r\n").encode()


def check_response(wire, status):
    headers, separator, body = wire.partition(b"\r\n\r\n")
    assert separator and headers.startswith(f"HTTP/1.1 {status} ".encode()), wire
    assert b"connection: close" in headers.lower().split(b"\r\n"), headers
    if status == 200:
        assert body == b"limited read"
    else:
        retry = [line for line in headers.lower().split(b"\r\n") if line.startswith(b"retry-after: ")]
        assert len(retry) == 1 and 1 <= int(retry[0].split()[1]) <= 3600


def marker(process, expected):
    assert select.select([process.stdout], [], [], 5)[0], f"missing handler marker {expected!r}"
    assert process.stdout.readline() == expected + b"\n"


def qualify_one_shot(fixture, worker, helper, private):
    for claimed, status, entered in (("192.0.2.5", 200, 1), ("192.0.2.9", 429, 0)):
        with server(fixture, worker, extra=(helper, private), isolate=False) as (process, port):
            client = fixture.client(port, request=request(port, claimed))
            check_response(client.stdout, status)
            assert process.communicate(timeout=5) == (f"HANDLERS {entered}\n".encode(), b"")
            assert process.returncode == 0
    assert rows() == "baseline|7f000001|1"
    print("two one-shot PQ connections shared one PostgreSQL peer quota", flush=True)


def qualify_listener(fixture, worker, helper, private):
    # Reset the first owned case before using the two slots for these policies.
    psql("MIGRATION", """DELETE FROM fw_public_limit_buckets WHERE policy='baseline';
        UPDATE fw_public_limit_policies SET window_seconds=3600, quota=2 WHERE policy='baseline';
        UPDATE fw_public_limit_policies SET window_seconds=3600, quota=1 WHERE policy='independent'""")

    with server(fixture, worker, extra=(helper, private, "--listener"),
                stdin=subprocess.PIPE, isolate=False) as (process, port):
        bad_tls = fixture.client(port, credential="unenrolled", request=request(port, "192.0.2.5"))
        bad_host = fixture.client(port, request=request(port, "192.0.2.6", host="other.fixture.test"))
        assert not bad_tls.stdout and not bad_host.stdout
        assert rows() == ""

        with socket.create_connection(("127.0.0.1", port), timeout=4) as slow:
            began = time.monotonic()
            first = fixture.client(port, request=request(port, "192.0.2.7"))
            check_response(first.stdout, 200)
            assert not select.select([slow], [], [], 0)[0], "slow peer ended before independent request"
            assert rows() == "baseline|7f000001|1"
            assert slow.recv(1) == b""
            assert 2.0 <= time.monotonic() - began < 4.5
        assert rows() == "baseline|7f000001|1"

        # A preceding admission cannot authorize the next TLS or HTTP refusal.
        late_bad_tls = fixture.client(port, sni="other.fixture.test", request=request(port, "192.0.2.12"))
        late_bad_host = fixture.client(port, request=request(port, "192.0.2.13", host="other.fixture.test"))
        assert not late_bad_tls.stdout and not late_bad_host.stdout
        assert rows() == "baseline|7f000001|1"

        for claimed, status in (("192.0.2.8", 200), ("192.0.2.9", 429)):
            client = fixture.client(port, request=request(port, claimed))
            check_response(client.stdout, status)
            assert rows() == "baseline|7f000001|2"
        print("persistent TLS peers shared the direct IPv4 quota despite changed forwarding fields", flush=True)

        with peer(fixture, port, "/cancel", "cancel-rate-limit.trace") as pending:
            marker(process, b"CANCEL-ENTERED")
            assert rows() == "baseline|7f000001|2\nindependent|7f000001|1"
            marker(process, b"CANCEL-RELEASED")
            assert not pending.communicate(timeout=5)[0]
        denied = fixture.client(port, request=request(port, "192.0.2.10", path="/cancel"))
        check_response(denied.stdout, 429)
        limited = fixture.client(port, request=request(port, "192.0.2.11"))
        check_response(limited.stdout, 429)
        assert rows() == "baseline|7f000001|2\nindependent|7f000001|1"
        process.stdin.write(b"STOP\n")
        process.stdin.flush()
        assert process.communicate(timeout=5) == (b"HANDLERS 2 1\n", b"")
        assert process.returncode == 0
    assert not list(private.iterdir())
    print("bad, slow and cancelled peers left only the expected committed policy charges", flush=True)


def main():
    worker, example, helper, grants, rsa, openssl = [Path(arg).resolve() for arg in sys.argv[1:]]
    require_owned_environment()
    subprocess.run([example, "migrate", "--json"], check=True, capture_output=True, timeout=30)
    psql("ADMIN", "CREATE ROLE framework_public_limiter LOGIN;"
         "GRANT CONNECT ON DATABASE framework_test TO framework_public_limiter")
    psql("MIGRATION", grants.read_text())
    psql("MIGRATION", "UPDATE fw_public_limit_policies SET window_seconds=3600, quota=1 WHERE policy='baseline'")
    uri = "postgresql:///?" + urlencode(
        {"host": os.environ["FRAMEWORK_TEST_SOCKET"], "dbname": "framework_test", "user": "framework_public_limiter"})
    os.environ["FRAMEWORK_TEST_LIMITER_URI"] = uri
    assert psql("LIMITER", "SELECT current_user") == "framework_public_limiter"
    psql("LIMITER", "UPDATE fw_public_limit_policies SET quota=2 WHERE false", error="42501")
    psql("LIMITER", "UPDATE fw_public_limit_buckets SET peer='7f000002' WHERE false", error="42501")

    with tempfile.TemporaryDirectory(prefix="fw-pq-rate-") as directory:
        work = Path(directory).resolve()
        fixture = Fixture(work, openssl / "bin/openssl")
        fixture.setup(rsa)
        private = work / "runner"
        private.mkdir(mode=0o700)
        fixture.env.update(FRAMEWORK_ENV="test", FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL=uri)
        remaining = int(psql("ADMIN", "SELECT 3600 - floor(extract(epoch FROM clock_timestamp()))::bigint % 3600"))
        if remaining < 20:
            time.sleep(remaining + 1)
        qualify_one_shot(fixture, worker, helper, private)
        qualify_listener(fixture, worker, helper, private)


if __name__ == "__main__":
    main()
