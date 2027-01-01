"""Qualify the same-source supported worker listener on real loopback sockets."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys

EXE = str(Path(sys.argv[1]).resolve())


@contextmanager
def server(domains, reuse, maximum=128):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_") and k != "DATABASE_URL"}
    env["FRAMEWORK_ENV"] = "test"
    with subprocess.Popen([EXE, str(domains), "reuse" if reuse else "close", str(maximum)],
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
        result = {}
        try:
            assert select.select([child.stdout], [], [], 10)[0], "startup timed out"
            line = child.stdout.readline().strip()
            assert line.startswith("READY "), (line, child.poll())
            result["port"] = int(line.split()[1])
            yield result
        finally:
            child.terminate()
            try:
                out, err = child.communicate(timeout=8)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate(timeout=3)
                raise
            assert child.returncode == 0, (child.returncode, err)
            stats = [line[6:] for line in out.splitlines() if line.startswith("STATS ")]
            assert len(stats) == 1, (out, err)
            result.update(json.loads(stats[0]))


def request(port, path="/api/text/63", connection=None):
    owned = connection is None
    conn = connection or HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        conn.request("GET", path, headers={"Accept": "*/*"})
        res = conn.getresponse()
        data = res.read()
        assert res.status == 200
        if path == "/api/json":
            expected = {"data": [{"type": "items", "id": str(n), "attributes": {
                "name": "item " + str(n), "active": True, "value": n}} for n in range(1, 17)]}
            assert json.loads(data) == expected
            assert res.getheader("Content-Type") == "application/vnd.api+json"
        else:
            assert data == b"x" * 128
        return res.will_close
    finally:
        if owned:
            conn.close()


for domains in (1, 2, 3, 4):
    with server(domains, True) as result:
        port = result["port"]
        with ThreadPoolExecutor(32) as pool:
            list(pool.map(lambda _: request(port, "/api/json"), range(256)))
        with closing(HTTPConnection("127.0.0.1", port, timeout=4)) as conn:
            conn.connect()
            first = conn.sock
            for index in range(16):
                closed = request(port, connection=conn)
                assert closed == (index == 15), (index, closed)
                if index < 15:
                    assert conn.sock is first
            assert conn.sock is None
        # Cancellation must release an idle keep-alive connection as well.
        idle = HTTPConnection("127.0.0.1", port, timeout=4)
        request(port, connection=idle)
    assert result["domains_seen"] == domains, result
    assert result["peak_active"] <= 128, result
    assert result["connections"] == 258, result
    assert result["managed_allocated_bytes"] > 0, result
    assert idle.sock.recv(1) == b""
    idle.close()
    print(f"domains={domains}: exact JSON, 16-response cap, fresh connections and shutdown passed")

with server(4, True, maximum=4) as result:
    port = result["port"]
    held = [HTTPConnection("127.0.0.1", port, timeout=4) for _ in range(4)]
    for conn in held:
        request(port, connection=conn)
    extra = socket.create_connection(("127.0.0.1", port), timeout=4)
    extra.sendall(f"GET /api/text/63 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode())
    extra.settimeout(.1)
    try:
        extra.recv(1)
        raise AssertionError("global connection admission limit was bypassed")
    except socket.timeout:
        pass
    held[0].close()
    extra.settimeout(4)
    assert extra.recv(64).startswith(b"HTTP/1.1 200 ")
    extra.close()
    for conn in held:
        conn.close()
assert result["connections"] == 5 and result["peak_active"] == 4, result
print("Global connection limit applies across domains")

with server(1, False) as result:
    assert request(result["port"])
print("One-request connection mode remains available")

# Wire validation precedes semantic request-line errors, even on another domain.
for domains in (1, 4):
    with server(domains, True) as result:
        port = result["port"]
        authority = f"Host: 127.0.0.1:{port}\r\n".encode()
        cases = [
            (b"", 505),
            (b"Malformed\r\n", 505),  # parser semantics follow version validation
            (b"X: invalid LF\n", 400),
            (b" folded\r\n", 400),
            (b"X: embedded\rCR\r\n", 400),
            (b"X: " + b"a" * 16384 + b"\r\n", 431),
            ((b"X: " + b"a" * 200 + b"\r\n") * 90, 431),
            (b"X: a\r\n" * 101, 431),
        ]
        for suffix, expected_status in cases:
            with socket.create_connection(("127.0.0.1", port), timeout=4) as conn:
                conn.sendall(b"GET /api/text/63 HTTP/1.0\r\n" + authority + suffix + b"\r\n")
                with conn.makefile("rb") as reply:
                    status = reply.readline().split(b" ")[1]
                    assert status == str(expected_status).encode(), (domains, expected_status, status)
                    headers = []
                    while True:
                        line = reply.readline()
                        assert line, "incomplete rejection headers"
                        if line == b"\r\n":
                            break
                        headers.append(line.lower())
                    assert b"connection: close\r\n" in headers
print("Wire CRLF, folding, byte/count bounds retain precedence over unsupported versions")
