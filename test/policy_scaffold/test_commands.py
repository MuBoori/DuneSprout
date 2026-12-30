"""Policy source planning and one confined, exclusive workspace write."""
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


def command(root, name, *args):
    return subprocess.run([exe, name, *args, "--json"], cwd=root, env=env,
                          capture_output=True, timeout=10)


def checked(result, status):
    assert (result.returncode, result.stderr) == (status, b""), (
        result.returncode, result.stderr.decode(errors="replace"))
    value = json.loads(result.stdout)
    assert schema.accepts(value)
    return value


with tempfile.TemporaryDirectory(prefix="fw-policy-source-") as temporary:
    work = Path(temporary)
    root = work / "root"
    root.mkdir(mode=0o500)
    try:
        preview = command(root, "make:policy:preview", "owned_note")
        plan = checked(preview, 0)["data"]
        assert preview.stdout == command(root, "make:policy:preview", "owned_note").stdout
        assert not list(root.iterdir())
    finally:
        root.chmod(0o700)
    assert plan["name"] == "owned_note" and plan["path"] == "app/policies/owned_note_policy.ml"
    assert "Account_service.Recipient" in plan["source"]
    assert checked(command(root, "make:policy:preview", "a" * 48), 0)["data"]["name"] == "a" * 48
    for invalid in ("../escape", "Owner", "0owner", "a" * 49, "owned\nfile"):
        for verb in ("make:policy", "make:policy:preview"):
            assert checked(command(root, verb, invalid), 2)["error"]["code"] == "invalid_policy_declaration"
    assert not list(root.iterdir())

    contract = json.loads(command(root, "schema", "make-policy-output-v1").stdout)["data"]
    assert contract == {"contract": "make-policy-output-v1", "document": document}
    outside = work / "outside"
    outside.mkdir()
    app = root / "app"
    app.symlink_to(outside, target_is_directory=True)
    assert checked(command(root, "make:policy", "owned_note"), 5)["error"]["code"] == "operation_failed"
    app.unlink()
    app.mkdir()
    policies = app / "policies"
    policies.symlink_to(outside, target_is_directory=True)
    checked(command(root, "make:policy", "owned_note"), 5)
    assert not list(outside.iterdir())
    policies.unlink()

    with ThreadPoolExecutor(max_workers=2) as clients:
        actions = list(clients.map(lambda _: command(root, "make:policy", "owned_note"), range(2)))
    assert sorted(action.returncode for action in actions) == [0, 5]
    outcome = checked(next(action for action in actions if action.returncode == 0), 0)["data"]
    assert outcome == {field: value for field, value in plan.items() if field != "source"}
    target = root / plan["path"]
    assert target.read_bytes() == plan["source"].encode()
    checked(command(root, "make:policy", "owned_note"), 5)
    assert target.read_bytes() == plan["source"].encode()
    sentinel = outside / "unchanged"
    sentinel.write_text("unchanged")
    target.unlink()
    target.symlink_to(sentinel)
    checked(command(root, "make:policy", "owned_note"), 5)
    assert target.is_symlink() and sentinel.read_text() == "unchanged"

print("Typed policy source previews offline, uses exclusive publication, and refuses symlinks and overwrite.")
