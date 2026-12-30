"""Follow the authenticated continuation links emitted by an owned PostgreSQL-backed loopback server."""
from contextlib import contextmanager
from html.parser import HTMLParser
import argparse
import base64
import secrets
import tempfile
import http.client
import os
from pathlib import Path
import selectors
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('server', type=Path)
parser.add_argument('--legacy-server', type=Path, help='previous release executable used to issue and consume forward links')
parser.add_argument('--legacy-jsonb-server', type=Path,
                    help='same JSONB fixture linked before the has_key operator change')
args = parser.parse_args()


class Reports(HTMLParser):
    def __init__(self):
        super().__init__()
        self.rows = []
        self.links = {}
        self.in_row = False
        self.href = None

    def handle_starttag(self, tag, attrs):
        if tag == "li":
            self.in_row = True
        if tag == "a":
            self.href = dict(attrs)["href"]

    def handle_endtag(self, tag):
        if tag == "li":
            self.in_row = False
        if tag == "a":
            self.href = None

    def handle_data(self, data):
        if self.in_row:
            self.rows.append(data)
        if self.href is not None:
            self.links[data] = self.href


def fetch(port, path, status=200):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", path)
        response = conn.getresponse()
        assert response.status == status, (status, response.status)
        return response.read().decode("utf-8")
    finally:
        conn.close()


def page(port, path):
    report = Reports()
    report.feed(fetch(port, path))
    report.close()
    return report


@contextmanager
def serving(mode, keydir, *, executable=None, **settings):
    with subprocess.Popen([(executable or args.server).resolve(), mode, keydir],
                          env=dict(os.environ, FRAMEWORK_ENV="test", **settings),
                          stdout=subprocess.PIPE, text=True) as server:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(server.stdout, selectors.EVENT_READ)
                assert ready.select(timeout=10), "fixture startup timed out"
            prefix = "LISTENING 127.0.0.1:"
            line = server.stdout.readline().strip()
            assert line.startswith(prefix), "fixture exited before listening"
            yield int(line.removeprefix(prefix))
        finally:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait(timeout=5)


socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")


def sql(query):
    return subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-Xqw", "-v", "ON_ERROR_STOP=1",
                           "-h", str(socket), "-d", "framework_test", "-U", "framework_admin",
                           "-c", query], check=True, timeout=15)


def qualify_navigation(keydir, legacy_port, forward):
    with serving("nav-primary", keydir) as port:
        first = page(port, "/reports")
        assert first.rows == ["First", "Second"] and set(first.links) == {"Next"}
        assert page(legacy_port, first.links["Next"]).rows == ["Third", "Fourth"]
        middle = page(port, forward)
        assert middle.rows == ["Third", "Fourth"] and set(middle.links) == {"Previous", "Next"}
        previous = middle.links["Previous"]
        last = page(port, middle.links["Next"])
        assert last.rows == ["Fifth"] and set(last.links) == {"Previous"}
        middle_again = page(port, last.links["Previous"])
        assert middle_again.rows == middle.rows and set(middle_again.links) == {"Previous", "Next"}
        assert page(port, middle_again.links["Next"]).rows == ["Fifth"]
        first_again = page(port, middle_again.links["Previous"])
        assert first_again.rows == first.rows and set(first_again.links) == {"Next"}
        assert page(port, first_again.links["Next"]).rows == middle.rows
        assert fetch(legacy_port, previous, 422) == "Invalid cursor"
        assert fetch(port, previous + "&direction=next", 422) == "Invalid input"
        path, token = previous.split("?cursor=")
        assert path == "/reports" and 2 <= len(token) <= 1536
        altered = bytearray(base64.urlsafe_b64decode(token + "=" * (-len(token) % 4)))
        altered[-1] ^= 1
        invalid = base64.urlsafe_b64encode(altered).rstrip(b"=").decode()
        assert fetch(port, path + "?cursor=" + invalid, 422) == "Invalid cursor"

    sql("DELETE FROM wire_reports WHERE id=3")
    with serving("nav-rotation", keydir) as port:
        first = page(port, previous)
        assert first.rows == ["First", "Second"] and set(first.links) == {"Next"}
    sql("INSERT INTO wire_reports VALUES (3,2,'Third',true)")
    for mode in ("nav-filter", "nav-dataset", "nav-version", "nav-size", "nav-expired", "nav-path", "nav-retired"):
        with serving(mode, keydir) as port:
            target = previous.replace("/reports?", "/archive?") if mode == "nav-path" else previous
            assert fetch(port, target, 422) == "Invalid cursor", mode
    with serving("nav-descending", keydir) as port:
        assert fetch(port, previous, 422) == "Invalid cursor"
        first = page(port, "/reports")
        assert first.rows == ["Fifth", "Fourth"] and set(first.links) == {"Next"}
        middle = page(port, first.links["Next"])
        assert middle.rows == ["Third", "Second"] and set(middle.links) == {"Previous", "Next"}
        last = page(port, middle.links["Next"])
        assert last.rows == ["First"] and set(last.links) == {"Previous"}
        assert page(port, last.links["Previous"]).rows == middle.rows
        assert page(port, middle.links["Previous"]).rows == first.rows
    return previous


def qualify_jsonb(keydir):
    with serving("nav-jsonb", keydir, executable=args.legacy_jsonb_server) as older:
        first = page(older, "/reports")
        assert first.rows == ["First", "Second"]
        forward = first.links["Next"]
        middle = page(older, forward)
        assert middle.rows == ["Third", "Fourth"]
        backward = middle.links["Previous"]
        with serving("nav-jsonb", keydir) as newer:
            assert page(newer, forward).rows == middle.rows
            assert page(newer, backward).rows == first.rows
            issued_forward = page(newer, "/reports").links["Next"]
            issued_backward = page(newer, forward).links["Previous"]
            assert page(older, issued_forward).rows == middle.rows
            assert page(older, issued_backward).rows == first.rows
        for mode in ("nav-jsonb-filter", "nav-jsonb-column", "nav-jsonb-path", "nav-primary"):
            with serving(mode, keydir) as port:
                for link in (forward, backward):
                    target = link.replace("/reports?", "/archive?") if mode == "nav-jsonb-path" else link
                    assert fetch(port, target, 422) == "Invalid cursor", mode
        return forward, backward


sql("""CREATE TABLE wire_reports(id bigint PRIMARY KEY, rank bigint NOT NULL, title text NOT NULL,
                                 published boolean NOT NULL);
       GRANT SELECT ON wire_reports TO framework_app;
       INSERT INTO wire_reports VALUES (5,3,'Fifth',true),(4,2,'Fourth',true),(1,1,'First',true),
           (6,1,'Private',false),(3,2,'Third',true),(2,1,'Second',true)""")
with tempfile.TemporaryDirectory() as keydir:
    for name in ("old", "new"):
        p = Path(keydir)/name
        p.write_bytes(secrets.token_bytes(32))
        p.chmod(0o600)
    with serving("primary", keydir, executable=args.legacy_server) as port:
        first = page(port, "/reports")
        assert first.rows == ["First", "Second"] and set(first.links) == {"Next"}
        link = first.links["Next"]
        path, token = link.split("?cursor=")
        assert path == "/reports" and 2 <= len(token) <= 1536
        decoded = base64.urlsafe_b64decode(token + "=" * (-len(token) % 4))
        assert b"wire_reports" not in decoded and b"Second" not in decoded
        altered = bytearray(decoded)
        altered[-1] ^= 1
        tampered = base64.urlsafe_b64encode(altered).rstrip(b"=").decode()
        assert fetch(port, path + "?cursor=" + tampered, 422) == "Invalid cursor"
        for query in ["cursor=", "cursor=AB", "cursor=AA=", "cursor=%41Q", "cursor=AQ&cursor=AQ",
                      "cursor=" + "A" * 1537, "order=desc", ""]:
            assert fetch(port, path + "?" + query, 422) == "Invalid input"
        previous = qualify_navigation(keydir, port, link)
    sql("""ALTER TABLE wire_reports ADD COLUMN metadata jsonb NOT NULL DEFAULT '{}',
           ADD COLUMN alternative jsonb NOT NULL DEFAULT '{}';
           UPDATE wire_reports SET metadata='{"visible":true}', alternative='{"visible":true}'
           WHERE published;
           CREATE INDEX wire_metadata_gin ON wire_reports USING gin (metadata)""")
    jsonb_forward, jsonb_backward = qualify_jsonb(keydir)
    sql("DELETE FROM wire_reports WHERE id=2; INSERT INTO wire_reports VALUES (0,1,'Inserted before',true)")
    with serving("rotation", keydir) as port:
        second = page(port, link)
        assert second.rows == ["Third", "Fourth"] and set(second.links) == {"Next"}
        rotated = second.links["Next"]
    with serving("retired", keydir) as port:
        assert fetch(port, link, 422) == "Invalid cursor"
        last = page(port, rotated)
        assert last.rows == ["Fifth"] and last.links == {}
    for mode in ("expired", "early", "dataset", "version", "descending", "size", "filter", "path"):
        with serving(mode, keydir) as port:
            target = link.replace("/reports?", "/archive?") if mode == "path" else link
            assert fetch(port, target, 422) == "Invalid cursor", mode
    # Missing table prevents a first page, but a foreign database context must
    # reject the token before submitting its SELECT.
    sql("CREATE DATABASE cursor_other")
    uri = os.environ["FRAMEWORK_TEST_APP_URI"].replace("framework_test", "cursor_other")
    assert uri != os.environ["FRAMEWORK_TEST_APP_URI"]
    with serving("nav-primary", keydir, FRAMEWORK_TEST_APP_URI=uri) as port:
        assert fetch(port, link, 422) == "Invalid cursor"
        assert fetch(port, previous, 422) == "Invalid cursor"
        assert fetch(port, "/reports", 503) == "Page unavailable"
    with serving("nav-jsonb", keydir, FRAMEWORK_TEST_APP_URI=uri) as port:
        assert fetch(port, jsonb_forward, 422) == "Invalid cursor"
        assert fetch(port, jsonb_backward, 422) == "Invalid cursor"
print("Followed authenticated Previous and Next links across independent processes, rotation, tied rows and row changes.")
if args.legacy_jsonb_server:
    print("Followed previous-version JSONB links in both directions with layout, filter, route and database mismatch controls.")
