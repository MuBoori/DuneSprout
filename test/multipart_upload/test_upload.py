"""Qualify typed multipart admission through the private account listener on owned PG."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from http.client import HTTPConnection, parse_headers
import os
from pathlib import Path
import secrets
import select
import socket
import subprocess
import sys
import tempfile
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog
import test_account_wire as wire

BOUNDARY = "Framework-QA_03-unique"
MEDIA = f'multipart/form-data; boundary="{BOUNDARY}"'
PATH = "/upload/create"


def part(name, value, *, filename=None, media=None):
    header = f'Content-Disposition: form-data; name="{name}"'
    if filename is not None:
        header += f'; filename="{filename}"'
    if media is not None:
        header += f"\r\nContent-Type: {media}"
    return header.encode("ascii") + b"\r\n\r\n" + value


def encode(parts):
    delimiter = b"--" + BOUNDARY.encode("ascii")
    return b"\r\n".join([*(delimiter + b"\r\n" + item for item in parts), delimiter + b"--\r\n"])


def body(pair, content=b"checked upload", *, name="document", filename="report.txt", media="text/plain"):
    return encode([part("_token", pair["csrf"].encode()),
                   part(name, content, filename=filename, media=media)])


def headers(port, pair, *, same_origin=True, media=MEDIA):
    fields = [("Content-Type", media)]
    if same_origin:
        fields.append(("Origin", f"http://127.0.0.1:{port}"))
    if pair:
        fields.append(("Cookie", "; ".join("fw-dev-" + k + "=" + v for k, v in pair.items())))
    return fields


def post(port, data, pair, *, path=PATH, same_origin=True, media=MEDIA, duplicate_media=False, content_encoding=None):
    with closing(HTTPConnection("127.0.0.1", port, timeout=6)) as connection:
        connection.putrequest("POST", path)
        for key, value in headers(port, pair, same_origin=same_origin, media=media):
            connection.putheader(key, value)
        if duplicate_media:
            connection.putheader("Content-Type", media)
        if content_encoding is not None:
            connection.putheader("Content-Encoding", content_encoding)
        connection.putheader("Content-Length", str(len(data)))
        connection.endheaders(data)
        response = connection.getresponse()
        return response.status, response.headers, response.read()


def request_head(port, pair, framing, *, path=PATH):
    fields = [("Host", f"127.0.0.1:{port}"), *headers(port, pair), *framing]
    return (f"POST {path} HTTP/1.1\r\n" +
            "".join(f"{name}: {value}\r\n" for name, value in fields) + "\r\n").encode()


def read_wire(stream):
    status = stream.readline().split()
    assert len(status) >= 2 and status[0] == b"HTTP/1.1", status
    fields = parse_headers(stream)
    return int(status[1]), fields, stream.read(int(fields["Content-Length"]))


def chunk_wire(data):
    chunks = []
    offset = 0
    while offset < len(data):
        size = min(len(data) - offset, 1 + offset % 7)
        chunks.extend((f"{size:x}\r\n".encode(), data[offset:offset + size], b"\r\n"))
        offset += size
    return b"".join(chunks)


def chunked_post(port, data, pair, *, path=PATH):
    with socket.create_connection(("127.0.0.1", port), timeout=6) as raw:
        raw.sendall(request_head(port, pair, [("Transfer-Encoding", "chunked")], path=path))
        raw.sendall(chunk_wire(data) + b"0\r\n\r\n")
        with raw.makefile("rb") as stream:
            return read_wire(stream)


def framing_controls(port, pair, data, private, limited):
    chunked = [("Transfer-Encoding", "chunked")]
    next_request = (f"GET /owned-missing HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                    "Connection: close\r\n\r\n").encode()

    def untouched():
        assert not list(private.iterdir()) and not list(limited.iterdir())

    def send_bad(fields, payload, expected):
        with socket.create_connection(("127.0.0.1", port), timeout=6) as raw:
            raw.sendall(request_head(port, pair, fields) + payload)
            with raw.makefile("rb") as stream:
                status, response, _ = read_wire(stream)
                assert status == expected and response["Connection"] == "close"
                assert stream.read(1) == b""
        untouched()

    send_bad(chunked + [("Content-Length", str(len(data)))], b"", 400)
    send_bad([("Content-Length", "10"), ("Content-Length", "10")], b"", 400)
    send_bad(chunked * 2, b"", 400)
    send_bad(chunked + [("Expect", "100-continue")], b"", 417)
    send_bad(chunked, b'10;bad=extension\r\n', 400)
    send_bad(chunked, chunk_wire(data) + b"0\r\nX-Trailer: no\r\n\r\n" + next_request, 400)
    send_bad(chunked, b"10001\r\n", 413)

    with socket.create_connection(("127.0.0.1", port), timeout=6) as raw:
        raw.sendall(request_head(port, pair, [("Content-Length", str(len(data)))]))
        raw.sendall(data[:-2])
        raw.shutdown(socket.SHUT_WR)
        with raw.makefile("rb") as stream:
            status, response, _ = read_wire(stream)
            assert status == 400 and response["Connection"] == "close"
    untouched()

    with socket.create_connection(("127.0.0.1", port), timeout=6) as raw:
        raw.sendall(request_head(port, pair, chunked) + chunk_wire(data))
        untouched()
        with raw.makefile("rb") as stream:
            status, response, _ = read_wire(stream)
            assert status == 408 and response["Connection"] == "close"
    untouched()

    with socket.create_connection(("127.0.0.1", port), timeout=6) as raw:
        raw.sendall(request_head(port, pair, chunked) + chunk_wire(data + next_request)
                    + b"0\r\n\r\n" + next_request)
        with raw.makefile("rb") as stream:
            verify_status(read_wire(stream), 422)
            assert read_wire(stream)[0] == 404
            assert stream.read(1) == b""
    untouched()


def login(port, account, password):
    pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    return wire.pair_redirect(wire.request(port, "POST", "/login", pair=pair,
        form={"_token": pair["csrf"], "email": account, "password": password}), "/account")


def verify_status(response, expected):
    status, fields, payload = response
    assert status == expected, (status, expected)
    assert not fields.get_all("Set-Cookie")
    assert b"report.txt" not in payload and b"checked upload" not in payload
    if expected == 303:
        assert fields.get_all("Location") == ["/account"] and payload == b""
    elif expected == 422:
        assert payload == b"Invalid input"


@contextmanager
def server(executable, env):
    with subprocess.Popen([executable, "serve"], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0]
            line = child.stdout.readline()
            assert line.startswith(b"LISTENING 127.0.0.1:"), child.stderr.read(1024)
            yield int(line.split(b":")[1]), child.stdout
        finally:
            child.terminate()
            try:
                child.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate(timeout=5)
                raise


def abort_body(port, pair):
    fields = "".join(f"{name}: {value}\r\n" for name, value in headers(port, pair))
    data = body(pair)
    with socket.create_connection(("127.0.0.1", port), timeout=3) as raw:
        request = f"POST {PATH} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n{fields}"
        raw.sendall(request.encode() + f"Content-Length: {len(data)}\r\n\r\n".encode() + data[:105])


def accounts(baseline, setup):
    env, alice, password = wire.owned_setup(baseline, setup, "upload-first@example.test")
    bob, other_password = "upload-second@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(bob, other_password.encode())[0] == 0
    catalog.psql("ADMIN", """CREATE ROLE framework_upload LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_upload""")
    catalog.psql("MIGRATION", """
        GRANT USAGE ON SCHEMA public TO framework_upload;
        GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot)
          ON public.fw_accounts TO framework_upload;
        GRANT SELECT (gate_key,version,capacity,physical,floor_ms), UPDATE (floor_ms)
          ON public.fw_session_gate TO framework_upload;
        GRANT SELECT (id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,
          observed_ms,idle_end_ms,absolute_end_ms), UPDATE (recipient_lock)
          ON public.fw_sessions TO framework_upload
    """)
    identity = catalog.psql("MIGRATION", """
        SELECT id FROM public.fw_accounts
         WHERE email_key IN ('upload-first@example.test','upload-second@example.test') ORDER BY email_key
    """).splitlines()
    upload_uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                                    dbname="framework_test", user="framework_upload"))
    env["FRAMEWORK_TEST_UPLOAD_URI"] = upload_uri
    return env, (alice, password), (bob, other_password), identity


@contextmanager
def storage_roots(env):
    with tempfile.TemporaryDirectory(prefix="private-upload-") as directory:
        root = Path(directory).resolve()
        private, limited = root / "private", root / "limited"
        for path in (private, limited):
            path.mkdir(mode=0o700)
        env["FRAMEWORK_TEST_UPLOAD_ROOT"] = str(root)
        yield private, limited


def main():
    baseline, setup, executable = [str(Path(arg).resolve()) for arg in sys.argv[1:4]]
    if "--baseline" in sys.argv[4:]:
        env, alice, password = wire.owned_setup(baseline, setup, "upload-first@example.test")
        with wire.server("--accounts", "--port=0", env=env, exe=baseline) as port:
            pair = login(port, alice, password)
            verify_status(post(port, body(pair), pair), 303)
        raise AssertionError("baseline unexpectedly accepted multipart upload route")
    env, (alice, password), (bob, other_password), identity = accounts(baseline, setup)
    with storage_roots(env) as (private, limited):
        with server(executable, env) as (port, events):
            first, second = login(port, alice, password), login(port, bob, other_password)
            valid = body(first)
            def reject(data, pair, *, expected=422, **options):
                verify_status(post(port, data, pair, **options), expected)
                assert not list(private.iterdir()) and not list(limited.iterdir())

            reject(valid, None, expected=403)
            reject(valid, first, same_origin=False, expected=403)
            reject(body(second), first, expected=403)
            reject(valid, first, media="application/x-www-form-urlencoded")
            reject(valid, first, duplicate_media=True)
            reject(valid, first, content_encoding="gzip")
            reject(body(first, filename="../report.txt"), first)
            reject(body(first, filename="report.jpg"), first)
            reject(body(first, b"private-payload", name="unchecked-private-field"), first)
            token = part("_token", first["csrf"].encode())
            document = part("document", b"x", filename="report.txt", media="text/plain")
            reject(encode([token]), first)
            reject(body(first, b"", filename="", media="application/octet-stream"), first)
            reject(body(first, b""), first)
            reject(body(first, media="application/octet-stream"), first)
            reject(body(first, b"bad\x00text"), first)
            reject(body(first, b"bad\xc0\xaf"), first)
            reject(valid[:-6], first)
            reject(valid + b"junk", first)
            reject(encode([document]), first, expected=403)
            reject(encode([token, token]), first, expected=403)
            reject(encode([token, document, document]), first)
            reject(body(first, b"x" * 8193), first, expected=413)
            reject(b"x" * 65537, first, expected=413)
            reject(body(first, b"x" * 65), first, path="/upload/quota", expected=413)
            reject(valid, first, path="/upload/unavailable", expected=503)
            verify_status(chunked_post(port, valid, first, path="/upload/unavailable"), 503)
            verify_status(chunked_post(port, body(second), first), 403)
            verify_status(chunked_post(port, b"x" * 10241, first), 413)
            reject(valid, first, path="/upload/policy-mismatch")
            verify_status(chunked_post(port, valid, first, path="/upload/policy-mismatch"), 422)
            framing_controls(port, first, valid, private, limited)
            with ThreadPoolExecutor(max_workers=2) as clients:
                interrupted = clients.submit(post, port, valid, first, path="/upload/cancel")
                assert select.select([events], [], [], 6)[0] and events.readline() == b"STAGED\n"
                staging = list(limited.iterdir())
                assert len(staging) == 1 and staging[0].name.startswith(".")
                assert staging[0].read_bytes() == b"checked upload" and staging[0].stat().st_mode & 0o777 == 0o600
                assert not list(private.iterdir())
                verify_status(interrupted.result(timeout=6), 408)
            abort_body(port, first)
            assert not list(private.iterdir()) and not list(limited.iterdir())
            private.chmod(0o500)
            try:
                verify_status(post(port, valid, first), 503)
                assert not list(private.iterdir())
            finally:
                private.chmod(0o700)
            # The first UTF-8 byte lands at the last byte of the listener's
            # first fixed-length slice.
            prefix = body(first, "é".encode()).index("é".encode())
            first_slice = b"x" * (4095 - prefix) + "é".encode()
            content = first_slice + b"x" * (8190 - len(first_slice)) + b"\r\n"
            assert len(content) == 8192
            assert body(first, content)[4095:4097] == "é".encode()
            sibling = login(port, alice, password)
            with ThreadPoolExecutor(max_workers=2) as clients:
                uploads = [clients.submit(send, port, body(pair, content), pair)
                           for send, pair in ((post, first), (chunked_post, sibling))]
                results = sorted((job.result(timeout=6) for job in uploads), key=lambda response: response[0])
                for result, expected in zip(results, (303, 409)):
                    verify_status(result, expected)
            left = private / ("account-" + identity[0])
            right = private / ("account-" + identity[1])
            assert left.read_bytes() == content and left.stat().st_mode & 0o777 == 0o600
            assert not right.exists()
            verify_status(post(port, valid, first), 409)
            assert left.read_bytes() == content
            false_boundary = b"second private upload\r\n--" + BOUNDARY.encode() + b"-\rliteral"
            verify_status(chunked_post(port, body(second, false_boundary), second), 303)
            assert right.read_bytes() == false_boundary
            assert right.stat().st_mode & 0o777 == 0o600
            assert {entry.name for entry in private.iterdir()} == {left.name, right.name}
            assert not list(limited.iterdir())
            assert wire.request(port, "GET", "/" + left.name)[0] == 404
            method, method_headers, _ = wire.request(port, "GET", PATH)
            assert method == 405 and method_headers.get_all("Allow") == ["POST"]
            wire.pair_redirect(wire.request(port, "POST", "/logout", pair=second,
                form={"_token": second["csrf"]}), "/login", clear=True)
            verify_status(post(port, body(second), second), 403)
            assert right.read_bytes() == false_boundary
    print("Owned multipart requests verified CSRF, exact content, bounded private promotion, and cancellation cleanup.")


if __name__ == "__main__":
    main()
