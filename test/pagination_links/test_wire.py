"""Follow the numbered links emitted by an owned PostgreSQL-backed loopback server."""
from html.parser import HTMLParser
import http.client
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys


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
        assert response.status == status, (path, response.status)
        return response.read().decode("utf-8")
    finally:
        conn.close()


def page(port, path):
    report = Reports()
    report.feed(fetch(port, path))
    report.close()
    return report


def fetch_resource(port, target, *, status=200, accept="application/vnd.api+json"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request("GET", target, headers={"Accept": accept, "X-Forwarded-Host": "example.test"})
        response = conn.getresponse()
        assert response.status == status, (target, response.status)
        assert response.getheader("Vary") == "Accept"
        assert response.getheader("Set-Cookie") is None
        body = response.read()
        if status == 406:
            assert body == b"Not acceptable"
            return None
        assert response.getheader("Content-Type") == "application/vnd.api+json"
        return json.loads(body)
    finally:
        conn.close()


def json_api_pages(port):
    path = "/reports/resources"
    fields = "fields[reports]=title,author&fields[authors]=name&include=author"
    canonical = "&fields%5Bauthors%5D=name&fields%5Breports%5D=title%2Cauthor&include=author"

    def link(number, size=2):
        return f"{path}?page%5Bnumber%5D={number}&page%5Bsize%5D={size}" + canonical

    def data(document, ids, titles):
        assert [row["id"] for row in document["data"]] == ids
        assert [row["attributes"] for row in document["data"]] == [{"title": title} for title in titles]
        assert [row["relationships"]["author"]["data"]["id"] for row in document["data"]] == [
            "author-" + id for id in ids]
        assert document["included"] == [
            {"type": "authors", "id": "author-" + id, "attributes": {"name": "Author " + id}}
            for id in ids]

    first = fetch_resource(port, path + "?" + fields)
    data(first, ["1", "3"], ["First", "Second"])
    assert first["links"] == {"self": link(1), "first": link(1), "last": link(3), "next": link(2)}
    second = fetch_resource(port, first["links"]["next"])
    data(second, ["4", "5"], ["Third", "Fourth"])
    assert second["links"] == {"self": link(2), "first": link(1), "last": link(3),
                               "prev": link(1), "next": link(3)}
    assert fetch_resource(port, second["links"]["prev"]) == first
    last = fetch_resource(port, second["links"]["next"])
    data(last, ["6"], ["Fifth"])
    assert last["links"] == {"self": link(3), "first": link(1), "last": link(3), "prev": link(2)}
    empty = fetch_resource(port, path + "?page[number]=10000&page[size]=10&" + fields)
    data(empty, [], [])
    assert empty["links"] == {"self": link(10000, 10), "first": link(1, 10),
                              "last": link(1, 10), "prev": link(9999, 10)}
    invalid = fetch_resource(port, path + "?page=2", status=400)
    assert "errors" in invalid and "data" not in invalid
    for raw in ["page[size]=11", "page%5Bnumber%5D=2&page[number]=3", "page[number]=0",
                "page[number]=10001", "page[size]=02", "page[number]=%2B2",
                "page[number]=2&per_page=1", "include=author&fields[reports]=title",
                "fields[reports]=public", "fields[reports]=%"]:
        assert fetch_resource(port, path + "?" + raw, status=400) == invalid
    fetch_resource(port, path + "?page[number]=0", status=406, accept="application/json")


socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-Xqw", "-v", "ON_ERROR_STOP=1",
                "-h", str(socket), "-d", "framework_test", "-U", "framework_admin", "-c",
                """CREATE TABLE wire_reports(id bigint PRIMARY KEY, title text NOT NULL, public boolean NOT NULL);
                   INSERT INTO wire_reports VALUES (1,'First',true),(2,'Private',false),(3,'Second',true),
                                                  (4,'Third',true),(5,'Fourth',true),(6,'Fifth',true);
                   GRANT SELECT ON wire_reports TO framework_app;"""], check=True, timeout=15)
with subprocess.Popen([Path(sys.argv[1]).resolve()], env=dict(os.environ, FRAMEWORK_ENV="test"),
                      stdout=subprocess.PIPE, text=True) as server:
    try:
        with selectors.DefaultSelector() as ready:
            ready.register(server.stdout, selectors.EVENT_READ)
            assert ready.select(timeout=8), "pagination fixture did not listen"
        line = server.stdout.readline().strip()
        prefix = "LISTENING 127.0.0.1:"
        assert line.startswith(prefix)
        port = int(line[len(prefix):])
        first = page(port, "/reports")
        assert first.rows == ["First", "Second"] and first.links == {"Next": "/reports?page=2&per_page=2"}
        second = page(port, first.links["Next"])
        assert second.rows == ["Third", "Fourth"] and page(port, second.links["Previous"]).rows == first.rows
        last = page(port, second.links["Next"])
        assert last.rows == ["Fifth"] and last.links == {"Previous": first.links["Next"]}
        assert page(port, "/reports?per_page=2&page=2").rows == second.rows
        assert page(port, "/reports?page=10000&per_page=100").rows == []
        for query in ["page=0", "per_page=101", "page=3&page=2", "page=1&public=false", "page=%32"]:
            assert fetch(port, "/reports?" + query, 422) == "Invalid input"
        json_api_pages(port)
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait(timeout=5)

print("Followed rendered links across three public report pages over loopback and validated query rejections.")
print("Followed JSON:API links across PostgreSQL report pages while retaining sparse fields and included authors.")
