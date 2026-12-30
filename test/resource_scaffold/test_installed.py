"""Stage the released packages and serve the exact registered resource source."""
import argparse
from contextlib import contextmanager
import http.client
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import installed, qualify_catalog, repin, run

FIELD_ARGS = ["book_preview", "--type", "book-previews", "--field", "preview_title", "--field", "summary"]
IDENTITY_ARGS = ["identity", "--type", "identities"]


def generate(new, work, env):
    run([new, "resource-notes", "--json"], work, env)
    return work / "resource-notes"


@contextmanager
def serve(launcher, app, env):
    owned = dict(env, FRAMEWORK_ENV="test", FRAMEWORK_DATABASE_URL="invalid",
                 FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid")
    with subprocess.Popen([launcher, "serve", "--port", "0", "--assets", app / "public"],
                          cwd=app, env=owned, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0], "listener readiness timed out"
            label = b"LISTENING 127.0.0.1:"
            line = child.stdout.readline(128).strip()
            assert line.startswith(label) and line[len(label):].isdigit(), "expected owned loopback listener"
            yield int(line[len(label):])
        finally:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=5)


def request(port, path, *, accept="application/vnd.api+json"):
    client = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        client.request("GET", path, headers={"Accept": accept})
        response = client.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        client.close()


def register(app):
    directory = app / "app/resources"
    route_dune = app / "routes/dune"
    views_dune = (app / "resources/views/dune").read_text()
    policy = views_dune.replace("app_views", "app_resources").replace(
        "(modules home_page)", "(modules book_preview_resource identity_resource)").replace(
        "(libraries framework-view)", "(libraries framework-core)").replace(
        "framework-view:framework_view.cmi", "framework-core:framework_core.cmi")
    (directory / "dune").write_text(policy)
    routes = route_dune.read_text().replace("(libraries app_views ", "(libraries app_views app_resources ")
    routes = routes.replace("../resources/views/policy.checked", """../resources/views/policy.checked
  ../app/resources/policy.checked
  (:resource-cmis (glob_files ../app/resources/.app_resources.objs/byte/*.cmi))
  (:resource-cmxs (glob_files ../app/resources/.app_resources.objs/native/*.cmx))""")
    routes = routes.replace("%{view-cmis} %{view-cmxs}", "%{view-cmis} %{view-cmxs} %{resource-cmis} %{resource-cmxs}")
    route_dune.write_text(routes)
    # Register the reviewed library and route edits with their build-input pins.
    repin(app, "app/resources/dune")
    route_source = app / "routes/web_routes.ml"
    with route_source.open("a") as stream:
        stream.write("\n" + (HERE / "registered_routes.ml").read_text())


def qualify(app, env, profile):
    work = app.parent
    source_launcher = app / "_build/default/bootstrap/main.exe"
    demo = Path(env["PATH"].split(os.pathsep)[0]) / "framework-demo"
    offline = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
                   FRAMEWORK_MIGRATION_DATABASE_URL="invalid")

    def build(*targets):
        run(["dune", "build", "--profile", profile, *targets], app, env)

    def command(launcher, verb, *args):
        return run([launcher, verb, *args, "--json"], app, offline)

    build("@all", "@runtest")
    qualify_catalog(source_launcher, env)
    before = command(source_launcher, "inspect")
    effects = {entry["name"]: entry["effect"] for entry in json.loads(before)["data"]["commands"]}
    assert effects["make:resource:preview"] == "offline_read"
    assert effects["make:resource"] == "workspace_write"
    written_sources = []
    for args in (FIELD_ARGS, IDENTITY_ARGS):
        preview = command(source_launcher, "make:resource:preview", *args)
        assert preview == command(demo, "make:resource:preview", *args)
        plan = json.loads(preview)["data"]
        target = app / plan["path"]
        assert not target.exists()
        written = json.loads(command(source_launcher, "make:resource", *args))["data"]
        assert written == {key: val for key, val in plan.items() if key != "source"}
        expected = plan["source"].encode()
        assert target.read_bytes() == expected
        written_sources.append((target, expected))
    assert not (app / "app/resources/dune").exists()
    build("bootstrap/main.exe")
    assert command(source_launcher, "inspect") == before
    with serve(source_launcher, app, env) as port:
        assert request(port, "/resource")[0] == 404

    register(app)
    build("@all", "@runtest")

    # A getter must be declared for each selected field and return OCaml string.
    route_source = app / "routes/web_routes.ml"
    source = route_source.read_text()
    try:
        route_source.write_text(source.replace("let field_summary row = row.summary",
                                               "let field_summary _ = 7"))
        denied = subprocess.run(["dune", "build", "--profile", profile, "bootstrap/main.exe"],
                                cwd=app, env=env, capture_output=True, text=True, timeout=40)
        assert denied.returncode and "field_summary" in denied.stderr and "int" in denied.stderr
    finally:
        route_source.write_text(source)

    probe = app / "scaffold_boundary_probe"
    probe.mkdir()
    (probe / "dune").write_text("(library (name probe) (libraries framework-http.scaffold))\n")
    (probe / "probe.ml").write_text("let blocked = Resource_scaffold.write\n")
    artifact = "scaffold_boundary_probe/.probe.objs/byte/probe.cmt"
    build(artifact)
    denied = subprocess.run(["framework-policy", app / "_build/default" / artifact],
                            cwd=app, env=env, capture_output=True, text=True, timeout=30)
    assert denied.returncode and "restricted-module" in denied.stderr
    # The probe is not part of the application: its unpinned dune file would
    # be refused by the gates (every build file is pinned).
    shutil.rmtree(probe)

    package = "app-" + app.name
    build(package + ".install", "@runtest")
    deployment = work / "resource-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    launcher = deployment / "bin" / package
    assert all(target.read_bytes() == expected for target, expected in written_sources)
    report = json.loads(command(launcher, "inspect"))
    version = report["data"]["manifest_version"]
    from discovery_schema import DiscoverySchema
    schema = json.loads(command(launcher, "schema", f"inspect-output-v{version}"))["data"]["document"]
    assert DiscoverySchema(schema).accepts(report)
    routes = {route["name"]: route for route in report["data"]["routes"]}
    fields = routes["fixture.resource"]["query"]
    assert fields["primary_type"] == "book-previews" and fields["includes"] == []
    assert fields["fields"] == [{"type": "book-previews", "names": ["preview_title", "summary"]}]
    assert routes["fixture.identity"]["query"]["fields"] == [{"type": "identities", "names": []}]
    assert command(launcher, "make:resource:preview", *FIELD_ARGS) == command(demo, "make:resource:preview", *FIELD_ARGS)

    with serve(launcher, app, env) as port:
        status, headers, body = request(port, "/resource")
        assert status == 200 and headers["content-type"] == "application/vnd.api+json"
        assert headers["vary"] == "Accept" and headers["cache-control"] == "no-store"
        item = json.loads(body)["data"]
        assert item == {"type": "book-previews", "id": "7", "attributes": {
            "preview_title": 'Public "title"', "summary": "<reviewed summary>"}}
        status, _, body = request(port, "/resource?fields%5Bbook-previews%5D=summary")
        assert status == 200 and json.loads(body)["data"]["attributes"] == {"summary": "<reviewed summary>"}
        assert request(port, "/resource?fields%5Bbook-previews%5D=private_marker")[0] == 400
        assert request(port, "/resource?include=never-declared")[0] == 400
        assert request(port, "/resource", accept="text/plain")[0] == 406
        status, _, body = request(port, "/identity")
        assert status == 200 and json.loads(body)["data"] == {"type": "identities", "id": "7"}
    print("The installed application compiled both untouched resources and served only registered JSON:API fields.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    config = parser.parse_args()
    installed(config.profile, generate_project=generate, qualify=qualify)
