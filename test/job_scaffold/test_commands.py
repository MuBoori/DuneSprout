"""Job source planning uses a fixed identity and has no workspace effects."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema

executable = Path(sys.argv[1]).resolve()
reviewed = json.loads(Path(sys.argv[2]).read_text())
schema = DiscoverySchema(reviewed)
env = dict(os.environ, FRAMEWORK_ENV="unusable",
           FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL="unusable", FRAMEWORK_QUEUE_WORKER_DATABASE_URL="unusable")


def invoke(cwd, *args):
    return subprocess.run([executable, *args, "--json"], cwd=cwd, env=env,
                          capture_output=True, text=True, timeout=10)


def result(proc, code):
    assert (proc.returncode, proc.stderr) == (code, ""), proc
    parsed = json.loads(proc.stdout)
    assert schema.accepts(parsed), parsed
    return parsed


with tempfile.TemporaryDirectory(prefix="fw-job-scaffold-") as directory:
    base = Path(directory)
    root = base / "workspace"
    root.mkdir()
    root.chmod(0o500)
    args = ("refresh_bookmarks", "--job-version", "3")
    routed_args = ("dispatch_alerts", "--job-version", "3")
    route = ("--queue", "priority", "--allow-queue", "mail", "--allow-queue", "bulk-work")
    routed_chain_args = ("deliver_sequence", "--job-version", "8")
    routed_chain_flags = ("--routed-chain-step", *route)
    routed_batch_args = ("batch_receipt", "--job-version", "65535")
    routed_batch_flags = ("--routed-batch-job", *route)
    try:
        preview = invoke(root, "make:job:preview", *args)
        plan = result(preview, 0)["data"]
        assert preview.stdout == invoke(root, "make:job:preview", *args).stdout
        assert plan["path"] == "app/jobs/job_refresh_bookmarks_v3.ml" and plan["version"] == 3
        assert plan["name"] == "refresh_bookmarks"
        chain = result(invoke(root, "make:job:preview", *args, "--chain-step"), 0)["data"]
        assert 'D.declare_chain_job ~name:"refresh_bookmarks" ~version:3' in chain["source"]
        assert chain["path"] == plan["path"] and chain["name"] == plan["name"]
        batch = result(invoke(root, "make:job:preview", *args, "--batch-job"), 0)["data"]
        assert 'D.declare_batch_job ~name:"refresh_bookmarks" ~version:3' in batch["source"]
        assert batch["path"] == plan["path"] and batch["name"] == plan["name"]
        for command in ("make:job", "make:job:preview"):
            refused = result(invoke(root, command, *args, "--chain-step", "--batch-job"), 2)
            assert refused["error"]["code"] == "invalid_job_declaration"
        assert 'D.declare ~name:"refresh_bookmarks"' in plan["source"]
        routed_preview = invoke(root, "make:job:preview", *routed_args, *route)
        routed = result(routed_preview, 0)["data"]
        assert routed["path"] == "app/jobs/job_dispatch_alerts_v3.ml"
        assert set(routed) == set(plan)
        assert 'D.declare_routed_job ~name:"dispatch_alerts" ~version:3' in routed["source"]
        assert 'D.Queue.make' in routed["source"]
        assert 'Queue_worker' not in routed["source"] and 'Queue_producer' not in routed["source"]
        permuted = ("--allow-queue", "bulk-work", "--queue", "priority", "--allow-queue", "mail")
        assert routed_preview.stdout == invoke(root, "make:job:preview", *routed_args, *permuted).stdout
        default = result(invoke(root, "make:job:preview", *args, "--queue", "default"), 0)["data"]
        assert 'D.declare_routed_job' in default["source"] and default["source"] != plan["source"]
        bounded = ("--queue", "p" * 32, *(flag for i in range(7) for flag in ("--allow-queue", f"work{i}")))
        result(invoke(root, "make:job:preview", *routed_args, *bounded), 0)
        chain_preview = invoke(root, "make:job:preview", *routed_chain_args, *routed_chain_flags)
        routed_chain = result(chain_preview, 0)["data"]
        assert routed_chain["path"] == "app/jobs/job_deliver_sequence_v8.ml"
        assert set(routed_chain) == set(plan)
        assert 'D.declare_routed_chain_job ~name:"deliver_sequence" ~version:8' in routed_chain["source"]
        assert 'D.Queue.make' in routed_chain["source"]
        assert chain_preview.stdout == invoke(root, "make:job:preview", *routed_chain_args,
                                                *permuted, "--routed-chain-step").stdout
        batch_preview = invoke(root, "make:job:preview", *routed_batch_args, *routed_batch_flags)
        routed_batch = result(batch_preview, 0)["data"]
        assert routed_batch["path"] == "app/jobs/job_batch_receipt_v65535.ml"
        assert set(routed_batch) == set(plan)
        assert 'D.declare_routed_batch_job ~name:"batch_receipt" ~version:65535' in routed_batch["source"]
        assert batch_preview.stdout == invoke(root, "make:job:preview", *routed_batch_args,
                                                *permuted, "--routed-batch-job").stdout
        assert not list(root.iterdir())
    finally:
        root.chmod(0o700)

    catalog = json.loads(invoke(root, "schema", "make-job-output-v1").stdout)
    assert catalog["data"] == {"contract": "make-job-output-v1", "document": reviewed}
    for name, version in [("../escape", "1"), ("x/y", "1"), ("Upper", "1"), ("a" * 49, "1"),
                          ("x", "0"), ("x", "01"), ("x", "-1"), ("x", "+1"), ("x", "0xF"),
                          ("x", "65536"), ("x", "1\n")]:
        for command in ("make:job", "make:job:preview"):
            bad = result(invoke(root, command, name, "--job-version=" + version), 2)
            assert bad["error"]["code"] == "invalid_job_declaration"
    for flags in [
        ("--allow-queue", "mail"), ("--queue=",), ("--queue", "Mail"), ("--queue", "p" * 33),
        ("--queue", "../mail"), ("--queue", 'mail"; print_endline "marker"'),
        ("--queue", "priority", "--allow-queue", "mail\n"),
        ("--queue", "priority", "--allow-queue", "priority"),
        ("--queue", "priority", "--allow-queue", "mail", "--allow-queue", "mail"),
        (*bounded, "--allow-queue", "overflow"), (*route, "--chain-step"), (*route, "--batch-job"),
        ("--routed-chain-step",), ("--routed-chain-step", "--allow-queue", "mail"),
        (*routed_chain_flags, "--chain-step"), (*routed_chain_flags, "--batch-job"),
        (*routed_chain_flags, "--allow-queue", "priority"),
    ]:
        for command in ("make:job", "make:job:preview"):
            bad = result(invoke(root, command, *routed_args, *flags), 2)
            assert bad["error"]["code"] == "invalid_job_declaration" and "marker" not in str(bad)
    for command in ("make:job", "make:job:preview"):
        bad = result(invoke(root, command, *routed_batch_args, "--routed-batch-job"), 2)
        assert bad["error"]["message"] == "Provide --queue when using --routed-batch-job"
        for excluded in ("--chain-step", "--batch-job", "--routed-chain-step"):
            bad = result(invoke(root, command, *routed_batch_args, *routed_batch_flags, excluded), 2)
            assert bad["error"]["message"] == "Choose --routed-batch-job as the only job mode"
        for legacy, message in (
            (("--chain-step", "--batch-job"), "Choose either --chain-step or --batch-job"),
            (("--queue", "priority", "--batch-job"), "Use --queue for standalone jobs"),
            (("--routed-chain-step",), "Provide --queue when using --routed-chain-step"),
            (("--routed-chain-step", "--batch-job"), "Choose --routed-chain-step as the only job mode"),
        ):
            bad = result(invoke(root, command, *routed_batch_args, *legacy), 2)
            assert bad["error"]["message"] == message
    assert invoke(root, "make:job:preview", *routed_args, "--queue", "first", "--queue", "second").returncode == 124
    assert not list(root.iterdir())
    assert invoke(root, "make:job", "check").returncode == 124
    assert result(invoke(root, "make:job:preview", "a" * 48, "--job-version", "65535"), 0)["data"]["version"] == 65535

    # An alias inside the workspace is also outside the declared source directory.
    assets = root / "assets"
    assets.mkdir()
    (root / "app").symlink_to("assets", target_is_directory=True)
    result(invoke(root, "make:job", *args), 5)
    assert not list(assets.iterdir())
    (root / "app").unlink()
    outside = base / "outside"
    outside.mkdir()
    (root / "app").symlink_to(outside, target_is_directory=True)
    assert result(invoke(root, "make:job", *args), 5)["error"]["code"] == "operation_failed"
    assert not list(outside.iterdir())
    (root / "app").unlink()
    jobs = root / "app/jobs"
    jobs.parent.mkdir()
    jobs.symlink_to("../../outside", target_is_directory=True)
    result(invoke(root, "make:job", *args), 5)
    assert not list(outside.iterdir())
    jobs.unlink()
    jobs.symlink_to("../assets", target_is_directory=True)
    result(invoke(root, "make:job", *args), 5)
    assert not list(assets.iterdir())
    jobs.unlink()
    jobs.mkdir()
    planned = root / plan["path"]
    marker = outside / "sentinel"
    marker.write_text("original")
    planned.symlink_to(marker)
    result(invoke(root, "make:job", *args), 5)
    assert planned.is_symlink() and marker.read_text() == "original"
    planned.unlink()

    with ThreadPoolExecutor(max_workers=2) as contenders:
        results = list(contenders.map(lambda _: invoke(root, "make:job", *args), range(2)))
    assert sorted(proc.returncode for proc in results) == [0, 5], results
    made = result(next(proc for proc in results if proc.returncode == 0), 0)
    assert made["data"] == {key: value for key, value in plan.items() if key != "source"}
    assert planned.read_bytes() == plan["source"].encode()
    result(invoke(root, "make:job", *args), 5)
    assert planned.read_bytes() == plan["source"].encode()
    result(invoke(root, "make:job", *args, "--chain-step"), 5)
    result(invoke(root, "make:job", *args, "--batch-job"), 5)
    result(invoke(root, "make:job", *args, *route), 5)
    assert planned.read_bytes() == plan["source"].encode()

    with ThreadPoolExecutor(max_workers=2) as contenders:
        results = list(contenders.map(lambda _: invoke(root, "make:job", *routed_args, *route), range(2)))
    assert sorted(proc.returncode for proc in results) == [0, 5], results
    made = result(next(proc for proc in results if proc.returncode == 0), 0)
    assert made["data"] == {key: value for key, value in routed.items() if key != "source"}
    result(invoke(root, "make:job", *routed_args), 5)
    assert (root / routed["path"]).read_bytes() == routed["source"].encode()
    made = result(invoke(root, "make:job", *routed_chain_args, *routed_chain_flags), 0)
    assert made["data"] == {key: value for key, value in routed_chain.items() if key != "source"}
    result(invoke(root, "make:job", *routed_chain_args, *route), 5)
    assert (root / routed_chain["path"]).read_bytes() == routed_chain["source"].encode()
    made = result(invoke(root, "make:job", *routed_batch_args, *routed_batch_flags), 0)
    assert made["data"] == {key: value for key, value in routed_batch.items() if key != "source"}
    result(invoke(root, "make:job", *routed_batch_args, "--batch-job"), 5)
    result(invoke(root, "make:job", *routed_batch_args, *routed_batch_flags), 5)
    assert (root / routed_batch["path"]).read_bytes() == routed_batch["source"].encode()
    assert sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()) == [
        routed_batch["path"], routed_chain["path"], routed["path"], plan["path"]]
print("Deterministic job preview and exclusive confined source publication passed.")
