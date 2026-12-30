"""Check safe diagnostics through the normal owned loopback listener."""

from contextlib import contextmanager
import http.client
import io
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import unittest


FIXTURE = str(Path(sys.argv.pop(1)).resolve())
FORGED = "f" * 32
PRIVATE = (b"private-exception-marker", b"synthetic-credential-marker", FORGED.encode())


def line(child):
    assert select.select([child.stdout], [], [], 8)[0], "fixture output timed out"
    return child.stdout.readline().rstrip(b"\n")


@contextmanager
def listener(*, trace=True, profile="test", buffered=False):
    mode = "buffered" if buffered else ("trace" if trace else "untraced")
    with subprocess.Popen([FIXTURE, mode], stdin=subprocess.PIPE,
                          env=dict(os.environ, FRAMEWORK_ENV=profile), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as child:
        try:
            ready = line(child)
            port = re.fullmatch(rb"LISTENING (\d+)", ready)
            assert port is not None, ready
            yield child, int(port[1])
        finally:
            if child.poll() is None:
                child.terminate()
            out, errors = child.communicate(timeout=5)
            assert not any(marker in out or marker in errors for marker in PRIVATE), "private detail in listener output"


def request(port, *, path="/failure", method="GET", accept=()):
    fields = [f"{method} {path} HTTP/1.1", f"Host: 127.0.0.1:{port}",
              f"X-Request-ID: {FORGED}", f"Traceparent: 00-{FORGED}-0123456789abcdef-01",
              *[f"Accept: {value}" for value in accept], "", ""]
    with socket.create_connection(("127.0.0.1", port), timeout=8) as sock:
        sock.sendall("\r\n".join(fields).encode("ascii"))
        with sock.makefile("rb") as source:
            frame = source.read(16384)
            assert len(frame) < 16384, "fixture response limit"
    assert not any(marker in frame for marker in PRIVATE), "private detail in error response"
    head, separator, body = frame.partition(b"\r\n\r\n")
    assert separator, "incomplete response"
    status, _, fields = head.partition(b"\r\n")
    assert status.startswith(b"HTTP/1.1 "), status
    headers = http.client.parse_headers(io.BytesIO(fields + b"\r\n\r\n"))
    if method != "HEAD":
        assert headers.get_all("Content-Length") == [str(len(body))]
    return int(status.split()[1]), headers, body


def lifecycle(child, ending, *, trace=True):
    records = []
    for event in ("started", ending):
        notice = line(child)
        assert notice.startswith(b"LOG ") and not any(marker in notice for marker in PRIVATE)
        record = dict(field.split("=", 1) for field in notice[4:].decode("ascii").split())
        expected = {"source": "http", "event": event}
        if trace:
            assert re.fullmatch(r"[0-9a-f]{32}", record.get("trace_id", ""))
            expected["trace_id"] = record["trace_id"]
        assert record == expected, record
        records.append(record.get("trace_id"))
    assert records[0] == records[1], "one request used different lifecycle references"
    return records[0]


class ErrorWire(unittest.TestCase):
    def failure(self, child, port, media, *, trace=True, **request_options):
        status, headers, body = request(port, **request_options)
        reference = lifecycle(child, "failed", trace=trace)
        self.assertEqual(status, 500)
        self.assertEqual(headers.get_all("Content-Type"), [media])
        self.assertEqual(headers.get_all("X-Request-ID", []), [reference] if trace else [])
        self.assertEqual(headers.get_all("Vary"), ["Accept"])
        self.assertEqual(headers.get_all("Cache-Control"), ["no-store"])
        self.assertEqual(headers.get_all("Referrer-Policy"), ["no-referrer"])
        self.assertEqual(headers.get_all("Connection"), ["close"])
        self.assertIsNone(headers.get_all("Set-Cookie"))
        self.assertIn("default-src 'none'", headers["Content-Security-Policy"])
        return headers, body, reference

    def test_bounded_sink_retains_first_trace_and_counts_overflow(self):
        with listener(buffered=True) as (child, port):
            failed, headers, _ = request(port)
            self.assertEqual(failed, 500)
            self.assertEqual(request(port, path="/success")[0], 200)
            child.stdin.write(b"drain\n")
            self.assertEqual(line(child), b"DROPPED 2")
            self.assertEqual(lifecycle(child, "failed"), headers["X-Request-ID"])
            self.assertEqual(request(port, path="/success")[0], 200)
            child.stdin.write(b"drain\n")
            self.assertEqual(line(child), b"DROPPED 0")
            lifecycle(child, "returned")

    def test_plain_failure_returns_the_exact_failed_log_reference(self):
        with listener() as (child, port):
            _, body, _ = self.failure(child, port, "text/plain; charset=utf-8")
            self.assertEqual(body, b"Internal server error")

    def test_html_on_normal_listener_and_fresh_reporting_id(self):
        for profile in ("development", "test"):
            with self.subTest(profile=profile), listener(profile=profile) as (child, port):
                references = []
                for _ in range(2):
                    _, body, reference = self.failure(child, port, "text/html; charset=utf-8",
                        accept=("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",))
                    self.assertIn(b"<h1>Internal server error</h1>", body)
                    self.assertIn(reference.encode(), body)
                    references.append(reference)
                self.assertNotEqual(*references)

    def test_fixed_json_problem_and_head_forms(self):
        with listener() as (child, port):
            _, body, reference = self.failure(child, port, "application/json", path="/prepare",
                accept=("text/html;q=0.3", "application/json;q=0.9"))
            self.assertEqual(json.loads(body), {"code": "internal_error", "message": "Internal server error",
                                               "trace_id": reference})
            _, body, reference = self.failure(child, port, "application/problem+json",
                accept=("application/problem+json",))
            self.assertEqual(json.loads(body), {"type": "about:blank", "title": "Internal Server Error",
                                               "status": 500, "code": "internal_error", "trace_id": reference})
            headers, body, _ = self.failure(child, port, "application/json", method="HEAD",
                accept=("application/json",))
            self.assertEqual(body, b"")
            self.assertIsNone(headers.get_all("Content-Length"))

    def test_quality_exclusions_fallback_and_bounds(self):
        with listener() as (child, port):
            blocked = "application/json;q=0,application/*;q=1,text/html;q=0.4"
            self.failure(child, port, "text/html; charset=utf-8", accept=(blocked,))
            qualified = "text/html;charset=utf-8;q=0.8,text/html;q=0,application/json;q=0.5"
            with self.subTest(accept=qualified):
                self.failure(child, port, "text/html; charset=utf-8", accept=(qualified,))
            for accept in ((), ("*/*",), ("application/json;q=0.1,text/plain;q=1",),
                           ("text/html;q=0,application/json;q=0,*/*;q=1",),
                           ("text/plain;charset=us-ascii,*/*;q=1,application/json;q=0.25",),
                           ("application/json;q=invalid",), ("text/html,application/" + "a" * 4096,)):
                with self.subTest(accept=accept):
                    _, body, _ = self.failure(child, port, "text/plain; charset=utf-8", accept=accept)
                    self.assertEqual(body, b"Internal server error")

    def test_no_entropy_omits_the_correlation_reference(self):
        with listener(trace=False) as (child, port):
            _, body, reference = self.failure(child, port, "application/json", trace=False,
                accept=("application/json",))
            self.assertIsNone(reference)
            self.assertEqual(json.loads(body), {"code": "internal_error", "message": "Internal server error"})

    def test_success_and_terminal_denial_keep_their_existing_wire(self):
        with listener() as (child, port):
            for path, status, body, event in (("/success", 200, b"healthy", "returned"),
                                               ("/terminal", 403, b"Forbidden", "failed")):
                with self.subTest(path=path):
                    got, headers, data = request(port, path=path, accept=("application/json",))
                    lifecycle(child, event)
                    self.assertEqual((got, data), (status, body))
                    self.assertEqual(headers["Content-Type"], "text/plain; charset=utf-8")
                    self.assertIsNone(headers.get_all("Vary"))
                    self.assertIsNone(headers.get_all("X-Request-ID"))

    def test_production_listener_has_no_diagnostic_opt_in(self):
        env = dict(os.environ, FRAMEWORK_ENV="production")
        denied = subprocess.run([FIXTURE, "trace"], env=env, capture_output=True, timeout=8)
        self.assertEqual((denied.returncode, denied.stdout, denied.stderr),
                         (3, b"", b"Production listener disabled\n"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
