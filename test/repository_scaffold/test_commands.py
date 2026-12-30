"""Repository planning stays offline and publication is one confined exclusive write."""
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
schema_path = Path(sys.argv[2])
document = json.loads(schema_path.read_text())
schema = DiscoverySchema(document)
env = dict(os.environ, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
           FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
args = ["bookmarks","--table","bookmarks","--text-column","caption"]


def invoke(cwd, command, *values, **kwargs):
    # Linux does not apply RLIMIT_FSIZE to io_uring writes, so the limited case uses the POSIX backend.
    child_env = dict(env, EIO_BACKEND="posix") if "preexec_fn" in kwargs else env
    return subprocess.run([exe,command,*values,"--json"], cwd=cwd, env=child_env,
                          text=True, capture_output=True, timeout=12, **kwargs)


def checked(result, status):
    assert (result.returncode,result.stderr) == (status,""), "unexpected CLI outcome"
    parsed = json.loads(result.stdout)
    assert schema.accepts(parsed)
    return parsed


with tempfile.TemporaryDirectory(prefix="fw-repository-scaffold-") as dirname:
    base = Path(dirname)
    root = base / "workspace"
    root.mkdir(mode=0o500)
    try:
        preview = invoke(root,"make:repository:preview",*args)
        plan = checked(preview,0)["data"]
        assert preview.stdout == invoke(root,"make:repository:preview",*args).stdout
        assert not list(root.iterdir())
    finally:
        root.chmod(0o700)
    assert plan["name"] == plan["table"] == "bookmarks"
    assert plan["text_column"] == "caption"
    assert plan["path"] == "app/repositories/bookmarks_repository.ml"
    assert "Query" in plan["source"] and "Sys.getenv" not in plan["source"]
    assert checked(invoke(root,"make:repository:preview","a"*48,"--table","b"*63),0)["data"]["text_column"] == "body"
    for invalid in [
      ("../escape","--table","bookmarks"), ("UPPER","--table","bookmarks"),
      ("a"*49,"--table","bookmarks"), ("bookmarks","--table","public.bookmarks"),
      ("bookmarks","--table","x\";DROP"), ("bookmarks","--table","a"*64),
      ("bookmarks","--table","bookmarks","--text-column","id"),
      ("bookmarks","--table","bookmarks","--text-column","escape/path"),
    ]:
        for command in ("make:repository:preview","make:repository"):
            outcome = checked(invoke(root,command,*invalid),2)
            assert outcome["error"]["code"] == "invalid_repository_declaration"
    assert not list(root.iterdir())

    catalog = json.loads(invoke(root,"schema","make-repository-output-v1").stdout)["data"]
    assert catalog == {"contract":"make-repository-output-v1","document":document}
    outside = base / "outside"
    outside.mkdir()
    app = root / "app"
    app.symlink_to(outside,target_is_directory=True)
    assert checked(invoke(root,"make:repository",*args),5)["error"]["code"] == "operation_failed"
    assert not list(outside.iterdir())
    app.unlink()
    app.mkdir()
    repositories = app / "repositories"
    repositories.symlink_to(outside,target_is_directory=True)
    checked(invoke(root,"make:repository",*args),5)
    assert not list(outside.iterdir())
    repositories.unlink()
    inside = root / "inside"
    inside.mkdir()
    repositories.symlink_to(inside,target_is_directory=True)
    checked(invoke(root,"make:repository",*args),5)
    assert not list(inside.iterdir())
    repositories.unlink()
    repositories.mkdir()
    target = root / plan["path"]
    sentinel = outside / "sentinel"
    sentinel.write_text("original")
    target.symlink_to(sentinel)
    checked(invoke(root,"make:repository",*args),5)
    assert target.is_symlink() and sentinel.read_text() == "original"
    target.unlink()

    def limit_file():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE,(256,256))
    interrupted = ["interrupted","--table","bookmarks"]
    checked(invoke(root,"make:repository",*interrupted,preexec_fn=limit_file),5)
    partial = repositories / "interrupted_repository.ml"
    assert 0 < partial.stat().st_size <= 256
    snapshot = partial.read_bytes()
    checked(invoke(root,"make:repository",*interrupted),5)
    assert partial.read_bytes() == snapshot

    with ThreadPoolExecutor(max_workers=2) as clients:
        outcomes = list(clients.map(lambda _: invoke(root,"make:repository",*args),range(2)))
    assert sorted(result.returncode for result in outcomes) == [0,5]
    written = checked(next(result for result in outcomes if result.returncode == 0),0)["data"]
    assert written == {key:value for key,value in plan.items() if key != "source"}
    assert target.read_bytes() == plan["source"].encode()
    checked(invoke(root,"make:repository",*args),5)
    assert target.read_bytes() == plan["source"].encode()

print("Repository preview is deterministic and offline; exclusive publication rejects symlinks, races and overwrite.")
