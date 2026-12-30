"""Qualify language discovery and dispatch in installed OCaml applications."""
import argparse
from contextlib import closing
import http.client
import json
import os
from pathlib import Path
import select
import subprocess
import sys

TEST = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TEST))
sys.path.insert(0, str(TEST / "application_skeleton"))
from discovery_schema import DiscoverySchema
from test_generator import installed, run


LANGUAGE_ROUTE = '''
          let module T = Framework_core.Translation in
          let module Group = H.Route_group in
          let url value = Result.get_ok (Framework_core.Safe_url.of_string value) in
          let en = Option.get (T.locale "en") and es = Option.get (T.locale "es") in
          let message = Option.get (T.message ~key:"status.title" T.End) in
          let catalog = Option.get (T.catalog ~fallback:en [
            T.entry message [en, "Available"; es, "Disponible"]
          ]) in
          let group = Result.get_ok (Group.make ~name:"localized" ~prefix:(url "/localized") ()) in
          let endpoint = Result.get_ok (Group.public_language_get group ~name:"title" ~path:(url "/")
            ~reason:"Public localized title") in
          let translated = H.route endpoint (fun () preferences ->
            match T.render_preferred catalog ~preferences message () with
            | Some content -> H.localized_text content
            | None -> H.text ~status:500 "Missing localized title") in
          Result.map_error (fun _ -> ()) (H.create (page :: translated :: extra))
'''

PREFERENCES = {
    "header": "accept-language",
    "max_bytes": 256,
    "max_ranges": 16,
    "field_occurrences": "combine_in_order",
    "invalid_ranges": "ignore",
    "duplicate_ranges": "highest_quality_zero_excludes",
    "over_limit": "ignore_header",
}


def schema(exe, version, cwd, env):
    report = json.loads(run([exe, "schema", f"inspect-output-v{version}", "--json"], cwd, env))
    return DiscoverySchema(report["data"]["document"])


def inspect(exe, cwd, env, version):
    result = json.loads(run([exe, "inspect", "--json"], cwd, env))
    assert schema(exe, version, cwd, env).accepts(result)
    assert result["data"]["manifest_version"] == version
    return result["data"]


def check_listener(exe, cwd, env, assets):
    env = dict(env, FRAMEWORK_ENV="test")
    with subprocess.Popen([exe, "serve", "--port", "0", "--assets", assets],
                          env=env, cwd=cwd, stdout=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout], [], [], 5)[0]
            line = child.stdout.readline().strip()
            assert line.startswith("LISTENING 127.0.0.1:")
            port = int(line.rsplit(":", 1)[1])
            for values, language, title in (
                ([], "en", b"Available"),
                (["en;q=0.1", "bogus;q=bogus, es-MX"], "es", b"Disponible"),
                (["es", "en"], "es", b"Disponible"),
                (["en", "es"], "en", b"Available"),
                (["es;q=1", "es;q=0"], "en", b"Available"),
                ([",".join(["es"] * 16)], "es", b"Disponible"),
                ([",".join(["es"] * 17)], "en", b"Available"),
                (["es, " + "x" * 252], "es", b"Disponible"),
                (["es, " + "x" * 253], "en", b"Available"),
            ):
                with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=5)) as client:
                    client.putrequest("GET", "/localized")
                    for value in values:
                        client.putheader("Accept-Language", value)
                    client.endheaders()
                    reply = client.getresponse()
                    assert reply.status == 200
                    assert reply.getheader("Content-Language") == language
                    assert reply.getheader("Vary") == "Accept-Language"
                    assert reply.getheader("Cache-Control") == "no-store"
                    assert reply.read() == title
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def generate(generator, work, env):
    run([generator, "language-notes", "--json"], work, env)
    return work / "language-notes"


def qualify(app, env, profile):
    cwd = app.parent / "unrelated"
    cwd.mkdir()
    env = dict(env, FRAMEWORK_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    run(["dune", "build", "--profile", profile, "bootstrap/main.exe"], app, env)
    previous = inspect(app / "_build/default/bootstrap/main.exe", cwd, env, 7)

    routes = app / "routes/web_routes.ml"
    original = routes.read_text()
    registration = "          Result.map_error (fun _ -> ()) (H.create (page :: extra))"
    assert original.count(registration) == 1
    routes.write_text(original.replace(registration, LANGUAGE_ROUTE))

    prefix = app.parent / "installed-app"
    run(["dune", "build", "--profile", profile, "@install", "@runtest"], app, env)
    run(["dune", "install", "--profile", profile, "--prefix", prefix], app, env)
    exe = prefix / "bin/app-language-notes"
    manifest = inspect(exe, cwd, env, 20)
    assert manifest["commands"] == previous["commands"]
    old_routes = [route for route in manifest["routes"] if route["name"] != "localized.title"]
    assert old_routes == previous["routes"]
    [route] = [route for route in manifest["routes"] if route["name"] == "localized.title"]
    assert route["method"] == "GET" and route["path"] == "/localized"
    assert route["language_preferences"] == PREFERENCES
    assert schema(exe, 7, cwd, env).accepts({
        "schema_version": 1, "operation": "inspect", "ok": True, "data": previous,
    })
    check_listener(exe, cwd, env, prefix / "share/app-language-notes/public")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    installed(parser.parse_args().profile, generate_project=generate, qualify=qualify)
