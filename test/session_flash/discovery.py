"""Inspect the flash application, including its default migration prefix, offline."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema

flash, demo, schema = (Path(arg).resolve() for arg in sys.argv[1:])
with tempfile.TemporaryDirectory() as workspace:
    env = dict(os.environ, FRAMEWORK_ENV="production",
               FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")

    def inspect(binary):
        result = subprocess.run([binary, "inspect", "--json"], cwd=workspace, env=env,
                                check=True, capture_output=True, text=True, timeout=10)
        assert not result.stderr
        return json.loads(result.stdout)

    report = inspect(flash)
    assert DiscoverySchema(json.loads(schema.read_text())).accepts(report)
    app = report["data"]
    assert app["application"]["name"] == "account-flash"
    assert app["migrations"][:-1] == inspect(demo)["data"]["migrations"]
    assert app["migrations"][-1] == dict(version="20261205030000", name="create_session_flash",
                                         checksum="f60c80729ceacce49371aa4153789f06afadf81adaf38fbfecfc10a287dfd5d6",
                                         reversible=True)
    assert {entry["name"]: entry["effect"] for entry in app["commands"]} == {
        "inspect": "offline_read", "migrate": "database_write", "rollback": "database_write",
        "status": "database_read", "preview": "database_read", "serve": "listener"}
    assert {(r["method"], r["path"], r["access"]["kind"], r["csrf"]) for r in app["routes"]} == {
        ("GET", "/login", "public", "safe_method"), ("POST", "/login", "protected", "required"),
        ("GET", "/account", "protected", "safe_method"), ("POST", "/logout", "protected", "required")}
    assert app["jobs"] == [] and app["events"] == [] and not list(Path(workspace).iterdir())
print("Offline flash discovery verified command effects, access, CSRF and pinned migrations.")
