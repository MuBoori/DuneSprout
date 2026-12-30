"""Validate the typed rich-text fixture through the normal loopback listener."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import tempfile

from test_assets_wire import request


@contextmanager
def server(binary, *options):
    env = {name: value for name, value in os.environ.items() if not name.startswith("FRAMEWORK_")}
    with subprocess.Popen([binary, *options], env=dict(env, FRAMEWORK_ENV="test"),
                          stdout=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout], [], [], 8)[0], "rich-text fixture did not start"
            match = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", child.stdout.readline())
            assert match, "rich-text fixture readiness was invalid"
            yield int(match[1])
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)


def rendered(body):
    for fragment in (b"A &amp; B", b"<strong>bold</strong>", b"<em>emphasis</em>", b"<br",
                     b"<code>&lt;img&gt;</code>", b'href="/docs"', b"<strong>Guide</strong>"):
        assert fragment in body
    assert b"<img" not in body and b"<script" not in body


def wire(port):
    status, headers, body = request(port, "/")
    assert status == 200 and headers["Content-Type"] == "text/html; charset=utf-8"
    rendered(body)
    policy = headers["Content-Security-Policy"]
    assert policy == "default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'; style-src 'self'"
    assert headers["X-Content-Type-Options"] == "nosniff" and headers["Cache-Control"] == "no-store"
    assert request(port, "/docs")[2] == b"Safe destination"

    for url, code, text in [
        ("/unsafe-attribute", 422, b"Invalid rich text"),
        ("/unsafe-url", 422, b"Invalid rich text"),
        ("/malformed", 422, b"Invalid rich text"),
        ("/input-limit", 413, b"Rich text input too large"),
        ("/output-limit", 500, b"Internal server error"),
    ]:
        status, headers, body = request(port, url)
        assert (status, body) == (code, text), url
        assert headers["Content-Type"] == "text/plain; charset=utf-8"
        assert headers["Content-Security-Policy"] == policy
    status, headers, body = request(port, "/within-limit")
    assert status == 200 and 260_000 < len(body) < 262_144 and b"<em>ok</em>" in body
    assert int(headers["Content-Length"]) == len(body)
    status, _, body = request(port, "/large-plain")
    assert status == 200 and len(body) > 270_000
    print("Rich-text rendering, rejection, CSP and escaped response limits verified on the wire.")


def wire_bytes(port):
    with socket.create_connection(("127.0.0.1", port), timeout=5) as connection:
        connection.sendall((f"GET /within-limit HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                            "Connection: close\r\n\r\n").encode("ascii"))
        with connection.makefile("rb") as stream:
            return stream.read(262_145)


def framed_boundary(binary, sample):
    fill = 260_000 + 262_144 - len(sample)
    with server(binary, str(fill)) as port:
        framed = wire_bytes(port)
        assert framed.startswith(b"HTTP/1.1 200 OK\r\n") and len(framed) == 262_144
    with server(binary, str(fill + 1)) as port:
        framed = wire_bytes(port)
        assert framed.startswith(b"HTTP/1.1 500 ")
        assert framed.partition(b"\r\n\r\n")[2] == b"Internal server error"
    print("A 262,144-byte framed rich-text response passed and one extra byte triggered the fixed 500.")


def chrome_path(explicit):
    candidates = (explicit,) if explicit else (
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        shutil.which("chromium"), shutil.which("google-chrome"),
    )
    return next((path for path in candidates if path and Path(path).is_file()), None)


def native_browser(port, browser):
    def dom(url):
        with tempfile.TemporaryDirectory(prefix="fw-rich-chrome-") as profile:
            run = subprocess.run([browser, "--headless", "--no-first-run", "--no-default-browser-check",
                                  "--disable-background-networking", "--disable-sync", "--disable-component-update",
                                  "--no-proxy-server", "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
                                  f"--user-data-dir={profile}", "--dump-dom",
                                  f"http://127.0.0.1:{port}{url}"], capture_output=True, timeout=30)
        assert run.returncode == 0, f"Chrome exited with {run.returncode}"
        return run.stdout

    rendered(dom("/"))
    for target, message in [
        ("/unsafe-attribute", b"Invalid rich text"),
        ("/unsafe-url", b"Invalid rich text"),
        ("/input-limit", b"Rich text input too large"),
        ("/output-limit", b"Internal server error"),
    ]:
        document = dom(target)
        assert message in document
        assert not any(value in document for value in (b"blocked-marker", b"not delivered", b"onclick="))
    print("Chrome DOM preserved benign formatting and showed fixed failures for rejected input and output.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--browser")
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    with server(binary) as port:
        wire(port)
        sample = wire_bytes(port)
        if args.browser is not None:
            browser = chrome_path(args.browser)
            if not browser:
                parser.error("Native Chrome or Chromium is required for the browser gate.")
            native_browser(port, browser)
    framed_boundary(binary, sample)


if __name__ == "__main__":
    main()
