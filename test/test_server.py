import http.client
from contextlib import closing
import os
import pathlib
import select
import selectors
import socket
import subprocess
import sys
import unittest
import time

SERVER, WIRE_SERVER = [str(pathlib.Path(value).resolve()) for value in sys.argv[1:]]
del sys.argv[1:]


def receive_all(connection):
    chunks = []
    while True:
        try:
            data = connection.recv(4096)
        except ConnectionResetError:
            if not chunks:
                raise
            break
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks)


def receive_status_prefix(connection):
    """Read through the first CRLF, retaining any following bytes from the same read."""
    timeout = connection.gettimeout()
    deadline = time.monotonic() + timeout
    prefix = bytearray()
    try:
        while b"\r\n" not in prefix:
            if len(prefix) == 4096:
                raise AssertionError("status line exceeds 4096 bytes")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("status line timed out")
            connection.settimeout(remaining)
            chunk = connection.recv(4096 - len(prefix))
            if not chunk:
                raise AssertionError("connection closed during status line")
            prefix.extend(chunk)
        return bytes(prefix)
    finally:
        connection.settimeout(timeout)


class ServerTests(unittest.TestCase):
    def test_listener_profile_gate(self):
        for command in ([SERVER, "serve", "--port", "0"], [WIRE_SERVER]):
            for profile, code in [(None, 3), ("", 2), ("production", 3), ("unknown", 2),
                                  ("development", 0), ("test", 0)]:
                env = os.environ.copy()
                env.pop("FRAMEWORK_ENV", None)
                if profile is not None:
                    env["FRAMEWORK_ENV"] = profile
                with self.subTest(command=command[0], profile=profile), subprocess.Popen(
                    command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
                ) as process:
                    try:
                        with selectors.DefaultSelector() as selector:
                            selector.register(process.stdout, selectors.EVENT_READ)
                            self.assertTrue(selector.select(timeout=5))
                        line = process.stdout.readline().strip()
                        if code:
                            self.assertEqual(line, "", "denied profile invoked listen callback")
                            self.assertEqual(process.wait(timeout=3), code)
                            message = "Production listener disabled" if code == 3 else "Invalid environment"
                            self.assertEqual(process.stderr.read().strip(), message)
                        else:
                            prefix = "LISTENING 127.0.0.1:"
                            self.assertTrue(line.startswith(prefix))
                            with socket.create_connection(("127.0.0.1", int(line[len(prefix):])), timeout=3):
                                pass
                    finally:
                        if process.poll() is None:
                            process.kill()
                            process.wait(timeout=5)
        result = subprocess.run([SERVER, "serve", "--port", "65536"], capture_output=True, text=True,
                                env=dict(os.environ, FRAMEWORK_ENV="test"), timeout=5)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (2, "", "Invalid limits\n"))

    def test_unrepresentable_timeout(self):
        for value in ["0.00000000001", "1e200", "nan"]:
            result = subprocess.run([SERVER, "serve", "--port", "0", "--request-timeout", value],
                                    env=dict(os.environ, FRAMEWORK_ENV="test"), capture_output=True, text=True, timeout=3)
            self.assertEqual((result.returncode, result.stdout, result.stderr), (2, "", "Invalid limits\n"))

    def test_busy_listener(self):
        with socket.socket() as occupied:
            occupied.bind(("127.0.0.1", 0))
            occupied.listen()
            result = subprocess.run([SERVER, "serve", "--port", str(occupied.getsockname()[1])],
                                    env=dict(os.environ, FRAMEWORK_ENV="test"),
                                    capture_output=True, text=True, timeout=5)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (5, "", "Listener unavailable\n"))

    def test_numeric_route_wire(self):
        with subprocess.Popen(
            [WIRE_SERVER, "numeric"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=dict(os.environ, FRAMEWORK_ENV="test"),
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5))
                line = process.stdout.readline().strip()
                self.assertTrue(line.startswith("LISTENING 127.0.0.1:"), line)
                port = int(line.rsplit(":", 1)[1])

                def request(method, target, cookie=None):
                    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request(method, target, headers={} if cookie is None else {"Cookie": cookie})
                        response = connection.getresponse()
                        return response.status, response.getheader("Allow"), response.read().decode()
                    finally:
                        connection.close()

                for name, status in (("default", 302), ("moved", 301), ("see", 303),
                                     ("temporary", 307), ("permanent", 308)):
                    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request("GET", "/go/" + name)
                        response = connection.getresponse()
                        self.assertEqual(response.status, status)
                        self.assertEqual(response.headers.get_all("Location"), ["/private/9"])
                        self.assertEqual(response.getheader("Cache-Control"), "no-store")
                        self.assertEqual(response.getheader("Referrer-Policy"), "no-referrer")
                        self.assertIsNone(response.getheader("Set-Cookie"))
                        self.assertEqual(response.read(), b"")
                    finally:
                        connection.close()
                self.assertEqual(request("GET", "/go/invalid"), (200, None, "refused"))
                self.assertEqual(request("GET", "/items/9223372036854775807"),
                                 (200, None, "public /items/9223372036854775807"))
                self.assertEqual(request("GET", "/1"), (200, None, "root /1"))
                self.assertEqual(request("GET", "/private/9")[0], 403)
                self.assertEqual(request("GET", "/private/8", "fixture=owner")[0], 403)
                self.assertEqual(request("GET", "/private/9", "fixture=owner"), (200, None, "owner/private/9"))
                self.assertEqual(request("GET", "/items/new?fixed=old"), (200, None, "exact"))
                self.assertEqual(request("HEAD", "/items/new"), (200, None, ""))
                for method in ("HEAD", "POST", "PATCH"):
                    self.assertEqual(request(method, "/items/1")[:2], (405, "GET"))
                for target in ("/items", "/items/", "/items/01", "/items/0", "/items/+1", "/items/-1",
                               "/items/1/x", "/items/1/", "/items/9223372036854775808", "/items/111111111111111111111"):
                    self.assertEqual(request("GET", target)[0], 404, target)
                for target in ("/items/%31", "/items/1?x=2", "/items/1?", "/private/9?x=2"):
                    self.assertEqual(request("GET", target)[0], 400, target)
            finally:
                process.kill()
                process.wait(timeout=3)

    def test_slug_route_wire(self):
        with subprocess.Popen(
            [WIRE_SERVER, "slug"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=dict(os.environ, FRAMEWORK_ENV="test"),
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5))
                line = process.stdout.readline().strip()
                self.assertTrue(line.startswith("LISTENING 127.0.0.1:"), line)
                port = int(line.rsplit(":", 1)[1])

                def request(method, target, cookie=None):
                    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request(method, target, headers={} if cookie is None else {"Cookie": cookie})
                        response = connection.getresponse()
                        return response.status, response.getheader("Allow"), response.read().decode()
                    finally:
                        connection.close()

                maximum = "a" * 64
                self.assertEqual(request("GET", "/stories/" + maximum),
                                 (200, None, "public /stories/" + maximum))
                self.assertEqual(request("GET", "/stories/00"), (200, None, "public /stories/00"))
                self.assertEqual(request("GET", "/a-42"), (200, None, "root /a-42"))
                self.assertEqual(request("GET", "/private/owned-one")[0], 403)
                self.assertEqual(request("GET", "/private/other", "fixture=owner")[0], 403)
                self.assertEqual(request("GET", "/private/owned-one", "fixture=owner"),
                                 (200, None, "owner/private/owned-one"))
                self.assertEqual(request("GET", "/stories/UPPER?fixed=old"), (200, None, "exact"))
                self.assertEqual(request("HEAD", "/stories/UPPER"), (200, None, ""))
                for method in ("HEAD", "POST", "PATCH"):
                    self.assertEqual(request(method, "/stories/a-b")[:2], (405, "GET"))
                for target in ("/stories/", "/stories/-a", "/stories/a-", "/stories/a--b",
                               "/stories/a_b", "/stories/a/b", "/stories/" + "z" * 65):
                    self.assertEqual(request("GET", target)[0], 404, target)
                for target in ("/stories/%61", "/stories/a?x=2", "/stories/a?", "/stories/a#b",
                               "/private/owned-one?x=2"):
                    self.assertEqual(request("GET", target)[0], 400, target)
            finally:
                process.kill()
                process.wait(timeout=3)

    def test_explicit_home_locale(self):
        env = dict(os.environ, FRAMEWORK_ENV="test")
        for locale, heading, paragraph in [
            ("es", "Framework OCaml", "Entradas tipadas, acceso explícito y Eio."),
            ("es-MX", "Framework OCaml", "Entradas tipadas, acceso explícito y Eio."),
            ("ar", "إطار عمل OCaml", "3 مبادئ: مدخلات محددة النوع، ووصول صريح، وEio."),
            ("ar-EG", "إطار عمل OCaml", "٣ مبادئ: مدخلات محددة النوع، ووصول صريح، وEio."),
            ("fr-CA", "OCaml framework", "Typed inputs, explicit access, and Eio."),
        ]:
            with self.subTest(locale=locale), subprocess.Popen(
                [SERVER, "serve", "--port", "0", "--locale", locale],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
            ) as process:
                try:
                    with selectors.DefaultSelector() as selector:
                        selector.register(process.stdout, selectors.EVENT_READ)
                        self.assertTrue(selector.select(timeout=5))
                    prefix = "LISTENING 127.0.0.1:"
                    line = process.stdout.readline().strip()
                    self.assertTrue(line.startswith(prefix))
                    connection = http.client.HTTPConnection("127.0.0.1", int(line[len(prefix):]), timeout=3)
                    try:
                        connection.request("GET", "/", headers={"Accept-Language": "en,es"})
                        reply = connection.getresponse()
                        self.assertEqual(reply.status, 200)
                        body = reply.read().decode("utf-8")
                        connection.request("GET", "/localized",
                                           headers={"Accept-Language": "es-MX, en;q=0.1"})
                        localized = connection.getresponse()
                        self.assertEqual(localized.status, 200)
                        self.assertEqual(localized.getheader("Content-Language"), "es")
                        self.assertEqual(localized.getheader("Vary"), "Accept-Language")
                        self.assertEqual(localized.read(), b"Framework OCaml")
                    finally:
                        connection.close()
                    self.assertIn(f"<header><h1>{heading}</h1></header>", body)
                    self.assertIn(f"<main><p>{paragraph}</p></main>", body)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)
        refused = subprocess.run([SERVER, "serve", "--port", "0", "--locale", "en_US"],
                                 capture_output=True, text=True, env=env, timeout=5)
        self.assertEqual((refused.returncode, refused.stdout, refused.stderr),
                         (2, "", "Invalid locale\n"))

    def test_arabic_plural_escapes_substitution(self):
        with subprocess.Popen(
            [WIRE_SERVER, "translation"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=dict(os.environ, FRAMEWORK_ENV="test"),
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5))
                line = process.stdout.readline().strip()
                self.assertTrue(line.startswith("LISTENING 127.0.0.1:"), line)
                connection = http.client.HTTPConnection("127.0.0.1", int(line.rsplit(":", 1)[1]), timeout=3)
                try:
                    connection.request("GET", "/")
                    reply = connection.getresponse()
                    self.assertEqual(reply.status, 200)
                    rendered = reply.read().decode("utf-8")
                finally:
                    connection.close()
                self.assertIn("<p>3 ملاحظات لـ &lt;script&gt;alert(1)&lt;/script&gt; &amp; {count}</p>", rendered)
                self.assertNotIn("<script>", rendered)
                for headers, expected in [
                    (["fr, de-AT;q=0.8"], ("de", "1.000 Artikel")),
                    ([], ("en", "1,000 items")),
                    (["de", "en"], ("de", "1.000 Artikel")),
                    (["en;q=0,*;q=1", "de;q=0.8"], ("de", "1.000 Artikel")),
                    (["de"] * 17, ("en", "1,000 items")),
                    (["x" * 254, "de"], ("en", "1,000 items")),
                    (["x" * 257], ("en", "1,000 items")),
                ]:
                    with self.subTest(preferences=headers), closing(http.client.HTTPConnection(
                        "127.0.0.1", int(line.rsplit(":", 1)[1]), timeout=3
                    )) as client:
                        client.putrequest("GET", "/stock")
                        for value in headers:
                            client.putheader("Accept-Language", value)
                        client.endheaders()
                        response = client.getresponse()
                        self.assertEqual(response.status, 200)
                        self.assertEqual(response.getheader("Vary").lower(), "accept-language")
                        self.assertIn("no-store", response.getheader("Cache-Control"))
                        self.assertEqual((response.getheader("Content-Language"), response.read().decode()), expected)
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

    def test_nested_route_group_wire(self):
        with subprocess.Popen(
            [WIRE_SERVER, "grouped"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=dict(os.environ, FRAMEWORK_ENV="test"),
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5))
                line = process.stdout.readline().strip()
                self.assertTrue(line.startswith("LISTENING 127.0.0.1:"), line)
                port = int(line.rsplit(":", 1)[1])

                def request(method, path, headers=None, body=None):
                    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request(method, path, body=body, headers=headers or {})
                        response = connection.getresponse()
                        status = response.status
                        header = response.getheader("Allow") or response.getheader("Location")
                        return status, header, response.read().decode()
                    finally:
                        connection.close()

                root = "/work/reports"
                self.assertEqual(request("GET", root), (200, None, "reports"))
                self.assertEqual(request("GET", root + "/items/7"), (200, None, root + "/items/7"))
                self.assertEqual(request("GET", root + "/page?page=2&per_page=4"), (200, None, "2/4"))
                self.assertEqual(request("GET", root + "/page?page=0")[0], 422)
                for path in ("/reports", "/items/7", root + "/", root + "/items/07"):
                    self.assertEqual(request("GET", path)[0], 404)
                self.assertEqual(request("HEAD", root + "/items/7")[:2], (405, "GET"))
                self.assertEqual(request("GET", root + "/change")[:2], (405, "POST"))
                self.assertEqual(request("GET", root + "/items/%37")[0], 400)
                self.assertEqual(request("GET", root + "/private")[0], 403)
                self.assertEqual(request("GET", root + "/private", {"Cookie": "fixture=member"}),
                                 (200, None, "private report"))
                headers = {"Content-Type": "application/x-www-form-urlencoded",
                           "Cookie": "fixture=member", "Origin": f"http://127.0.0.1:{port}"}
                approved = "_token=fixture-confirmed"
                self.assertEqual(request("POST", root + "/change", headers, "_token=wrong")[0], 403)
                self.assertEqual(request("POST", root + "/change", {**headers, "Cookie": "fixture=other"}, approved)[0], 403)
                self.assertEqual(request("POST", root + "/change", {**headers, "Origin": "http://example.test"}, approved)[0], 403)
                self.assertEqual(request("POST", root + "/change", headers, approved),
                                 (303, root + "/private", ""))
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)

    def test_loopback_boundaries(self):
        with subprocess.Popen(
            [SERVER, "serve", "--port", "0", "--request-timeout", "0.3",
             "--max-body-bytes", "1024", "--max-header-bytes", "1024"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(os.environ, FRAMEWORK_ENV="test"),
        ) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5), "server did not start within 5 seconds")
                line = process.stdout.readline()
                self.assertTrue(line.startswith("LISTENING 127.0.0.1:"), f"server did not start: {line}")
                port = int(line.strip().rsplit(":", 1)[1])

                def request(method, target, body=None, headers=None):
                    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
                    try:
                        connection.request(method, target, body=body, headers=headers or {})
                        response = connection.getresponse()
                        return response.status, dict(response.getheaders()), response.read().decode()
                    finally:
                        connection.close()

                with self.subTest("HTML and defensive headers"):
                    status, headers, body = request("GET", "/")
                    self.assertEqual(status, 200)
                    self.assertIn("<header><h1>OCaml framework</h1></header>", body)
                    self.assertIn("<main><p>Typed inputs, explicit access, and Eio.</p></main>", body)
                    self.assertIn("default-src 'none'", headers["content-security-policy"])
                    self.assertEqual(headers["x-content-type-options"], "nosniff")

                with self.subTest("protected route denied"):
                    self.assertEqual(request("GET", "/private")[0], 403)

                with self.subTest("unknown route and method"):
                    self.assertEqual(request("GET", "/missing")[0], 404)
                    self.assertEqual(request("POST", "/health")[0], 405)

                form_headers = {"Content-Type": "application/x-www-form-urlencoded"}
                for cookies in [{}, {"Cookie": "session=fixture"}]:
                    with self.subTest(removed_form=cookies):
                        self.assertEqual(request("POST", "/preview", "name=Ada",
                                                 {**form_headers, **cookies})[0], 404)
                with self.subTest("actual bound authority"):
                    self.assertEqual(request("GET", "/health", headers={"Host": "localhost"})[0], 400)
                with self.subTest("public input isolation"):
                    status, headers, body = request("GET", "/health?query_canary", "body_canary",
                        {"Authorization": "header_canary", "Cookie": "cookie_canary"})
                    self.assertEqual((status, body), (200, "ok"))
                    self.assertNotIn("canary", str(headers))
                with self.subTest("body bound"):
                    self.assertEqual(request("POST", "/preview", "name=" + "x" * 1024, form_headers)[0], 413)

                def raw(payload):
                    with socket.create_connection(("127.0.0.1", port), timeout=3) as connection:
                        connection.sendall(payload.replace(b"Host: localhost", f"Host: 127.0.0.1:{port}".encode()))
                        return receive_all(connection)

                for host in [b"", b"Host: other\r\n", b"Host: 127.0.0.1\r\n",
                             b"Host: other\r\nX-Forwarded-Host: localhost\r\n"]:
                    payload = b"GET /health HTTP/1.1\r\n" + host + b"\r\n"
                    self.assertIn(b" 400 ", raw(payload))
                for header, code in [(b"Malformed", 400), (b"Expect: 100-continue", 417), (b"Content-Length: 1025", 413),
                                     (b"Content-Length: bad", 400), (b"X: " + b"a" * 1024, 431)]:
                    wire = raw(b"HEAD / HTTP/1.1\r\nHost: localhost\r\n" + header + b"\r\n\r\n")
                    head, body = wire.split(b"\r\n\r\n", 1)
                    self.assertIn(f" {code} ".encode(), head)
                    self.assertEqual(body, b"")
                    self.assertNotIn(b"content-length:", head.lower())
                self.assertIn(b" 505 ", raw(b"GET / HTTP/1.0\r\nHost: localhost\r\n\r\n"))
                with self.subTest("aggregate header bound"):
                    payload = b"GET / HTTP/1.1\r\nHost: localhost\r\n" + b"X-Pad: 12345678901234567890\r\n" * 45 + b"\r\n"
                    self.assertIn(b" 431 ", raw(payload))

                with self.subTest("slow incomplete headers"):
                    self.assertIn(b" 408 ", raw(b"GET / HTTP/1.1\r\nHost:"))

                with self.subTest("ambiguous body framing"):
                    payload = b"POST /preview HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
                    self.assertIn(b" 400 ", raw(payload))

                with self.subTest("chunked body is bounded"):
                    data = b"x" * 1200
                    payload = b"POST /preview HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n4b0\r\n" + data + b"\r\n0\r\n\r\n"
                    self.assertIn(b" 413 ", raw(payload))

                chunked_headers = b"POST /preview HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n"
                with self.subTest("chunk metadata is bounded independently"):
                    self.assertIn(b" 400 ", raw(chunked_headers + b"0" * 200 + b"8\r\nname=Ada\r\n0\r\n\r\n"))

                for framing in [b"8\r\nname=Ada\r\nnot-hex\r\n", b"8\r\nname=AdaWRONG\r\n0\r\n\r\n"]:
                    with self.subTest(invalid_chunk_framing=framing):
                        self.assertIn(b" 400 ", raw(chunked_headers + framing))

                with self.subTest("slow incomplete body"):
                    self.assertIn(b" 408 ", raw(b"POST /preview HTTP/1.1\r\nHost: localhost\r\nContent-Length: 8\r\n\r\nname="))

                authority = f"Host: 127.0.0.1:{port}\r\n".encode()
                for count, status in [(1, b"200"), (2, b"400")]:
                    with self.subTest(canonical_host_fields=count):
                        wire = raw(b"GET /health HTTP/1.1\r\n" + authority * count + b"\r\n")
                        self.assertEqual(wire.split(b"\r\n", 1)[0].split(b" ")[1], status)
                        if count == 1:
                            self.assertEqual(wire.split(b"\r\n\r\n", 1)[1], b"ok")
                with self.subTest("duplicate Content-Length"):
                    self.assertIn(b" 400 ", raw(b"GET / HTTP/1.1\r\nHost: localhost\r\n"
                                                 b"Content-Length: 0\r\nContent-Length: 0\r\n\r\n"))

                for field in [b"X-Empty:", b"X-Spaces: \t "]:
                    with self.subTest(empty_optional_header=field):
                        self.assertIn(b" 200 ", raw(b"GET /health HTTP/1.1\r\nHost: localhost\r\n" + field + b"\r\n\r\n"))

                for field in [b"Host : localhost", b"Bad Name: x", b"X: a\x00b", b"X: a\x7fb"]:
                    with self.subTest(invalid_header_syntax=field):
                        self.assertIn(b" 400 ", raw(b"GET /health HTTP/1.1\r\nHost: localhost\r\n" + field + b"\r\n\r\n"))

                with self.subTest("HEAD has no response body"):
                    headers, body = raw(b"HEAD / HTTP/1.1\r\nHost: localhost\r\n\r\n").split(b"\r\n\r\n", 1)
                    self.assertIn(b" 405 ", headers)
                    self.assertEqual(body, b"")

                with self.subTest("server survives invalid clients"):
                    self.assertEqual(request("GET", "/health")[0], 200)
            finally:
                if process.poll() is None:
                    process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)

                self.assertNotIn("canary", process.stdout.read() + process.stderr.read())

    def test_matched_browser_delivery(self):
        for scenario, expected_status, expected_body in [
            ("browser-missing", b"404", b"Not found"),
            ("browser-unavailable", b"503", b"Service unavailable"),
            ("browser-issued", b"303", b""),
        ]:
            with self.subTest(scenario=scenario), subprocess.Popen(
                [WIRE_SERVER, scenario], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env=dict(os.environ, FRAMEWORK_ENV="test"),
            ) as process:
                try:
                    with selectors.DefaultSelector() as selector:
                        selector.register(process.stdout, selectors.EVENT_READ)
                        self.assertTrue(selector.select(timeout=5), "wire fixture did not start")
                    port = int(process.stdout.readline().strip().rsplit(":", 1)[1])
                    cases = [
                        ("GET", "/?", b"", b"400", b"Invalid request target"),
                        ("GET", "/?q=1", b"", b"400", b"Invalid request target"),
                        ("HEAD", "/", b"", b"405", b""),
                        ("HEAD", "/", b"Malformed\r\n", b"400", b""),
                        ("POST", "/", b"", b"405", b"Method not allowed"),
                        ("POST", "/absent", b"", b"404", b"Not found"),
                        ("HEAD", "/representation", b"", b"200", b""),
                        ("GET", "/representation?q=1", b"", b"200", b"healthy"),
                        ("GET", "/", b"", expected_status, expected_body),
                    ]
                    for method, path, extra, status, expected in cases:
                        with socket.create_connection(("127.0.0.1", port), timeout=3) as conn:
                            request = f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n".encode()
                            conn.sendall(request + extra + b"\r\n")
                            response = receive_all(conn)
                        head, body = response.split(b"\r\n\r\n")
                        self.assertEqual(head.split(b" ", 2)[1], status, (method, path))
                        self.assertIn(b"referrer-policy: no-referrer", head.split(b"\r\n"))
                        if status == b"405":
                            self.assertIn(b"allow: GET", head.split(b"\r\n"))
                        if method == "HEAD":
                            self.assertNotIn(b"content-length:", head.lower())
                        self.assertEqual(body, expected)
                        cookies = [line for line in head.split(b"\r\n") if line.startswith(b"set-cookie:")]
                        if status == b"303":
                            attrs = b"; HttpOnly; Path=/; SameSite=Lax"
                            self.assertEqual(cookies, [
                                b"set-cookie: fw-dev-session=" + b"B" * 42 + b"A" + attrs,
                                b"set-cookie: fw-dev-csrf=" + b"A" * 43 + attrs])
                            self.assertIn(b"location: /fixture/detail", head.split(b"\r\n"))
                        else:
                            self.assertEqual(cookies, [])
                        self.assertNotIn(b"canary", response)
                        self.assertEqual(response.count(b"HTTP/1.1 "), 1)
                finally:
                    process.terminate()
                    process.wait(timeout=5)
                events = ["frame", "prepare", "charge", "handler", "operation", "close"]
                if scenario == "browser-issued":
                    events.append("render")
                self.assertEqual(process.stderr.read().splitlines(), events)

    def test_handler_failures_reach_their_boundary(self):
        for scenario, cause in [("ordinary", None), ("out-of-memory", "Out_of_memory"),
                                ("stack-overflow", "Stack_overflow"), ("nested", "Out_of_memory")]:
            with self.subTest(scenario=scenario), subprocess.Popen(
                    [WIRE_SERVER, scenario], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    text=True, env=dict(os.environ, FRAMEWORK_ENV="test")) as process:
                try:
                    with selectors.DefaultSelector() as selector:
                        selector.register(process.stdout, selectors.EVENT_READ)
                        self.assertTrue(selector.select(timeout=5), "wire fixture did not start")
                    port = int(process.stdout.readline().strip().rsplit(":", 1)[1])
                    with socket.create_connection(("127.0.0.1", port), timeout=3) as connection:
                        connection.sendall(f"GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
                        wire = receive_all(connection)
                    if cause is None:
                        headers, body = wire.split(b"\r\n\r\n", 1)
                        self.assertIn(b" 500 ", headers)
                        self.assertEqual(body, b"Internal server error")
                        self.assertIsNone(process.poll())
                    else:
                        self.assertEqual(wire, b"")
                        stdout, stderr = process.communicate(timeout=3)
                        self.assertEqual(process.returncode, 0, stderr)
                        self.assertEqual(stdout.strip(), f"supervisor received {cause}")
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)

    def test_bodyless_wire_responses(self):
        with subprocess.Popen([WIRE_SERVER], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True, env=dict(os.environ, FRAMEWORK_ENV="test")) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(timeout=5), "wire fixture did not start")
                port = int(process.stdout.readline().strip().rsplit(":", 1)[1])
                def connect():
                    return socket.create_connection(("127.0.0.1", port), timeout=4)

                def head(path):
                    return f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n".encode()

                def fetch(path, rest=b"\r\n"):
                    with connect() as conn:
                        conn.sendall(head(path) + rest)
                        return receive_all(conn)

                with connect() as conn:
                    peer = conn.getsockname()
                    conn.sendall(head("/peer") + b"Forwarded: for=192.0.2.1\r\nX-Forwarded-For: false\r\n\r\n")
                    self.assertEqual(receive_all(conn).split(b"\r\n\r\n", 1)[1], f"{peer[0]}:{peer[1]}".encode())
                form_type = b"Content-Type: application/x-www-form-urlencoded\r\n"
                for size in [8, 4096, 4097]:
                    with self.subTest(fixed_body_size=size):
                        data = b"name=" + b"x" * (size - 5)
                        with connect() as conn:
                            conn.sendall(head("/form") + form_type + f"Content-Length: {size}\r\n\r\n".encode())
                            conn.sendall(data[:5])
                            conn.sendall(data[5:])
                            self.assertEqual(receive_all(conn).split(b"\r\n\r\n", 1)[1], data[5:])
                status, body = fetch("/representation", b"Content-Length: 0\r\n\r\n").split(b"\r\n\r\n", 1)
                self.assertIn(b" 200 ", status)
                self.assertEqual(body, b"representation")
                with connect() as conn:
                    conn.sendall(head("/form") + form_type + b"Content-Length: 8\r\n\r\nname=")
                    conn.shutdown(socket.SHUT_WR)
                    status, body = receive_all(conn).split(b"\r\n\r\n", 1)
                    self.assertIn(b" 400 ", status)
                    self.assertEqual(body, b"Incomplete HTTP request")
                for chunks in [b"8\r\nname=Ada\r\n", b"5\r\nname=\r\n3\r\nAda\r\n"]:
                    wire = fetch("/form", b"Content-Type: application/x-www-form-urlencoded\r\n"
                                          b"Transfer-Encoding: chunked\r\n\r\n" + chunks + b"0\r\n\r\n")
                    self.assertEqual(wire.split(b"\r\n\r\n", 1)[1], b"Ada")
                self.assertIn(b" 200 ", fetch("/slow"))
                with connect() as conn:
                    conn.sendall(head("/slow"))
                    time.sleep(0.4)
                    conn.sendall(b"\r\n")
                    self.assertIn(b" 408 ", receive_all(conn))
                with connect() as first:
                    first.sendall(head("/hold") + b"\r\n")
                    live_foreign = fetch("/reuse")
                    self.assertIn(b" 500 ", live_foreign)
                    self.assertNotIn(b"owner response", live_foreign)
                    # The owner must still be held when the foreign exchange has closed.
                    self.assertEqual(select.select([first], [], [], 0)[0], [])
                    released = fetch("/release")
                    self.assertIn(b" 200 ", released)
                    owner = receive_all(first)
                    self.assertIn(b" 200 ", owner)
                    self.assertTrue(owner.endswith(b"owner response"))
                stale = fetch("/reuse")
                self.assertIn(b" 500 ", stale)
                self.assertNotIn(b"owner response", stale)
                # Hold the receiver until the request expires while the writer is blocked.
                with socket.socket() as conn:
                    conn.settimeout(4)
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
                    conn.connect(("127.0.0.1", port))
                    conn.sendall(head("/large") + b"\r\n")
                    first = receive_status_prefix(conn)
                    self.assertEqual(first.split(b"\r\n", 1)[0].split(b" ")[:2], [b"HTTP/1.1", b"200"])
                    time.sleep(1)
                    partial = first + receive_all(conn)
                    self.assertEqual(partial.count(b"HTTP/1.1 "), 1)
                    self.assertLess(len(partial.split(b"\r\n\r\n", 1)[1]), 12 * 1024 * 1024)
                self.assertIn(b" 200 ", fetch("/representation"))
                for method, path, status in [("GET", "/204", 204), ("GET", "/205", 205),
                                             ("GET", "/304", 304), ("HEAD", "/representation", 200)]:
                    with self.subTest(method=method, status=status):
                        with socket.create_connection(("127.0.0.1", port), timeout=3) as connection:
                            connection.sendall(f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
                            headers, body = receive_all(connection).split(b"\r\n\r\n", 1)
                        self.assertIn(f" {status} ".encode(), headers)
                        self.assertEqual(body, b"")
                        self.assertNotIn(b"transfer-encoding:", headers.lower())
                        if status == 205:
                            self.assertIn(b"content-length: 0", headers.lower())
                        else:
                            self.assertNotIn(b"content-length:", headers.lower())
            finally:
                if process.poll() is None:
                    process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
