"""Check the application-linked documentation and verifier from a read-only directory."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from discovery_schema import DiscoverySchema

exe, docs_schema, verify_schema, route_source, migration_source = (Path(arg).resolve() for arg in sys.argv[1:])
docs_schema = DiscoverySchema(json.loads(docs_schema.read_text()))
verify_schema = DiscoverySchema(json.loads(verify_schema.read_text()))
env = {key: value for key, value in os.environ.items() if not key.startswith(("FRAMEWORK_", "CAQTI_", "PG"))}
env["FRAMEWORK_ENV"] = "invalid-test-value"
env["FRAMEWORK_DATABASE_URL"] = "invalid-test-value"
env["FRAMEWORK_MIGRATION_DATABASE_URL"] = "invalid-test-value"
env["FRAMEWORK_ACCOUNTS_DATABASE_URL"] = "invalid-test-value"

with tempfile.TemporaryDirectory(prefix="fw-docs-offline-") as directory:
    work = Path(directory)
    work.chmod(0o555)

    def run(*args, rc=0):
        result = subprocess.run([exe, *args], cwd=work, env=env, text=True, capture_output=True, timeout=6)
        assert result.returncode == rc, result
        return result

    def envelope(operation, *args, schema, rc=0):
        output = run(operation, *args, "--json", rc=rc)
        assert output.stderr == "" and output.stdout.count("\n") == 1
        result = json.loads(output.stdout)
        assert result["operation"] == operation and schema.accepts(result), result
        assert result["ok"] == (rc == 0)
        return result["data" if rc == 0 else "error"]

    try:
        application = json.loads(run("inspect", "--json").stdout)["data"]["application"]
        latest = envelope("docs", schema=docs_schema)
        version = application["version"]
        assert latest["application"] == application
        assert latest == envelope("docs", "--app-version", version, schema=docs_schema)
        assert envelope("docs", "--app-version", "unavailable", schema=docs_schema, rc=2)["code"] == "docs_version_unavailable"
        assert not envelope("docs", "--topic", "workflow", schema=docs_schema)["examples"]
        examples = envelope("docs", "--topic", "examples", schema=docs_schema)
        assert [example["source"] for example in examples["examples"]] == [route_source.read_text(), migration_source.read_text()]
        verification = envelope("verify", schema=verify_schema)
        assert verification["application"] == application and verification["migration"] is None
        assert verification["examples"] == [example["id"] for example in examples["examples"]]
        for operation in ("docs", "verify"):
            assert "--json" in run(operation, "--help=plain").stdout
            assert run(operation).stdout.startswith(operation + "\n")
        assert envelope("verify", "--expect-migration-version", "20981231000001",
                        schema=verify_schema, rc=2)["code"] == "migration_not_compiled"
        assert envelope("verify", "--expect-checksum", "invalid", schema=verify_schema,
                        rc=2)["code"] == "invalid_verification_target"
        assert list(work.iterdir()) == []
    finally:
        work.chmod(0o700)
print("Version-filtered offline docs and authored executable examples verified without database or workspace effects.")
