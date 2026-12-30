"""Verify load-generator connection reuse and response-mismatch detection."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/ok")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        status = 503 if self.path in ("/busy", "/bad-busy") else 201 if self.path == "/bad-status" else 200
        self.send_response(status)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"no" if self.path in ("/bad-body", "/bad-busy") else b"ok")

    def log_message(self, *args):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, tempfile.TemporaryDirectory() as directory:
    worker = Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
        expected = Path(directory)/"expected.body"
        expected.write_bytes(b"ok")
        for reuse in (False, True):
            for path in ("/ok", "/bad-body", "/bad-status", "/redirect"):
                result = subprocess.run([sys.argv[1], "-url", f"http://127.0.0.1:{server.server_port}{path}",
                    "-expected", str(expected), "-clients", "1", "-duration", "1s", "-requests", "32",
                    "-keep-alive="+str(reuse).lower()], capture_output=True, text=True, timeout=10)
                assert result.stdout, (result.returncode, result.stderr)
                data = json.loads(result.stdout)
                if path == "/ok":
                    assert result.returncode == 0 and data["errors"] == 0 and data["requests"] == 32, data
                    assert data["connections"] == (1 if reuse else 32), data
                else:
                    assert result.returncode != 0 and data["errors"] == 32, data
        for path, accepted in (("/busy", True), ("/bad-busy", False)):
            result = subprocess.run([sys.argv[1], "-url", f"http://127.0.0.1:{server.server_port}{path}",
                "-expected", str(expected), "-expected-overload", str(expected), "-requests", "4"],
                capture_output=True, text=True, timeout=10)
            report = json.loads(result.stdout)
            assert report["submitted"] == report["completed_http"] == 4 and report["requests"] == 0
            assert report["overloaded"] == (4 if accepted else 0)
            assert report["errors"] == (0 if accepted else 4)
            assert result.returncode == (0 if accepted else 2)
    finally:
        server.shutdown()
        worker.join()
print("Load generator verifies bodies/statuses and actual reuse/reconnect counts")
