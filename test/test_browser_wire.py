"""Inspect the complete responses from the disposable loopback fixture."""
import base64
from html.parser import HTMLParser
import json
import os
import re
import selectors
import socket
import subprocess
import sys
import time

PROJECTION = 'fixture-projection<&"'
PROJECTION_MARKER = b"fixture-projection"
ATTRIBUTES = b"; HttpOnly; Path=/; SameSite=Lax"
WIRE_LIMIT = 262144
IO_TIMEOUT = 4
STATUS_LINE = re.compile(rb"HTTP/1\.1 ([2-5][0-9]{2}) [\t\x20-\x7e\x80-\xff]*")
HEADER_FIELD = re.compile(rb"([!#$%&'*+\-.^`|~0-9A-Za-z]+):([\t\x20-\x7e\x80-\xff]*)")
LISTENING_LINE = re.compile(rb"LISTENING 127\.0\.0\.1:([1-9][0-9]{0,4})\n")
PUBLIC_HEADERS = (
    b"connection: close\r\n"
    b"content-security-policy: default-src 'none'; base-uri 'none'; frame-ancestors 'none'; "
    b"form-action 'self'; style-src 'self'\r\n"
    b"x-content-type-options: nosniff\r\n"
    b"x-frame-options: DENY\r\n"
    b"referrer-policy: no-referrer\r\n"
    b"cache-control: no-store\r\n"
    b"content-type: text/plain; charset=utf-8\r\n"
)


def require(ok, message):
    if not ok:
        raise AssertionError(message)


def fixed_reply(status, body=b"", extra=b""):
    return (b"HTTP/1.1 " + status + b"\r\n" + PUBLIC_HEADERS
            + b"content-length: " + str(len(body)).encode() + b"\r\n" + extra + b"\r\n" + body)


# Independent wire expectations for the fixture's known public outcomes.
LOCATION = b"location: /detail\r\n"
CLEAR_COOKIES = (
    b"set-cookie: fw-dev-session=; HttpOnly; Path=/; SameSite=Lax; Max-Age=0\r\n"
    b"set-cookie: fw-dev-csrf=; HttpOnly; Path=/; SameSite=Lax; Max-Age=0\r\n"
)
FIXED_PUBLIC = {
    ("GET", "/clear"): fixed_reply(b"303 See Other", extra=LOCATION + CLEAR_COOKIES),
    ("GET", "/redirect"): fixed_reply(b"303 See Other", extra=LOCATION),
    ("GET", "/plain"): fixed_reply(b"200 OK", b"public selector"),
    ("GET", "/rollback"): fixed_reply(b"409 Conflict", b"Conflict"),
    ("GET", "/unknown"): fixed_reply(b"503 Service Unavailable", b"Service unavailable"),
    ("GET", "/issue?"): fixed_reply(b"400 Bad Request", b"Invalid request target"),
    ("POST", "/issue"): fixed_reply(b"405 Method Not Allowed", b"Method not allowed", b"allow: GET\r\n"),
    ("POST", "/login"): fixed_reply(b"404 Not Found", b"Not found"),
}


def receive_to_eof(connection):
    deadline = time.monotonic() + IO_TIMEOUT
    wire = bytearray()
    while True:
        remaining = deadline - time.monotonic()
        require(remaining > 0, "fixture response timed out")
        connection.settimeout(remaining)
        chunk = connection.recv(min(8192, WIRE_LIMIT - len(wire) + 1))
        if not chunk:
            return bytes(wire)
        require(len(wire) + len(chunk) <= WIRE_LIMIT, "fixture response exceeds wire limit")
        wire.extend(chunk)


def parse_response(wire):
    head, separator, body = wire.partition(b"\r\n\r\n")
    require(separator, "missing end of response head")
    status_line, *fields = head.split(b"\r\n")
    status = STATUS_LINE.fullmatch(status_line)
    require(status is not None, "invalid response status line")
    headers = []
    for field in fields:
        match = HEADER_FIELD.fullmatch(field)
        require(match is not None, "invalid response header field")
        name, value = match.groups()
        headers.append((name.lower(), value.strip(b" \t")))
    require(not any(name == b"transfer-encoding" for name, _ in headers),
            "unexpected response transfer encoding")
    lengths = [value for name, value in headers if name == b"content-length"]
    require(lengths == [str(len(body)).encode()], "incorrect complete response length")
    return int(status[1]), headers, body


def capture_response(port, method, path):
    with socket.create_connection(("127.0.0.1", port), timeout=IO_TIMEOUT) as connection:
        request = (f"{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                   "Connection: close\r\n\r\n")
        connection.sendall(request.encode("ascii"))
        return receive_to_eof(connection)


def canonical_token(value):
    return (re.fullmatch(rb"[A-Za-z0-9_-]{43}", value) is not None
            and base64.urlsafe_b64encode(base64.urlsafe_b64decode(value + b"="))[:-1] == value)


def check_absent(wire, values, message):
    require(not any(value in wire for value in values), message)


def check_fixed_reply(method, path, wire):
    key = method, path
    if key in FIXED_PUBLIC:
        require(wire == FIXED_PUBLIC[key], "unexpected complete public reply for " + path)


def read_listener_start(stdout):
    deadline = time.monotonic() + IO_TIMEOUT
    start = b""
    with selectors.DefaultSelector() as selector:
        selector.register(stdout, selectors.EVENT_READ)
        while b"\n" not in start:
            require(len(start) < 64, "fixture listening line too long")
            remaining = deadline - time.monotonic()
            require(remaining > 0 and selector.select(remaining), "fixture did not listen")
            chunk = os.read(stdout.fileno(), 64 - len(start))
            require(chunk, "fixture closed stdout before listening")
            start += chunk
    return start


def check_listener_output(stdout, stderr):
    match = LISTENING_LINE.fullmatch(stdout)
    require(match is not None and not stderr, "unexpected fixture listener diagnostics")
    port = int(match[1])
    require(port <= 65535, "invalid fixture listener port")
    return port


def response_controls():
    def rejects(call, message):
        try:
            call()
        except AssertionError as error:
            require(error.args == (message,), "oracle rejected for the wrong reason")
        else:
            raise AssertionError("oracle accepted: " + message)

    def through_socket(data):
        sender, receiver = socket.socketpair()
        with sender, receiver:
            sender.settimeout(IO_TIMEOUT)
            sender.sendall(data)
            sender.shutdown(socket.SHUT_WR)
            return receive_to_eof(receiver)

    plain = fixed_reply(b"200 OK", b"public selector")
    reference = through_socket(plain)
    require(reference == plain and parse_response(reference)[2] == b"public selector",
            "lawful response capture")
    check_fixed_reply("GET", "/plain", reference)

    inert = b"inert-known-value"
    reason = through_socket(plain.replace(b"200 OK", b"200 OK " + inert, 1))
    suffix = through_socket(plain + inert)
    require(parse_response(reason)[2] == b"public selector", "lawful reason framing")
    for wire in (reason, suffix):
        rejects(lambda: check_absent(wire, [inert], "known value in complete response"),
                "known value in complete response")
    rejects(lambda: parse_response(suffix), "incorrect complete response length")
    rejects(lambda: parse_response(plain[:-1]), "incorrect complete response length")
    extra_length = plain.replace(b"content-length:", b"content-length: 15\r\ncontent-length:", 1)
    rejects(lambda: parse_response(extra_length), "incorrect complete response length")
    extra_status = plain.replace(b"connection: close", b"HTTP/1.1 200 OK", 1)
    rejects(lambda: parse_response(extra_status), "invalid response header field")

    extra_text = fixed_reply(b"200 OK", b"public selector inert-unissued-text")
    require(parse_response(extra_text)[0] == 200, "lawful framing with extra public text")
    rejects(lambda: check_fixed_reply("GET", "/plain", extra_text),
            "unexpected complete public reply for /plain")
    listening = b"LISTENING 127.0.0.1:1\n"
    check_listener_output(listening, b"")
    for stdout, stderr in [(listening + b"inert-unissued-text", b""),
                           (listening, b"inert-unissued-text"),
                           (listening.replace(b"\n", b"\r\n"), b"")]:
        rejects(lambda: check_listener_output(stdout, stderr),
                "unexpected fixture listener diagnostics")
    print("Verified inert complete-response, fixed-public and listener-output controls.")


class Contexts(HTMLParser):
    def __init__(self, body):
        super().__init__()
        self.tags = []
        self.text = []
        self.context = None
        self.feed(body)
        self.close()

    def handle_starttag(self, tag, attrs):
        self.context = tag
        self.tags.append((tag, attrs))

    def handle_endtag(self, tag):
        self.context = None

    def handle_data(self, data):
        self.text.append((self.context, data))


def run(server, cli):
    credentials = []
    captures = []
    with subprocess.Popen([server], stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
                          env=dict(os.environ, FRAMEWORK_ENV="test")) as process:
        try:
            start = read_listener_start(process.stdout)
            port = check_listener_output(start.partition(b"\n")[0] + b"\n", b"")

            def get(path, expected, *, method="GET", issued=False, form=False, edit=False,
                    clear=False, redirect=False, read=False):
                wire = capture_response(port, method, path)
                status, headers, body = parse_response(wire)
                require(status == expected, "unexpected status for " + path)
                check_fixed_reply(method, path, wire)
                cookies = [value for name, value in headers if name == b"set-cookie"]
                locations = [value for name, value in headers if name == b"location"]
                require(locations == ([b"/detail"] if redirect else []), "incorrect redirect target")
                require(not redirect or not body, "redirect body")
                require(len(cookies) == (2 if issued or clear else 0), "cookie field count")
                values = []
                for cookie, name in zip(cookies, [b"fw-dev-session", b"fw-dev-csrf"]):
                    prefix, suffix = name + b"=", ATTRIBUTES + (b"; Max-Age=0" if clear else b"")
                    require(cookie.startswith(prefix) and cookie.endswith(suffix), "cookie grammar")
                    value = cookie[len(prefix):-len(suffix)]
                    if clear:
                        require(not value, "clear retained value")
                    else:
                        require(canonical_token(value), "noncanonical credential")
                        values.append(value)
                try:
                    dom = Contexts(body.decode("utf-8"))
                except UnicodeDecodeError:
                    raise AssertionError("invalid fixture body encoding") from None
                hidden = [attrs for tag, attrs in dom.tags if tag == "input" and
                          ("type", "hidden") in attrs]
                require(len(hidden) == int(form), "hidden field count")
                if form:
                    forms = [attrs for tag, attrs in dom.tags if tag == "form"]
                    require(forms == [[("method", "post"), ("action", "/edit" if edit else "/login")]],
                            "form target")
                    token_text = dict(hidden[0]).get("value", "")
                    token = token_text.encode()
                    require(hidden == [[("type", "hidden"), ("name", "_token"), ("value", token_text)]]
                            and canonical_token(token), "hidden token context")
                    require(wire.count(token) == (2 if issued else 1), "CSRF occurrence count")
                    if issued:
                        require(token == values[1], "form and cookie CSRF differ")
                    else:
                        values.append(token)
                if issued:
                    require(values[0] != values[1] and wire.count(values[0]) == 1
                            and wire.count(values[1]) == 1 + int(form), "credential contexts")
                check_absent(wire, credentials, "replayed credential")
                for prior in captures:
                    check_absent(prior, values, "credential appeared in an earlier response")
                credentials.extend(values)
                captures.append(wire)
                if read or edit:
                    context = ("p", PROJECTION) if read else ("textarea", "\n" + PROJECTION)
                    require(dom.text.count(context) == 1 and wire.count(PROJECTION_MARKER) == 1
                            and PROJECTION.encode() not in wire, "projection context")
                else:
                    require(PROJECTION_MARKER not in wire, "foreign projection")

            get("/issue", 303, issued=True, redirect=True)
            get("/issue", 303, issued=True, redirect=True)
            get("/issue-form", 200, issued=True, form=True)
            get("/clear", 303, clear=True, redirect=True)
            get("/detail", 200, read=True)
            get("/ready", 200, form=True, edit=True)
            get("/invalid", 422, form=True, edit=True)
            get("/conflict", 409, form=True, edit=True)
            get("/redirect", 303, redirect=True)
            get("/plain", 200)
            get("/rollback", 409)
            get("/unknown", 503)
            get("/issue?", 400)
            get("/issue", 405, method="POST")
            get("/login", 404, method="POST")
        finally:
            if process.poll() is None:
                process.terminate()
            stdout, stderr = process.communicate(timeout=5)
        check_listener_output(start + stdout, stderr)
    for args in [["routes", "--json"], ["migrate", "--help=plain"], ["--help=plain"]]:
        proc = subprocess.run([cli, *args], capture_output=True, timeout=5)
        require(proc.returncode == 0, "offline CLI failed")
        if args[-1] == "--json":
            require(json.loads(proc.stdout)["ok"], "discovery unsuccessful")
        for channel in (proc.stdout, proc.stderr):
            check_absent(channel, [*credentials, PROJECTION_MARKER],
                         "classified content in captured public channel")
    print("Verified 15 complete loopback responses, form contexts, listener output and discovery.")


if __name__ == "__main__":
    response_controls()
    run(*sys.argv[1:])
