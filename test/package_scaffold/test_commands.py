"""Check the package plan, publication races and interrupted recovery."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema

exe = Path(sys.argv[1]).resolve()
document = json.loads(Path(sys.argv[2]).read_text())
schema = DiscoverySchema(document)
env = dict(os.environ, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
           FRAMEWORK_MIGRATION_DATABASE_URL="invalid")


def invoke(work, verb, name, **options):
    return subprocess.run([exe, verb, name, "--json"], cwd=work, env=env, timeout=10,
                          capture_output=True, **options)


def read(result, status):
    assert (result.returncode, len(result.stderr)) == (status, 0), (result.returncode, len(result.stderr))
    payload = json.loads(result.stdout)
    assert schema.accepts(payload)
    return payload


def contents(directory):
    return {str(item.relative_to(directory)): item.read_bytes() for item in directory.rglob("*") if item.is_file()}


def force_short_write():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (48, 48))


with tempfile.TemporaryDirectory(prefix="fw-package-source-") as temporary:
    work = Path(temporary)
    work.chmod(0o500)
    try:
        preview = invoke(work, "make:package:preview", "greeting-card")
        plan = read(preview, 0)["data"]
        assert preview.stdout == invoke(work, "make:package:preview", "greeting-card").stdout
        assert not list(work.iterdir())
    finally:
        work.chmod(0o700)
    assert plan["name"] == "greeting-card"
    assert plan["package"] == plan["destination"] == "fw-ext-greeting-card"
    assert plan["module"] == "Fw_ext_greeting_card"
    expected = {entry["path"]: entry["content"].encode() for entry in plan["files"]}
    assert list(expected) == sorted(expected)
    assert expected[".framework-package-generated"] == b""
    for invalid in ("", ".", "../outside", "bad--hyphen", "Upper", "0bad", "last-", "a"*41):
        for verb in ("make:package", "make:package:preview"):
            assert read(invoke(work, verb, invalid), 2)["error"]["code"] == "invalid_package_name"
    assert not list(work.iterdir())

    work.chmod(0o777)
    try:
        assert read(invoke(work, "make:package", "greeting-card"), 2)["error"]["code"] == "unsafe_parent"
        assert not list(work.iterdir())
    finally:
        work.chmod(0o700)
    for name in ("empty", "link", "file"):
        existing = work / ("fw-ext-" + name)
        if name == "link":
            existing.symlink_to(work, target_is_directory=True)
        elif name == "file":
            existing.write_bytes(b"keep")
        else:
            existing.mkdir()
        assert read(invoke(work, "make:package", name), 3)["error"]["code"] == "destination_exists"
    assert (work / "fw-ext-link").is_symlink() and (work / "fw-ext-file").read_bytes() == b"keep"
    assert not list((work / "fw-ext-empty").iterdir())

    with ThreadPoolExecutor(max_workers=2) as clients:
        results = list(clients.map(lambda _: invoke(work, "make:package", "greeting-card"), range(2)))
    assert sorted(result.returncode for result in results) == [0, 3]
    success = read(next(result for result in results if result.returncode == 0), 0)["data"]
    assert success == {k: v for k, v in plan.items() if k != "files"} | {"complete": True}
    assert contents(work / plan["destination"]) == expected

    interrupted = invoke(work, "make:package", "interrupted", preexec_fn=force_short_write)
    assert read(interrupted, 5)["error"]["code"] == "publication_interrupted"
    remaining = work / "fw-ext-interrupted"
    assert remaining.is_dir() and not (remaining / ".framework-package-generated").exists()
    before = contents(remaining)
    assert read(invoke(work, "make:package", "interrupted"), 3)["error"]["code"] == "destination_exists"
    assert contents(remaining) == before
    read(invoke(work, "make:package", "fresh"), 0)

    loaded = subprocess.check_output([exe, "schema", "make-package-output-v1", "--json"],
                                    cwd=work, env=env, timeout=10)
    assert json.loads(loaded)["data"] == {"contract": "make-package-output-v1", "document": document}

print("Package preview and exclusive publication passed concurrent and interrupted creation checks.")
