"""Check the new installed probe contract without database or filesystem effects."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def declaration():
    values = {
        "standby_host": "1" * 32,
        "app_host": "2" * 32,
        "standby_address": "172.30.249.11",
        "app_address": "172.30.249.10",
        "port": "5432",
        "system_identifier": "18446744073709551615",
        "server_dns": "private-standby.example.test",
        "server_ca_spki": "a" * 96,
        "reader_role": "fixture_standby",
        "database": "fixture",
        "reader_cn": "fixture-standby",
        "reader_ca_spki": "b" * 96,
        "evidence": "c" * 96,
    }
    canonical = "\0".join(["framework-standby-reader-v1", *values.values()])
    values["expected"] = hashlib.sha384(canonical.encode()).hexdigest()
    return values


def body(fields):
    return "".join(f"{name}={value}\n" for name, value in fields.items())


def qualify(executable, input_schema, output_schema, *, deadline=False):
    input_schema = DiscoverySchema(json.loads(input_schema.read_text()))
    output_schema = DiscoverySchema(json.loads(output_schema.read_text()))
    with tempfile.TemporaryDirectory() as temp:
        cwd = Path(temp)

        def call(flag, raw, *args):
            result = subprocess.run([executable, flag, *args], cwd=cwd, input=raw, text=True,
                                    capture_output=True, timeout=25)
            stream = result.stdout if result.returncode == 0 else result.stderr
            assert stream.count("\n") == 1 and output_schema.accepts(json.loads(stream))
            return result

        approved = declaration()
        assert input_schema.accepts(approved)
        assert not input_schema.accepts(dict(approved, extra="rejected"))
        passed = call("--check-private-standby", body(approved))
        assert passed.returncode == 0 and passed.stderr == "", "approved v5 check unavailable"
        assert json.loads(passed.stdout) == {
            "schema_version": 1, "operation": "check-private-standby", "ok": True
        }
        json_check = call("--check-private-standby", json.dumps(approved), "--json-input")
        assert (json_check.returncode, json_check.stdout, json_check.stderr) == (0, passed.stdout, "")
        projection = call("--project-private-standby", body(approved))
        assert projection.returncode == 0 and projection.stderr == ""
        payload = json.loads(projection.stdout)
        assert set(payload) == {"schema_version", "operation", "ok", "snapshot", "policy"}
        assert (payload["schema_version"], payload["operation"], payload["ok"]) == (
            1, "project-private-standby", True
        )
        snapshot = payload["snapshot"]
        assert snapshot.startswith(f"version=5\nenrollment_sha384={approved['expected']}\n")
        assert f"standby_address={approved['standby_address']}\n" in snapshot
        assert f"reader_database={approved['database']}\n" in snapshot
        assert payload["policy"] == (
            "version=5\nstandby_reader_sha384=" + hashlib.sha384(snapshot.encode()).hexdigest()
            + "\nenrollment_sha384=" + approved["expected"] + "\n"
        )
        json_projection = call("--project-private-standby", json.dumps(approved), "--json-input")
        assert (json_projection.returncode, json_projection.stdout, json_projection.stderr) == (0, projection.stdout, "")
        for invalid_json in (json.dumps(dict(approved, port=5432)), json.dumps(approved)[:-1] + ',"port":"5432"}',
                             json.dumps(dict(approved, extra="rejected"))):
            assert call("--check-private-standby", invalid_json, "--json-input").returncode == 2
        rejected = dict(approved, system_identifier="42")
        for flag in ("--check-private-standby", "--project-private-standby"):
            refused = call(flag, body(rejected))
            assert (refused.returncode, refused.stdout) == (2, "")
            assert json.loads(refused.stderr) == {
                "schema_version": 1, "operation": flag[2:], "ok": False, "stage": "configuration"
            }
        for raw in (body(approved) + "port=5432\n", body(approved)[:-1], "x" * 8193):
            assert call("--check-private-standby", raw).returncode == 2
        live = dict(
            approved, helper=str(cwd / "absent-helper"), standby_directory=str(cwd / "standby"),
            standby_bundle=str(cwd / "absent-bundle"), standby_sequence="3", standby_floor="2",
            standby_sha384="d" * 96, primary_socket=str(cwd / "primary"), primary_port="5432",
            primary_role="fixture_primary", database_oid="4294967295", timeline="1",
            phase="paused", fence="0/1",
        )
        refused = call("--authorized-private-standby-read-only", body(dict(live, expected="e" * 96)))
        assert (refused.returncode, refused.stdout) == (2, "")
        assert json.loads(refused.stderr) == {
            "schema_version": 1, "operation": "qualify-private-standby", "ok": False, "stage": "configuration"
        }
        implicit = subprocess.run([executable], cwd=cwd, input=body(live), text=True,
                                  capture_output=True, timeout=8)
        assert (implicit.returncode, implicit.stdout, json.loads(implicit.stderr)) == (
            2, "", {"ok": False, "stage": "authorization"}
        )
        if deadline:
            started = time.monotonic()
            with subprocess.Popen([executable, "--authorized-private-standby-read-only"], cwd=cwd,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True) as waiting:
                try:
                    assert waiting.wait(timeout=20) == 2
                    elapsed = time.monotonic() - started
                    assert 14 <= elapsed < 20
                    assert waiting.stdout.read() == ""
                    timeout_result = json.loads(waiting.stderr.read())
                    assert output_schema.accepts(timeout_result)
                    assert timeout_result == {
                        "schema_version": 1, "operation": "qualify-private-standby", "ok": False,
                        "stage": "deadline"
                    }
                finally:
                    if waiting.poll() is None:
                        waiting.kill()
        assert list(cwd.iterdir()) == []


if __name__ == "__main__":
    qualify(*(Path(path).resolve() for path in sys.argv[1:4]), deadline=sys.argv[4:] == ["--deadline"])
