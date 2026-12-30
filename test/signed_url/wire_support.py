"""Stdlib helpers shared by the signed-link wire tests: a real listener and a plain HTTP client."""
from contextlib import contextmanager
import http.client
import os
import selectors
import socket
import subprocess
from time import monotonic


def port_available():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        return reservation.getsockname()[1]


def request(port, target, *, method="GET", headers=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        connection.request(method, target, headers=headers or {})
        response = connection.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        connection.close()


def read_greeting(process, *, timeout, limit, label="signed fixture", chunk=4096):
    """Read a fixture's `NAME LINK` records up to `ready` from its stdout pipe,
    bounded in time and size. Returns the links by name, in greeting order."""
    welcome = bytearray()
    deadline = monotonic() + timeout
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while not welcome.endswith(b"ready\n"):
            remaining = deadline - monotonic()
            assert remaining > 0 and selector.select(timeout=remaining), f"{label} did not start"
            block = os.read(process.stdout.fileno(), chunk)
            assert block and len(welcome) + len(block) <= limit, f"invalid {label} greeting"
            welcome.extend(block)
    links = {}
    for line in welcome.decode("ascii").splitlines()[:-1]:
        name, separator, link = line.partition(" ")
        assert separator and name and name not in links, f"invalid {label} record"
        links[name] = link
    return links


@contextmanager
def listener(executable, log_path):
    port = port_available()
    with subprocess.Popen([executable, str(port), str(log_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(os.environ, FRAMEWORK_ENV="test"), text=True) as process:
        try:
            # The test capabilities stay in the anonymous controller pipe.
            links = read_greeting(process, timeout=8, limit=196608)
            yield port, links
        finally:
            if process.poll() is None:
                process.kill()
            _, stderr = process.communicate(timeout=5)
            assert not stderr, "signed wire fixture emitted diagnostics"
