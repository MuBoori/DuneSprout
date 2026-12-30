"""Exercise JSON:API through normal typed routes and the real loopback listener."""
from contextlib import contextmanager
from http.client import HTTPConnection
import json
import os
import re
import select
import subprocess
import sys


@contextmanager
def server(binary):
    with subprocess.Popen([binary], stdout=subprocess.PIPE, text=True,
                          env=dict(os.environ, FRAMEWORK_ENV="test")) as process:
        try:
            assert select.select([process.stdout], [], [], 6)[0], "listener readiness missing"
            match = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", process.stdout.readline())
            assert match, "fixture listener stopped"
            yield int(match[1])
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)


def request(port, path, expected=200, *, accept=None):
    connection = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.putrequest("GET", path)
        for value in accept or ():
            connection.putheader("Accept", value)
        connection.endheaders()
        response = connection.getresponse()
        body = response.read()
        assert response.status == expected, (path, response.status)
        assert int(response.headers["Content-Length"]) == len(body)
        assert response.headers["X-Content-Type-Options"] == "nosniff"
        assert response.headers["Cache-Control"] == "no-store"
        declared = path.split("?", 1)[0] in {"/query", "/collection-query", "/nested-query"}
        assert response.headers.get_all("Vary") == (["Accept"] if declared else None)
        if expected == 406:
            assert response.headers["Content-Type"] == "text/plain; charset=utf-8"
            assert body == b"Not acceptable"
            return body.decode()
        if path in {"/rejected", "/bounded"}:
            return body.decode()
        assert response.headers["Content-Type"] == "application/vnd.api+json"
        assert b"@example.test" not in body and b"private_email" not in body
        return json.loads(body)
    finally:
        connection.close()


with server(sys.argv[1]) as port:
    first = {"type": "articles", "id": "1", "attributes": {"title": 'Snow "& λ'},
             "relationships": {"reviewer": {"links": {"self": "/articles/1/relationships/reviewer", "related": "/people"}, "data": None}}}
    assert request(port, "/article") == {"data": first}
    page = request(port, "/articles")
    assert page["links"] == {"next": "/articles?page=2&per_page=3"}
    assert page["data"][0] == first
    assert "relationships" not in page["data"][1]
    assert page["data"][2]["relationships"]["reviewer"]["data"] == {"type": "people", "id": "p1"}
    sparse = request(port, "/sparse")
    assert all("attributes" not in row for row in sparse["data"])
    assert sparse["data"][0]["relationships"]["reviewer"]["data"] is None
    assert request(port, "/empty") == {"data": []}
    assert request(port, "/minimal") == {"data": {"type": "articles", "id": "1"}}
    compound = request(port, "/compound")
    assert compound["included"] == [{"type": "people", "id": "p1", "attributes": {"name": "Public Reviewer"}}]
    for row in compound["data"][2:]:
        reviewer = row["relationships"]["reviewer"]
        assert reviewer["data"] == {"type": "people", "id": "p1"}
        assert reviewer["links"] == {"self": f"/articles/{row['id']}/relationships/reviewer", "related": "/people"}
    identifiers = request(port, "/identifiers")["data"]
    assert "relationships" not in identifiers[1]
    for row in (identifiers[0], identifiers[2]):
        reviewer = row["relationships"]["reviewer"]
        assert reviewer["links"] == {"self": f"/articles/{row['id']}/relationships/reviewer"}
        assert reviewer["data"] == (None if row["id"] == "1" else {"type": "people", "id": "p1"})
    assert "included" not in page
    query = request(port, "/query?fields%5Barticles%5D=reviewer&include=reviewer&fields[people]=")
    assert "attributes" not in query["data"][0]
    assert query["included"] == [{"type": "people", "id": "p1"}]
    assert request(port, "/query?include=")["included"] == []
    assert "included" not in request(port, "/query")
    for invalid in (
        "fields[articles]=private_email", "fields[people]=hidden", "fields[unknown]=title",
        "fields[articles]=title&fields%5Barticles%5D=reviewer", "fields[articles]=title,title",
        "fields[articles]=title&include=reviewer", "include=reviewer.extra", "include=title",
        "include=reviewer&include=", "fields[articles]=%25title", "fields[articles]=title%ZZ",
        "fields[articles]", "fields[articles]=title&", "page=2",
        "fields[articles]=" + "a" * 4096,
    ):
        assert request(port, "/query?" + invalid, expected=400) == {
            "errors": [{"status": "400", "code": "invalid_query", "title": "Invalid JSON:API query"}]}
    padding = "application/vnd.api+json, text/plain;p="
    exact_bytes = padding + "x" * (4096 - len(padding))
    exact_members = ["application/vnd.api+json," + ",".join(["text/plain"] * 31)]
    exact_parameters = ["application/vnd.api+json,text/plain" + "".join(f";p{i}=v" for i in range(8))]
    for accepted in (
        ["application/vnd.api+json"],
        ["Application/Vnd.Api+Json;Q=0.100"],
        ["application/*;q=0.5"],
        ["*/*"],
        ["text/html, application/xhtml+xml, */*;q=0.1"],
        ["application/vnd.api+json;profile=\"https://example.test/unknown,profile\""],
        ["application/vnd.api+json;ext=\"https://example.test/unsupported\"", "application/vnd.api+json"],
        ["application/vnd.api+json;charset=utf-8", "application/vnd.api+json"],
        ["application/vnd.api+json;q=0, application/vnd.api+json;q=0.2"],
        [", ,application/vnd.api+json,"],
        [exact_bytes],
        exact_members,
        exact_parameters,
    ):
        assert request(port, "/query", accept=accepted)["data"], accepted
    for refused in (
        ["application/json"],
        ["application/*;q=0, */*;q=1"],
        ["application/vnd.api+json;q=0", "application/*;q=0.5"],
        ["application/vnd.api+json;q=0.000"],
        ["application/vnd.api+json;charset=utf-8, */*"],
        ["application/vnd.api+json;ext=\"https://example.test/unsupported\", application/*"],
        ["application/vnd.api+json;profile=unquoted"],
        ["application/vnd.api+json;profile=\"unterminated"],
        ["application/vnd.api+json;q=1.001"],
        ["application/vnd.api+json;q=0.0000"],
        ["application/vnd.api+json;q=1;q=1"],
        ["application/vnd.api+json;x=" + "x" * 4096],
        [exact_bytes + "x"],
        [exact_members[0] + ",text/plain"],
        [exact_parameters[0] + ";p8=v"],
        [", ".join(["application/json"] * 32 + ["*/*"])],
        [""],
    ):
        assert request(port, "/query?include=invalid", expected=406, accept=refused) == "Not acceptable"
    assert request(port, "/article", accept=["text/plain"]) == {"data": first}
    assert request(port, "/bounded", accept=["application/vnd.api+json;q=0"]) == "bounded"
    many = request(port, "/collection-query")
    first, second, third, fourth = many["data"]
    assert first["relationships"]["contributors"] == {
        "data": [], "links": {"self": "/collection-relationships/contributors", "related": "/people"}}
    assert "relationships" not in second
    assert third["relationships"]["contributors"]["data"] == [
        {"type": "people", "id": "p2"}, {"type": "people", "id": "p1"}]
    assert third["relationships"]["topics"]["data"] == [
        {"type": "topics", "id": "z"}, {"type": "topics", "id": "a"}]
    assert fourth["relationships"]["topics"]["data"] == []
    assert "included" not in many
    selected = request(port, "/collection-query?fields[collections]=contributors&include=contributors&fields[people]=")
    assert selected["included"] == [{"type": "people", "id": "p2"}, {"type": "people", "id": "p1"}]
    assert "topics" not in selected["data"][2]["relationships"]
    assert selected["data"][2]["relationships"]["contributors"] == third["relationships"]["contributors"]
    for invalid in ("include=topics", "fields[collections]=topics&include=contributors",
                    "include=contributors.people", "include=contributors,contributors", "fields[people]=hidden"):
        assert request(port, "/collection-query?" + invalid, expected=400) == {
            "errors": [{"status": "400", "code": "invalid_query", "title": "Invalid JSON:API query"}]}
    base = "/nested-query?"
    nested = request(port, base + "include=team%2Ewriters%2Ebadge,editor,team")
    assert [(resource["type"], resource["id"]) for resource in nested["included"]] == [
        ("authors", "p1"), ("teams", "team"), ("badges", "shared"), ("authors", "p2"),
    ]
    editor, team, badge, writer = nested["included"]
    assert team["relationships"]["writers"]["data"] == [
        {"type": "authors", "id": "p1"}, {"type": "authors", "id": "p2"},
    ]
    for person in (editor, writer):
        assert person["relationships"]["badge"]["data"] == {"type": "badges", "id": "shared"}
    assert badge["attributes"] == {"caption": "shared"}
    partial = request(port, base + "include=team.writers&fields[authors]=name")
    assert [resource["type"] for resource in partial["included"]] == ["teams", "authors", "authors"]
    assert all("relationships" not in resource for resource in partial["included"][1:])
    assert request(port, base + "include=")["included"] == []
    assert "included" not in request(port, "/nested-query")
    for invalid in (
        "include=team.writers.badge&fields[authors]=name",
        "include=team.writers&fields[teams]=",
        "include=team.writers&fields[publications]=editor",
        "include=team.writers.badge.caption",
        "include=team..writers",
        "include=team.writers,team%2Ewriters",
        "include=editor.name",
    ):
        assert request(port, base + invalid, expected=400)["errors"][0]["code"] == "invalid_query"
    assert request(port, "/rejected") == "rejected"
    assert request(port, "/bounded") == "bounded"
print("Verified local JSON:API media type, framing, sparse records, conditional to-one and to-many linkage, and bounded output.")
