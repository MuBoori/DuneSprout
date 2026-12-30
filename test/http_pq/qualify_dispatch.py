"""Drive a real typed public route over the owned PQ HTTP fixture."""

import argparse
import os
import re
import socket
import subprocess
from pathlib import Path
import tempfile
import time

from qualify import CIPHER, DNS, Fixture, issue, server
from startup import Startup, owned_probe


def head(port, target="/reading/41", *, method="GET", headers=None, version="HTTP/1.1"):
    if headers is None:
        headers = f"Host: {DNS}:{port}\r\n"
    return f"{method} {target} {version}\r\n{headers}\r\n".encode("ascii")


def response(wire, status, body, *, head_only=False):
    raw, end, actual = wire.partition(b"\r\n\r\n")
    assert end and actual == body, (status, wire)
    start, *lines = raw.split(b"\r\n")
    assert start.startswith(f"HTTP/1.1 {status} ".encode()), start
    headers = {}
    for line in lines:
        name, value = line.split(b": ", 1)
        assert name not in headers, name
        headers[name] = value
    assert headers[b"connection"] == b"close" and headers[b"cache-control"] == b"no-store"
    assert b"transfer-encoding" not in headers and b"set-cookie" not in headers and b"location" not in headers
    if head_only:
        assert b"content-length" not in headers
    else:
        assert headers[b"content-length"] == str(len(body)).encode()
    return headers


def red(fixture, binary):
    with server(fixture, binary) as (child, port):
        # This must fail at the actual typed wire response on the fixed-frame baseline.
        client = fixture.client(port, request=head(port))
        response(client.stdout, 200, b"reading=41")


def qualify(fixture, worker, helper, *, bytecode):
    work = fixture.work / "private-run"
    work.mkdir(mode=0o700)
    snapshot = (work, helper.stat().st_size) if bytecode else None
    fixture.env["FRAMEWORK_ENV"] = "test"
    if runtime := os.environ.get("CAML_LD_LIBRARY_PATH"):
        fixture.env["CAML_LD_LIBRARY_PATH"] = runtime

    def owned():
        return server(fixture, worker, extra=(helper, work, DNS), snapshot=snapshot)

    def checked_outcome(child, label, outcome, entered):
        stdout, stderr = child.communicate(timeout=6)
        assert stdout == b"TYPED_HANDLER " + str(entered).encode() + b"\n" + outcome + b"\n", (label, stdout)
        assert not stderr and child.returncode == (0 if outcome == b"ADMITTED" else 1), (label, stderr)

    def exchange(label, outcome=b"ADMITTED", entered=0, request=head, check=None, **options):
        with owned() as (child, port):
            begin = time.monotonic()
            client = fixture.client(port, request=request(port), **options)
            elapsed = time.monotonic() - begin
            checked_outcome(child, label, outcome, entered)
            if check is not None:
                check(client.stdout)
            else:
                assert not client.stdout, (label, client.stdout)
        assert not list(work.iterdir()), "private staging directory leaked"
        print(label, flush=True)
        return elapsed

    def before_bind(label, expected, *, native=helper, environment="test", dns=DNS, arguments=(),
                    verify_helper=False):
        env = fixture.env.copy()
        if environment is None:
            env.pop("FRAMEWORK_ENV")
        else:
            env["FRAMEWORK_ENV"] = environment
        cmd = [worker, fixture.material, native, work, dns, *arguments]
        with owned_probe(cmd, env=env, stdin=subprocess.DEVNULL) as child:
            with Startup(child, label, timeout=12 if bytecode else 8,
                         snapshot=snapshot if verify_helper else None) as startup:
                startup.refusal(expected)
        assert not list(work.iterdir()), "private staging directory leaked"
        print(label, flush=True)

    def cancelled():
        with owned() as (child, port):
            client = fixture.client(port, request=head(port, "/cancel"))
            assert not client.stdout
            checked_outcome(child, "handler cancellation", b"CANCELLED", 1)
            with socket.socket() as peer:
                peer.settimeout(1)
                assert peer.connect_ex(("127.0.0.1", port)) != 0
        assert not list(work.iterdir()), "private staging directory leaked after cancellation"
        print("handler cancellation closed the native listener and removed the private snapshot", flush=True)

    before_bind("unset environment refused before opening native helper", "PRODUCTION_REFUSED",
                native=work / "missing-helper", environment=None)
    before_bind("production refused before opening native helper", "PRODUCTION_REFUSED",
                native=work / "missing-helper", environment="production")
    before_bind("invalid environment refused before opening native helper", "ENV_REFUSED",
                native=work / "missing-helper", environment="staging")
    direct = subprocess.run([helper, fixture.material, DNS, "0"], env=fixture.env,
                            capture_output=True, timeout=3, stdin=subprocess.DEVNULL)
    assert (direct.returncode, direct.stdout, direct.stderr) == (1, b"CONFIG_REFUSED\n", b"")
    print("installed helper requires inherited control pipe endpoints", flush=True)
    before_bind("missing helper refused without readiness", "HELPER_REFUSED", native=work / "missing-helper")
    for binding in ("browser-public", "protected", "signed"):
        before_bind(binding + " registry refused even before helper admission", "NONPUBLIC_REFUSED",
                    arguments=("--registry", binding), native=work / "missing-helper")
    before_bind("invalid DNS configuration refused", "CONFIG_REFUSED", dns="*.fixture.test")
    before_bind("IP literal refused as DNS configuration", "CONFIG_REFUSED", dns="127.0.0.1")
    bad = fixture.work / "replaced-helper"
    bad.write_bytes(b"foreign executable bytes")
    bad.chmod(0o500)
    before_bind("wrong executable content refused before binding", "HELPER_REFUSED", native=bad)
    link = fixture.work / "symlink-helper"
    link.symlink_to(helper)
    before_bind("symlink helper refused before binding", "HELPER_REFUSED", native=link)
    fixture.material.chmod(0o755)
    try:
        before_bind("nonprivate credentials directory refused", "CREDENTIALS_REFUSED")
    finally:
        fixture.material.chmod(0o700)
    with socket.socket() as existing:
        existing.bind(("127.0.0.1", 0))
        existing.listen(1)
        arguments = ("--port", str(existing.getsockname()[1]))
        before_bind("different configured DNS refused before binding", "CREDENTIALS_REFUSED",
                    dns="other.fixture.test", arguments=arguments, verify_helper=True)
        before_bind("occupied explicit loopback port refused", "BIND_REFUSED",
                    arguments=arguments, verify_helper=True)

    exchange("numeric typed route returned its bound argument", entered=1,
             check=lambda wire: response(wire, 200, b"reading=41"))
    trace = (fixture.work / "client.trace").read_text()
    server_hello = re.search(r"(?m)^    ServerHello, Length=\d+\n([\s\S]+?)(?=^Received TLS Record)", trace)
    assert server_hello and "cipher_suite {0x13, 0x02} " + CIPHER in server_hello[1]
    assert "TLS 1.3 (772)" in server_hello[1] and "NamedGroup: MLKEM768 (513)" in server_hello[1]
    signatures = re.findall(
        r"(?m)^    CertificateVerify, Length=\d+\n\s+Signature Algorithm: mldsa65 \(0x0905\)$", trace)
    assert len(signatures) == 2
    assert all(field not in trace for field in ("NewSessionTicket", "early_data(42)", "psk(41)"))

    with socket.socket() as reserved:
        reserved.bind(("127.0.0.1", 0))
        client_port = reserved.getsockname()[1]
    exchange("public route observed the connected client port independently of HTTP authority", entered=1,
             extra=("-bind", f"127.0.0.1:{client_port}"),
             request=lambda port: head(port, "/peer", headers=f"Host: {DNS}:{port}\r\nForwarded: for=192.0.2.8\r\n"),
             check=lambda wire: response(wire, 200, str(client_port).encode()))

    if bytecode:
        exchange("installed bytecode refused wrong Host before dispatch", outcome=b"HTTP_REFUSED",
                 request=lambda port: head(port, headers=f"Host: other.fixture.test:{port}\r\n"))
        exchange("installed bytecode refused unenrolled peer before dispatch",
                 outcome=b"TLS_REFUSED", credential="unenrolled")
        cancelled()
        return

    def untrusted_authority(port):
        return head(port, "/reading/742", headers=(
            f"Host: {DNS}:{port}\r\nConnection: keep-alive\r\n"
            "Forwarded: host=other.fixture.test;proto=http\r\n"
            "X-Forwarded-Host: other.fixture.test\r\nX-Forwarded-Proto: http\r\n"
            "Cookie: __Host-fw-session=public-fixture-marker; __Host-fw-csrf=public-fixture-marker\r\n"
            "Origin: https://other.fixture.test\r\n"
            "Authorization: Bearer public-fixture-marker\r\n"))

    exchange("origin, proxy, credentials and keep-alive fields conferred no authority", entered=1,
             request=untrusted_authority, check=lambda wire: response(wire, 200, b"reading=742"))
    exchange("account path has no declaration even with injected credentials",
             request=lambda port: untrusted_authority(port).replace(b"/reading/742", b"/account"),
             check=lambda wire: response(wire, 404, b"Not found"))
    exchange("missing route used normal typed dispatch", request=lambda port: head(port, "/missing"),
             check=lambda wire: response(wire, 404, b"Not found"))
    exchange("invalid typed segment did not enter handler", request=lambda port: head(port, "/reading/01"),
             check=lambda wire: response(wire, 404, b"Not found"))

    def method_not_allowed(wire, *, head_only=False):
        body = b"" if head_only else b"Method not allowed"
        headers = response(wire, 405, body, head_only=head_only)
        assert headers[b"allow"] == b"GET"

    exchange("bodyless wrong method returned 405 and Allow",
             request=lambda port: head(port, method="POST"), check=method_not_allowed)
    exchange("HEAD denial suppressed the response body",
             request=lambda port: head(port, method="HEAD"),
             check=lambda wire: method_not_allowed(wire, head_only=True))

    def full_head(port):
        headers = f"hOsT: \t{DNS}:{port} \r\nContent-Length: 0\r\nX-Padding: "
        padding = 4096 - len(head(port, headers=headers + "\r\n"))
        return head(port, headers=headers + "x" * padding + "\r\n")

    exchange("maximum head bytes and zero-length framing admitted", entered=1, request=full_head,
             check=lambda wire: response(wire, 200, b"reading=41"))
    exchange("99 header fields including Host admitted", entered=1,
             request=lambda port: head(port, headers=f"Host: {DNS}:{port}\r\n" + "X: y\r\n" * 98),
             check=lambda wire: response(wire, 200, b"reading=41"))

    for label, fields in (
        ("missing Host", "Connection: close\r\n"),
        ("wrong DNS with correct Forwarded host", "Host: other.fixture.test:{0}\r\n"
         "Forwarded: host=http.fixture.test:{0};proto=https\r\n"),
        ("missing Host port", "Host: http.fixture.test\r\n"),
        ("wrong Host port", "Host: http.fixture.test:1\r\n"),
        ("duplicate identical Host", "Host: http.fixture.test:{0}\r\nHost: http.fixture.test:{0}\r\n"),
        ("comma-joined Host", "Host: http.fixture.test:{0},http.fixture.test:{0}\r\n"),
        ("nonzero Content-Length", "Host: http.fixture.test:{0}\r\nContent-Length: 1\r\n"),
        ("duplicate Content-Length", "Host: http.fixture.test:{0}\r\nContent-Length: 0\r\nContent-Length: 0\r\n"),
        ("Transfer-Encoding", "Host: http.fixture.test:{0}\r\nTransfer-Encoding: chunked\r\n"),
        ("Expect", "Host: http.fixture.test:{0}\r\nExpect: 100-continue\r\n"),
        ("Upgrade", "Host: http.fixture.test:{0}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"),
        ("obs-fold", "Host: http.fixture.test:{0}\r\n other\r\n"),
        ("100 header fields including Host", "Host: http.fixture.test:{0}\r\n" + "X: y\r\n" * 99),
        ("header budget", "Host: http.fixture.test:{0}\r\nX: " + "a" * 4096 + "\r\n"),
    ):
        exchange(label + " refused before dispatch", outcome=b"HTTP_REFUSED",
                 request=lambda port: head(port, headers=fields.format(port)))
    exchange("bare LF request line refused before dispatch", outcome=b"HTTP_REFUSED",
             request=lambda port: head(port).replace(b"\r\n", b"\n", 1))
    exchange("HTTP 1.0 refused before dispatch", outcome=b"HTTP_REFUSED",
             request=lambda port: head(port, version="HTTP/1.0"))
    exchange("absolute request-target refused without handler",
             request=lambda port: head(port, f"https://{DNS}:{port}/reading/41"),
             check=lambda wire: response(wire, 400, b"Invalid request target"))
    exchange("coalesced second request refused before dispatch", outcome=b"HTTP_REFUSED",
             request=lambda port: head(port) + head(port, "/reading/42"))
    for label, options in (
        ("wrong SNI despite valid Host", {"sni": "other.fixture.test"}),
        ("ALPN mismatch", {"alpn": "h2"}),
        ("classical group", {"groups": "X25519"}),
        ("legacy TLS", {"protocol": "-tls1_2", "groups": "X25519"}),
        ("RSA-only signature", {"sigalgs": "rsa_pss_rsae_sha256"}),
        ("unenrolled client", {"credential": "unenrolled"}),
        ("extra RSA chain element", {"extra": ("-cert_chain", "extra-rsa.pem")}),
    ):
        exchange(label + " refused before dispatch", outcome=b"TLS_REFUSED", **options)
    with owned() as (child, port):
        with socket.create_connection(("127.0.0.1", port), timeout=4) as peer:
            peer.sendall(head(port))
            try:
                received = peer.recv(4096)
            except ConnectionResetError:
                received = b""
            assert b"HTTP" not in received
        checked_outcome(child, "plaintext transport", b"TLS_REFUSED", 0)
    print("plaintext TCP refused before dispatch", flush=True)

    with owned() as (child, _):
        begin = time.monotonic()
        checked_outcome(child, "idle accept deadline", b"ACCEPT_REFUSED", 0)
        assert 2.0 <= time.monotonic() - begin < 5.0
    assert not list(work.iterdir()), "private staging directory leaked after idle accept"
    print("idle accept deadline removed the private snapshot without dispatch", flush=True)

    elapsed = exchange("partial head exhausted connection deadline without handler", outcome=b"TIMED_OUT",
                       request=lambda _: b"GET /reading/41 HTTP/1.1\r\n")
    assert 2.0 <= elapsed < 5.0, elapsed
    elapsed = exchange("entered handler exhausted same deadline without response", outcome=b"TIMED_OUT",
                       entered=1, request=lambda port: head(port, "/slow"))
    assert 2.0 <= elapsed < 5.0, elapsed

    exchange("handler exception returned one redacted 500", entered=1,
             request=lambda port: head(port, "/raise"),
             check=lambda wire: response(wire, 500, b"Internal server error"))
    exchange("oversized prepared response refused before TLS output", outcome=b"OUTPUT_REFUSED",
             entered=1, request=lambda port: head(port, "/oversize"))
    exchange("explicit public HEAD used the normal typed writer", entered=1,
             request=lambda port: head(port, "/head", method="HEAD"),
             check=lambda wire: response(wire, 200, b"", head_only=True))
    cancelled()

    other = "installed.fixture.test"
    issue(fixture.work, fixture.ssl, "server-other", other, "server-root", "serverAuth", dns=other)
    fixture.ssl("pkcs8", "-topk8", "-nocrypt", "-in", "server-other.key",
                "-outform", "DER", "-out", "server-other.pk8")
    fixture.put("server.der", "server-other.der")
    fixture.put("server.pk8", "server-other.pk8")
    with server(fixture, worker, extra=(helper, work, other)) as (child, port):
        request = head(port, headers=f"Host: {other}:{port}\r\n")
        client = fixture.client(port, sni=other, verify_name=other, request=request)
        checked_outcome(child, "configured alternate DNS", b"ADMITTED", 1)
        response(client.stdout, 200, b"reading=41")
    assert not list(work.iterdir()), "private staging directory leaked"
    print("configured alternate DNS bound the actual server SAN, SNI and Host", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--openssl-prefix", type=Path, required=True)
    parser.add_argument("--rsa-certificate", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--worker", type=Path)
    parser.add_argument("--helper", type=Path)
    parser.add_argument("--installed-byte", action="store_true")
    mode.add_argument("--red", type=Path, metavar="FIXED_SERVER")
    args = parser.parse_args()
    if args.worker and args.helper is None:
        parser.error("--worker requires --helper")
    with tempfile.TemporaryDirectory(prefix="fw-http-pq-dispatch-") as path:
        fixture = Fixture(Path(path).resolve(), args.openssl_prefix.resolve() / "bin/openssl")
        fixture.setup(args.rsa_certificate.resolve())
        if args.red:
            red(fixture, args.red.resolve())
        else:
            qualify(fixture, args.worker.resolve(), args.helper.resolve(), bytecode=args.installed_byte)


if __name__ == "__main__":
    main()
