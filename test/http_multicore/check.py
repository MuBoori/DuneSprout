"""Qualify the opt-in two-domain bootstrap through real loopback HTTP."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.client import HTTPConnection
import os
from pathlib import Path
import select
import socket
import subprocess
import sys

EXE = Path(sys.argv[1]).resolve()


@contextmanager
def launch(mode, *, environment="test"):
    settings = dict(os.environ, EIO_BACKEND="posix", FRAMEWORK_ENV=environment)
    with subprocess.Popen([EXE, mode], env=settings, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)


def line(process):
    assert select.select([process.stdout], [], [], 8)[0], "runtime did not report progress"
    return process.stdout.readline()


def control(process, instruction):
    process.stdin.write(instruction + b"\n")


def finish(process, expected):
    out, err = process.communicate(timeout=8)
    assert (process.returncode, out, err) == (0, expected, b""), (process.returncode, out, len(err))


with launch("environment", environment="production") as process:
    finish(process, b"production-refused\n")
for mode in ("environment-changed", "backend", "budget", "sealed"):
    with launch(mode) as process:
        finish(process, b"refused\n")
with launch("reject") as process:
    finish(process, b"unavailable\nreleased\n")
for mode in ("foreign-registry", "foreign-route", "foreign-endpoint", "foreign-sink"):
    with launch(mode) as process:
        assert line(process) == b"unavailable\n", f"{mode} reached readiness"
        finish(process, b"released\n")
for mode, expected in (("early-stop", b"stopped\nreleased\n"), ("cancel", b"released\n")):
    with launch(mode) as process:
        assert line(process) == b"STARTING\n"
        control(process, b"stop")
        finish(process, expected)

for mode, expected in (("idle", b"stopped\nreleased\n"), ("duplicate", b"unavailable\nreleased\n")):
    with launch(mode) as process:
        assert line(process).startswith(b"READY ")
        control(process, b"stop")
        finish(process, expected)

def request(port):
    client = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        client.request("GET", "/hold", headers={"Connection": "close"})
        response = client.getresponse()
        assert response.status == 200
        return response.read()
    finally:
        client.close()


with launch("shared-buffer") as process:
    ready = line(process).split()
    assert ready[0] == b"READY"
    assert request(int(ready[1])) in (b"first", b"second")
    control(process, b"stop")
    finish(process, b"stopped\nreleased\n")

with launch("spread") as process:
    ready = line(process).split()
    assert len(ready) == 2 and ready[0] == b"READY"
    port = int(ready[1])
    with ThreadPoolExecutor(8) as clients:
        workers = set(clients.map(lambda _: request(port), range(64)))
    assert workers == {b"first", b"second"}, "both domain-local registries must serve real requests"
    control(process, b"stop")
    finish(process, b"stopped\nreleased\n")

with launch("normal") as process:
    ready = line(process).split()
    assert len(ready) == 2 and ready[0] == b"READY"
    port = int(ready[1])
    request = f"GET /hold HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode("ascii")
    with socket.create_connection(("127.0.0.1", port), timeout=5) as first:
        first.sendall(request)
        with socket.create_connection(("127.0.0.1", port), timeout=5) as second:
            second.sendall(request)
            assert line(process) == b"HOLDING\n"
            with socket.create_connection(("127.0.0.1", port), timeout=5) as excess:
                excess.sendall(request)
                excess.settimeout(0.15)
                try:
                    excess.recv(1)
                except socket.timeout:
                    pass
                else:
                    raise AssertionError("global admission limit was bypassed")
                control(process, b"stop")
                assert line(process) == b"SEALED\n"
                first.sendall(request)  # an existing keep-alive connection may only drain
                control(process, b"release")
                for connection in (first, second):
                    with connection.makefile("rb") as visible:
                        assert visible.readline() == b"HTTP/1.1 200 OK\r\n"
                        length = None
                        while (header := visible.readline()) != b"\r\n":
                            assert header
                            if header.lower().startswith(b"content-length:"):
                                length = int(header.split(b":", 1)[1])
                        assert length in (5, 6)
                        assert visible.read(length) in (b"first", b"second")
                        try:
                            assert visible.read() == b""
                        except ConnectionResetError:
                            pass
    finish(process, b"stopped\nreleased\n")

with launch("active-cancel") as process:
    ready = line(process).split()
    assert len(ready) == 2 and ready[0] == b"READY"
    port = int(ready[1])
    request = f"GET /hold HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode("ascii")
    with socket.create_connection(("127.0.0.1", port), timeout=5) as first, \
         socket.create_connection(("127.0.0.1", port), timeout=5) as second:
        first.sendall(request)
        second.sendall(request)
        assert line(process) == b"HOLDING\n"
        control(process, b"stop")
        finish(process, b"released\n")
        assert first.recv(1) == second.recv(1) == b""

print("Both domain-local registries, readiness refusal, global admission, keep-alive seal and cancellation verified.")
