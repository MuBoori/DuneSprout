"""Verify actual interrupted source creation and recovery without an overwrite."""
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema

exe, docs = (Path(value).resolve() for value in sys.argv[1:3])
offline = dict(os.environ, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
               FRAMEWORK_MIGRATION_DATABASE_URL="invalid",
               FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL="invalid")
LIMIT = 48


def limit_file():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (LIMIT, LIMIT))


def checked(work, operation, arguments, schema, expected=None, *, preexec_fn=None):
    # Linux does not apply RLIMIT_FSIZE to io_uring writes, so the limited case uses the POSIX backend.
    env = dict(offline, EIO_BACKEND="posix") if preexec_fn else offline
    child = subprocess.run([exe, operation, *arguments, "--json"], cwd=work, env=env,
                           capture_output=True, timeout=10, preexec_fn=preexec_fn)
    assert not child.stderr and (expected is None or child.returncode == expected), (
        operation, child.returncode, len(child.stderr))
    envelope = json.loads(child.stdout)
    assert envelope["operation"] == operation and envelope["ok"] == (child.returncode == 0)
    assert schema.accepts(envelope), operation
    if child.returncode != 0:
        assert child.returncode == 5 and envelope["error"]["code"] == "operation_failed", operation
    return child.returncode, envelope.get("data")


cases = {
    "migration": [("--migration-version", "20261205140000")],
    "job": [("--job-version", "1"), ("--job-version", "1", "--chain-step"),
            ("--job-version", "1", "--batch-job")],
    "policy": [()],
    "resource": [("--type", "sample-resources", "--field", "caption")],
}

with tempfile.TemporaryDirectory(prefix="fw-source-recovery-") as directory:
    work = Path(directory)
    for kind, variants in cases.items():
        operation = "make:" + kind
        version = 2 if kind == "migration" else 1
        contract = f"make-{kind}-output-v{version}"
        document = json.loads((docs / f"{contract}.schema.json").read_text())
        schema = DiscoverySchema(document)
        catalog = subprocess.check_output([exe, "schema", contract, "--json"], cwd=work, env=offline, timeout=10)
        assert json.loads(catalog)["data"] == {"contract": contract, "document": document}, operation
        for index, options in enumerate(variants):
            project = work / f"{kind}-{index}"
            project.mkdir()
            args = ("held", *options)
            _, preview = checked(project, operation + ":preview", args, schema, 0)
            assert not list(project.iterdir()), operation
            target = project / preview["path"]
            if kind == "migration":
                outside = work / "outside"
                outside.mkdir()
                parent = project / "database"
                parent.symlink_to(outside, target_is_directory=True)
                checked(project, operation, args, schema, 5)
                assert not list(outside.iterdir())
                parent.unlink()
            assert len(preview["source"].encode()) > LIMIT
            checked(project, operation, args, schema, 5, preexec_fn=limit_file)
            assert target.is_file() and not target.is_symlink(), operation
            partial = target.read_bytes()
            assert len(partial) == LIMIT and preview["source"].encode().startswith(partial), operation
            checked(project, operation, args, schema, 5)
            assert target.read_bytes() == partial, operation

            fresh_options = ("--migration-version", "20261205140001") if kind == "migration" else options
            fresh = ("fresh", *fresh_options)
            _, next_plan = checked(project, operation + ":preview", fresh, schema, 0)
            with ThreadPoolExecutor(max_workers=2) as threads:
                competitors = [threads.submit(checked, project, operation, fresh, schema)
                               for _ in range(2)]
                outcomes = [entry.result(timeout=15) for entry in competitors]
            assert sorted(code for code, _ in outcomes) == [0, 5], operation
            created, = [result for code, result in outcomes if code == 0]
            assert created == {field: value for field, value in next_plan.items() if field != "source"}, operation
            repaired = project / next_plan["path"]
            assert repaired.read_bytes() == next_plan["source"].encode(), operation
            assert target.read_bytes() == partial
            assert {file for file in project.rglob("*") if file.is_file()} == {target, repaired}, operation

            if kind == "migration":
                v1 = DiscoverySchema(json.loads((docs / "make-migration-output-v1.schema.json").read_text()))
                for verb, data in ((operation, created), (operation + ":preview", next_plan)):
                    assert v1.accepts({"schema_version": 1, "operation": verb, "ok": True, "data": data})
                malformed = {"schema_version": 1, "operation": operation + ":preview", "ok": False,
                             "error": {"code": "operation_failed", "message": "read-only preview"}}
                assert not schema.accepts(malformed) and not v1.accepts(malformed)
                # Keep the failed file and verify a final path alias cannot replace,
                # complete or modify it in a later publication attempt.
                _, alias = checked(project, operation + ":preview", ("alias", *options), schema, 0)
                (project / alias["path"]).symlink_to(target)
                checked(project, operation, ("alias", *options), schema, 5)
                assert (project / alias["path"]).is_symlink() and target.read_bytes() == partial

print("Interrupted migration, job, policy and resource files remain unchanged and fresh identities publish exclusively.")
