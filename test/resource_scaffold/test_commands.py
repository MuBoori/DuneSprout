"""Exercise the resource planning and exclusive source publication commands."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema

exe = Path(sys.argv[1]).resolve()
document = json.loads(Path(sys.argv[2]).read_text())
schema = DiscoverySchema(document)
env = dict(os.environ, FRAMEWORK_ENV="invalid", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid",
           FRAMEWORK_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")

ARGS = ("book_preview", "--type", "book-previews", "--field", "preview_title", "--field", "summary")


def command(root, operation, *args):
    return subprocess.run([exe, operation, *args, "--json"], env=env, cwd=root,
                          capture_output=True, timeout=10)


def checked(root, operation, args, expected):
    result = command(root, operation, *args)
    assert (result.returncode, len(result.stderr)) == (expected, 0), (operation, result.returncode, len(result.stderr))
    payload = json.loads(result.stdout)
    assert schema.accepts(payload)
    return payload


with tempfile.TemporaryDirectory(prefix="fw-resource-source-") as temporary:
    work = Path(temporary)
    project = work / "project"
    project.mkdir(mode=0o500)
    try:
        raw = command(project, "make:resource:preview", *ARGS)
        plan = checked(project, "make:resource:preview", ARGS, 0)["data"]
        assert json.loads(raw.stdout)["data"] == plan
        assert raw.stdout == command(project, "make:resource:preview", *ARGS).stdout
        assert not list(project.iterdir())
    finally:
        project.chmod(0o700)
    assert plan["name"] == "book_preview" and plan["type"] == "book-previews"
    assert plan["path"] == "app/resources/book_preview_resource.ml"
    assert plan["fields"] == ["preview_title", "summary"]
    assert "Json_api" in plan["source"]
    empty = checked(project, "make:resource:preview", ("identity", "--type", "book-previews"), 0)["data"]
    assert empty["fields"] == [] and "J.attribute" not in empty["source"]
    limit_args = ("a" * 48, "--type", "t" * 64)
    many = tuple(part for i in range(32) for part in ("--field", f"field_{i}"))
    assert len(checked(project, "make:resource:preview", limit_args + many, 0)["data"]["fields"]) == 32
    for invalid in [
        ("../escape", "--type", "book-previews"), ("Title", "--type", "title"),
        ("a" * 49, "--type", "title"), ("title", "--type", "book-previews-"),
        ("title", "--type", "b" * 65), ("title", "--type", "preview", "--field", "id"),
        ("title", "--type", "preview", "--field", "type"),
        ("title", "--type", "preview", "--field", "title", "--field", "title"),
        ("title", "--type", "preview", "--field", "escape\nname"),
        ("title", "--type", "preview", "--field", "with-hyphen"),
        limit_args + many + ("--field", "extra"),
    ]:
        for operation in ("make:resource", "make:resource:preview"):
            assert checked(project, operation, invalid, 2)["error"]["code"] == "invalid_resource_declaration"
    assert not list(project.iterdir())

    contract = command(project, "schema", "make-resource-output-v1")
    assert contract.returncode == 0
    assert json.loads(contract.stdout)["data"] == {"contract": "make-resource-output-v1", "document": document}
    outside = work / "outside"
    outside.mkdir()
    app = project / "app"
    app.symlink_to(outside, target_is_directory=True)
    checked(project, "make:resource", ARGS, 5)
    app.unlink()
    app.mkdir()
    resources = app / "resources"
    resources.symlink_to(outside, target_is_directory=True)
    checked(project, "make:resource", ARGS, 5)
    resources.unlink()
    assert not list(outside.iterdir())

    with ThreadPoolExecutor(max_workers=2) as clients:
        results = list(clients.map(lambda _: command(project, "make:resource", *ARGS), range(2)))
    assert sorted(result.returncode for result in results) == [0, 5]
    completed = json.loads(next(result.stdout for result in results if result.returncode == 0))
    assert schema.accepts(completed)
    assert completed["data"] == {k: v for k, v in plan.items() if k != "source"}
    destination = project / plan["path"]
    assert destination.read_bytes() == plan["source"].encode()
    checked(project, "make:resource", ARGS, 5)
    assert destination.read_bytes() == plan["source"].encode()
    sentinel = outside / "sentinel"
    sentinel.write_bytes(b"retained")
    destination.unlink()
    destination.symlink_to(sentinel)
    checked(project, "make:resource", ARGS, 5)
    assert destination.is_symlink() and sentinel.read_bytes() == b"retained"

print("Typed resource scaffold previews offline and confines exclusive source publication.")
