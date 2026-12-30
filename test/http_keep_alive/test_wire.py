"""Exercise the reviewed listener over owned IPv4 loopback sockets."""

from contextlib import contextmanager
import http.client
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import time
import unittest


FIXTURE, DEMO = (str(Path(entry).resolve()) for entry in sys.argv[1:])
del sys.argv[1:]


def ready_line(child):
    assert select.select([child.stdout], [], [], 8)[0], "listener fixture timed out"
    return child.stdout.readline().strip()


@contextmanager
def listener(mode="reuse"):
    with subprocess.Popen([FIXTURE, mode], env=dict(os.environ, FRAMEWORK_ENV="test"),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          bufsize=0) as child:
        try:
            ready = ready_line(child)
            if not ready.startswith(b"LISTENING "):
                _, errors = child.communicate(timeout=4)
                raise AssertionError((ready, errors))
            yield child, int(ready.split()[1])
        finally:
            if child.poll() is None:
                try:
                    _, errors = child.communicate(b"STOP\n", timeout=8)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=4)
                    raise
                assert child.returncode == 0, errors


class Connection:
    def __init__(self, sock):
        self.socket = sock
        self.input = sock.makefile("rb")

    def send(self, *requests):
        self.socket.sendall(b"".join(requests))

    def response(self, *, head=False):
        line = self.input.readline(4097)
        assert line.startswith(b"HTTP/1.1 ") and line.endswith(b"\r\n"), line
        status = int(line.split()[1])
        headers = http.client.parse_headers(self.input)
        if head or status in (204, 205, 304):
            return status, headers, b""
        lengths = headers.get_all("Content-Length", [])
        assert len(lengths) == 1 and lengths[0].isdigit(), headers
        body = self.input.read(int(lengths[0]))
        assert len(body) == int(lengths[0]), (lengths, body)
        return status, headers, body

    def closed(self):
        try:
            return self.input.read(1) == b""
        except ConnectionResetError:
            return True


@contextmanager
def connect(port):
    with socket.create_connection(("127.0.0.1", port), timeout=8) as sock:
        conn = Connection(sock)
        try:
            yield conn
        finally:
            conn.input.close()


def request(port, target="/health", *, method="GET", headers=(), body=b"", host=None):
    if host is None:
        host = f"127.0.0.1:{port}"
    lines = [f"{method} {target} HTTP/1.1", f"Host: {host}", *headers, "", ""]
    return "\r\n".join(lines).encode("ascii") + body


class LoopbackReuse(unittest.TestCase):
    def reply(self, conn, code, body, *, close=False, head=False):
        got_status, headers, got_body = conn.response(head=head)
        self.assertEqual((got_status, got_body), (code, body))
        self.assertEqual(headers.get_all("Connection", []), ["close"] if close else [])
        return headers

    def test_ordinary_connections_still_close(self):
        with listener("close") as (_, port), connect(port) as conn:
            conn.send(request(port))
            self.reply(conn, 200, b"ok", close=True)
            self.assertTrue(conn.closed())

    def test_fresh_request_scope_and_client_close(self):
        with listener() as (_, port), connect(port) as conn:
            traces = []
            for options in ((), ("Connection: keep-alive, cLoSe",)):
                conn.send(request(port, "/scoped", headers=options))
                status, headers, body = conn.response()
                self.assertEqual(status, 200)
                self.assertEqual(headers.get_all("Connection", []), ["close"] if options else [])
                self.assertRegex(body, rb"^1 2 [0-9a-f]{32}$")
                traces.append(body.split()[-1])
            self.assertNotEqual(*traces)
            self.assertTrue(conn.closed())

    def test_fixed_and_chunked_pipeline_leaves_the_next_request_intact(self):
        with listener() as (_, port), connect(port) as conn:
            common = (f"Origin: http://127.0.0.1:{port}",
                      "Content-Type: application/x-www-form-urlencoded")
            fixed = request(port, "/echo", method="POST", headers=(*common, "Content-Length: 8"),
                            body=b"name=Ada")
            chunked = request(port, "/echo", method="POST", headers=(*common, "Transfer-Encoding: chunked"),
                              body=b"5\r\nname=\r\n3\r\nBob\r\n0\r\n\r\n")
            conn.send(fixed, chunked, request(port, headers=("Connection: close",)))
            self.reply(conn, 200, b"Ada")
            self.reply(conn, 200, b"Bob")
            self.reply(conn, 200, b"ok", close=True)
            self.assertTrue(conn.closed())

    def test_bodyless_frames_leave_the_next_response_intact(self):
        with listener() as (_, port), connect(port) as conn:
            conn.send(request(port, "/head", method="HEAD"), request(port, "/204"),
                      request(port, "/205"), request(port, "/304"),
                      request(port, headers=("Connection: close",)))
            self.assertIsNone(self.reply(conn, 200, b"", head=True).get("Content-Length"))
            self.assertIsNone(self.reply(conn, 204, b"").get("Content-Length"))
            self.assertEqual(self.reply(conn, 205, b"").get("Content-Length"), "0")
            self.assertIsNone(self.reply(conn, 304, b"").get("Content-Length"))
            self.reply(conn, 200, b"ok", close=True)
            self.assertTrue(conn.closed())

    def test_denial_never_inherits_the_previous_request_identity(self):
        with listener() as (_, port), connect(port) as conn:
            cookie = "Cookie: fixture=owner"
            conn.send(request(port, "/owned/9", headers=(cookie,)), request(port, "/owned/9"),
                      request(port, "/owned/8", headers=(cookie,)),
                      request(port, "/owned/9", headers=(cookie, "Connection: close")))
            self.reply(conn, 200, b"owned 1")
            self.reply(conn, 403, b"Forbidden")
            self.reply(conn, 403, b"Forbidden")
            self.reply(conn, 200, b"owned 2", close=True)
            self.assertTrue(conn.closed())

    def test_request_deadline_restarts_and_idle_expiry_is_silent(self):
        with listener("short") as (_, port), connect(port) as conn:
            conn.send(request(port))
            self.reply(conn, 200, b"ok")
            time.sleep(0.45)
            conn.send(request(port))
            self.reply(conn, 200, b"ok")
            wait_started = time.monotonic()
            self.assertTrue(conn.closed())
            self.assertGreater(time.monotonic() - wait_started, 1.0)
            with connect(port) as stalled:
                stalled.send(request(port))
                self.reply(stalled, 200, b"ok")
                stalled.send(request(port, "/echo", method="POST", headers=("Content-Length: 20",), body=b"name="))
                self.reply(stalled, 408, b"Request timeout", close=True)
                self.assertTrue(stalled.closed())

    def test_the_sixteenth_response_commits_close(self):
        with listener() as (child, port), connect(port) as conn:
            conn.send(*[request(port)] * 16, request(port, "/probe"))
            for index in range(16):
                self.reply(conn, 200, b"ok", close=index == 15)
            self.assertTrue(conn.closed())
            out, errors = child.communicate(b"STOP\n", timeout=8)
            self.assertEqual((child.returncode, out), (0, b""), errors)

    def test_invalid_authority_closes_before_a_buffered_successor(self):
        with listener() as (child, port), connect(port) as conn:
            conn.send(request(port), request(port, host="localhost"), request(port, "/probe"))
            self.reply(conn, 200, b"ok")
            self.reply(conn, 400, b"Invalid HTTP request", close=True)
            self.assertTrue(conn.closed())
            out, errors = child.communicate(b"STOP\n", timeout=8)
            self.assertEqual((child.returncode, out), (0, b""), errors)

    def test_incomplete_input_closes_and_releases_the_socket_slot(self):
        with listener() as (_, port), connect(port) as conn, connect(port) as other:
            conn.send(request(port))
            self.reply(conn, 200, b"ok")
            other.send(request(port))
            self.reply(other, 200, b"ok")
            with connect(port) as next_conn:
                next_conn.send(request(port, headers=("Connection: close",)))
                self.assertFalse(select.select([next_conn.socket], [], [], 0.15)[0])
                conn.send(request(port, "/echo", method="POST", headers=("Content-Length: 20",), body=b"name="))
                conn.socket.shutdown(socket.SHUT_WR)
                self.reply(conn, 400, b"Incomplete HTTP request", close=True)
                self.assertTrue(conn.closed())
                self.reply(next_conn, 200, b"ok", close=True)
                self.assertTrue(next_conn.closed())

    def test_second_request_keeps_the_body_limit(self):
        with listener() as (_, port), connect(port) as conn:
            conn.send(request(port), request(port, "/echo", method="POST", headers=("Content-Length: 1025",)))
            self.reply(conn, 200, b"ok")
            self.reply(conn, 413, b"Request body too large", close=True)
            self.assertTrue(conn.closed())

    def test_handler_failure_and_unknown_options_commit_close(self):
        with listener() as (child, port), connect(port) as conn:
            conn.send(request(port, "/failure"), request(port, "/probe"))
            self.reply(conn, 500, b"Internal server error", close=True)
            self.assertTrue(conn.closed())
            with connect(port) as other:
                other.send(request(port, headers=("Connection: unsupported",)), request(port, "/probe"))
                self.reply(other, 200, b"ok", close=True)
                self.assertTrue(other.closed())
            out, errors = child.communicate(b"STOP\n", timeout=8)
            self.assertEqual((child.returncode, out), (0, b""), errors)

    def test_shutdown_releases_active_scope_and_closes_idle_socket(self):
        with listener() as (child, port), connect(port) as idle, connect(port) as active:
            idle.send(request(port))
            self.reply(idle, 200, b"ok")
            active.send(request(port, "/park"), request(port, "/probe"))
            self.assertEqual(ready_line(child), b"PARKED")
            out, errors = child.communicate(b"STOP\n", timeout=8)
            self.assertEqual(child.returncode, 0, errors)
            self.assertEqual(out.splitlines(), [b"DRAINED", b"RELEASED"])
            self.assertTrue(idle.closed())
            self.assertTrue(active.closed())

    def test_demo_obeys_production_gate_when_opted_in(self):
        for profile in (None, "production"):
            env = dict(os.environ)
            env.pop("FRAMEWORK_ENV", None)
            if profile is not None:
                env["FRAMEWORK_ENV"] = profile
            result = subprocess.run([DEMO, "serve", "--port", "0", "--keep-alive"],
                                    env=env, capture_output=True, timeout=8)
            self.assertEqual((result.returncode, result.stdout, result.stderr),
                             (3, b"", b"Production listener disabled\n"))
        with subprocess.Popen([DEMO, "serve", "--port", "0", "--keep-alive"],
                              env=dict(os.environ, FRAMEWORK_ENV="test"),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as child:
            try:
                ready = ready_line(child)
                self.assertIsNotNone(re.fullmatch(rb"LISTENING 127\.0\.0\.1:\d+", ready), ready)
                port = int(ready.rsplit(b":", 1)[1])
                with connect(port) as conn:
                    conn.send(request(port), request(port, headers=("Connection: close",)))
                    self.reply(conn, 200, b"ok")
                    self.reply(conn, 200, b"ok", close=True)
                    self.assertTrue(conn.closed())
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=4)


if __name__ == "__main__":
    unittest.main(verbosity=2)
