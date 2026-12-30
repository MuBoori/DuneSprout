"""Compile and run the exact generated source against installed packages."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import ROOT, installed, qualify_catalog, repin, run

sys.path.insert(0, str(HERE.parent))
from discovery_schema import DiscoverySchema


def qualify_job(app, env, profile):
    exe = app / "_build/default/bootstrap/main.exe"
    work = app.parent
    unusable = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid",
                    FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL="invalid", FRAMEWORK_QUEUE_WORKER_DATABASE_URL="invalid")
    jobs = app / "app/jobs"
    args = ["refresh_bookmarks", "--job-version", "3", "--json"]
    source_file = jobs / "job_refresh_bookmarks_v3.ml"

    def build(*targets):
        # Each step below is a reviewed registration: record the digests of
        # the edited and added dune files (every build file is pinned).
        repin(app)
        run(["dune", "build", "--profile", profile, *targets], app, env)

    def inspect():
        return json.loads(run([exe, "inspect", "--json"], work, unusable))["data"]

    build("@all", "@runtest")
    assert inspect()["jobs"] == []
    plan = json.loads(run([exe, "make:job:preview", *args], work, unusable))["data"]
    assert not source_file.exists()
    previously = {p.name: p.read_bytes() for p in jobs.iterdir()}
    write = json.loads(run([exe, "make:job", *args], app, unusable))
    assert write["data"] == {name: value for name, value in plan.items() if name != "source"}
    assert {p.name: p.read_bytes() for p in jobs.iterdir() if p != source_file} == previously
    assert source_file.read_bytes() == plan["source"].encode()
    assert "Queue_producer" not in plan["source"] and "Queue_worker" not in plan["source"]
    build("@all")
    assert inspect()["jobs"] == []

    dune = jobs / "dune"
    dune.write_text(dune.read_text().replace("(modules app_jobs)", "(modules app_jobs job_refresh_bookmarks_v3)"))
    build("bootstrap/main.exe")
    assert inspect()["jobs"] == []
    registry = jobs / "app_jobs.ml"
    registry.write_text("""let registry = Queue_bootstrap.registry
  [Declare Job_refresh_bookmarks_v3.job; Declare Job_refresh_bookmarks_v3.job] []
""")
    build("bootstrap/main.exe")
    failed = subprocess.run([exe, "inspect", "--json"], cwd=work, env=unusable,
                            text=True, capture_output=True, timeout=10)
    assert (failed.returncode, failed.stdout, failed.stderr) == (2, "", "invalid_job_registry: Invalid job registry\n")

    registry.write_text("""let handle context Job_refresh_bookmarks_v3.Run =
  if Queue_bootstrap.record_receipt context then Queue_bootstrap.Done else Retry

let registry = Queue_bootstrap.registry [Declare Job_refresh_bookmarks_v3.job]
  [Queue_bootstrap.bind Job_refresh_bookmarks_v3.job handle]
""")
    package = "app-" + app.name
    build("@all", "@runtest", package + ".install")
    report = inspect()
    assert report["jobs"] == [{
        "name": "refresh_bookmarks", "version": 3, "payload": {"kind": "enum", "codes": ["run"], "max_bytes": 32},
        "route": {"driver": "postgresql", "queue": "default"}, "effect": "local_database", "max_attempts": 3,
        "backoff_ms": [1000, 5000], "deadline_ms": 20000, "lease_ms": 30000}]
    effects = {entry["name"]: entry["effect"] for entry in report["commands"]}
    assert effects["make:job"] == "workspace_write" and effects["make:job:preview"] == "offline_read"
    assert not any(name.startswith("queue:") for name in effects)
    deployment = work / "job-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    qualify_catalog(deployment / "bin" / package, env)

    # The following binding is test-only and uses the existing reviewed demo
    # adapter sources with the declaration actually compiled by the starter.
    fixture_sources = [
        HERE / "registered_fixture.ml",
        ROOT / "examples/queue/demo_work_tables.ml",
        ROOT / "examples/queue/demo_work_tables.mli",
        ROOT / "examples/queue/work_item_repository.ml",
        ROOT / "examples/queue_worker/demo_work_effect.ml",
        ROOT / "examples/queue_worker/demo_work_effect.mli",
    ]
    for source in fixture_sources:
        shutil.copyfile(source, jobs / source.name)
    with dune.open("a") as stanzas:
        stanzas.write("""
(executable
 (name registered_fixture)
 (modules registered_fixture demo_work_tables work_item_repository demo_work_effect)
 (libraries app_jobs framework-db framework-queue.bootstrap framework-queue.declaration
            framework-queue.lifecycle framework-queue.producer framework-queue.worker
            framework-queue.storage framework-queue.maintenance caqti-eio eio_main))
""")
    build("app/jobs/registered_fixture.exe")
    fixture = app / "_build/default/app/jobs/registered_fixture.exe"
    demo = Path(env["PATH"].split(os.pathsep)[0]) / "framework-demo"
    evidence = run([sys.executable, "-B", ROOT / "test/with_postgres.py",
                    sys.executable, "-B", HERE / "test_queue.py", demo, fixture,
                    ROOT / "config/postgresql/queue-grants.sql"], app, env)
    print(evidence.rstrip())

    step_args = ["index_bookmarks", "--job-version", "1", "--chain-step", "--json"]
    step_plan = json.loads(run([exe, "make:job:preview", *step_args], work, unusable))["data"]
    step_write = json.loads(run([exe, "make:job", *step_args], app, unusable))["data"]
    assert step_write == {k: v for k, v in step_plan.items() if k != "source"}
    assert (app / step_plan["path"]).read_bytes() == step_plan["source"].encode()
    assert inspect() == report
    dune.write_text(dune.read_text().replace("(modules app_jobs job_refresh_bookmarks_v3)",
        "(modules app_jobs job_refresh_bookmarks_v3 job_index_bookmarks_v1)"))
    registry.write_text(registry.read_text().replace("[Declare Job_refresh_bookmarks_v3.job]",
        "[Declare Job_refresh_bookmarks_v3.job; Declare Job_index_bookmarks_v1.job]").replace(
        "Job_refresh_bookmarks_v3.job handle]", "Job_refresh_bookmarks_v3.job handle; "
        "Queue_bootstrap.bind Job_index_bookmarks_v1.job (fun ctx Job_index_bookmarks_v1.Run -> "
        "if Queue_bootstrap.record_receipt ctx then Done else Retry)]"))
    build("bootstrap/main.exe", "@runtest")
    compiled = inspect()
    assert compiled["manifest_version"] == 17
    assert {j["name"]: j["chain_step"] for j in compiled["jobs"]} == {
        "index_bookmarks": True, "refresh_bookmarks": False}
    chain_scope = app / "chain_consumer"
    chain_scope.mkdir()
    for source in [HERE / "registered_chain.ml", *fixture_sources[1:],
                   ROOT / "database/migrations/m20261204020000_create_queue_storage.ml",
                   ROOT / "database/migrations/m20261204020001_create_work_items.ml"]:
        shutil.copyfile(source, chain_scope / source.name)
    (chain_scope / "dune").write_text("""(executable
 (name registered_chain)
 (libraries app_jobs framework-db framework-migrate framework-queue.declaration
   framework-queue.bootstrap framework-queue.producer framework-queue.worker
   framework-queue.storage eio_main caqti-eio))
""")
    build("chain_consumer/registered_chain.exe")
    chain_exe = app / "_build/default/chain_consumer/registered_chain.exe"
    evidence = run([sys.executable, "-B", ROOT / "test/with_postgres.py",
                    sys.executable, "-B", HERE / "test_queue.py", demo, chain_exe,
                    ROOT / "config/postgresql/queue-grants.sql",
                    ROOT / "config/postgresql/queue-chain-grants.sql"], app, env)
    print(evidence.rstrip())

    batch_args = ["deliver_digest", "--job-version", "2", "--batch-job", "--json"]
    from_before = {entry.name: entry.read_bytes() for entry in jobs.iterdir() if entry.is_file()}
    for command in ("make:job", "make:job:preview"):
        refused = json.loads(run([exe, command, *batch_args, "--chain-step"], app, unusable, code=2))
        assert refused["error"]["code"] == "invalid_job_declaration"
    assert {entry.name: entry.read_bytes() for entry in jobs.iterdir() if entry.is_file()} == from_before
    preview = json.loads(run([exe, "make:job:preview", *batch_args], work, unusable))["data"]
    created = json.loads(run([exe, "make:job", *batch_args], app, unusable))["data"]
    assert created == {key: value for key, value in preview.items() if key != "source"}
    assert (app / preview["path"]).read_bytes() == preview["source"].encode()
    assert inspect() == compiled

    module = "Job_deliver_digest_v2"
    dune.write_text(dune.read_text().replace("(modules app_jobs job_refresh_bookmarks_v3 job_index_bookmarks_v1)",
        "(modules app_jobs job_refresh_bookmarks_v3 job_index_bookmarks_v1 job_deliver_digest_v2)"))
    registry.write_text(registry.read_text().replace("Declare Job_index_bookmarks_v1.job]",
        f"Declare Job_index_bookmarks_v1.job; Declare {module}.job]").replace(
        "then Done else Retry)]", f"then Done else Retry); Queue_bootstrap.bind {module}.job (fun _ _ -> Done)]"))
    with dune.open("a") as stanzas:
        stanzas.write("""
(executable
 (name batch_contract_fixture)
 (modules batch_contract_fixture)
 (libraries app_jobs framework-queue.producer))
""")
    (jobs / "batch_contract_fixture.ml").write_text("""
module P = Queue_producer.Job_batch
module Batch = Job_deliver_digest_v2
let () =
  let registry = Result.get_ok App_jobs.registry in
  let step = P.Step (Batch.job, Batch.Run) in
  assert (Result.is_ok (P.plan registry ~members:[step;step] ~on_success:step ~on_failure:step ()));
  assert (Result.is_ok (P.plan registry ~members:(List.init 8 (fun _ -> step)) ()));
  assert (Result.is_error (P.plan registry ~members:[step] ()));
  assert (Result.is_error (P.plan registry ~members:(List.init 9 (fun _ -> step)) ()));
  let standalone = P.Step (Job_refresh_bookmarks_v3.job, Job_refresh_bookmarks_v3.Run) in
  let chain = P.Step (Job_index_bookmarks_v1.job, Job_index_bookmarks_v1.Run) in
  assert (Result.is_error (P.plan registry ~members:[step;standalone] ()));
  assert (Result.is_error (P.plan registry ~members:[step;step] ~on_failure:chain ()))
""")
    build("bootstrap/main.exe", "app/jobs/batch_contract_fixture.exe", package + ".install", "@runtest")
    run([app / "_build/default/app/jobs/batch_contract_fixture.exe"], work, unusable)
    installed_batch = work / "batch-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", installed_batch, package], app, env)
    installed_exe = installed_batch / "bin" / package
    manifest = json.loads(run([installed_exe, "inspect", "--json"], work, unusable))
    schema = json.loads(run([installed_exe, "schema", "inspect-output-v18", "--json"], work, unusable))
    assert DiscoverySchema(schema["data"]["document"]).accepts(manifest)
    assert schema["data"]["document"] == json.loads((ROOT / "docs/inspect-output-v18.schema.json").read_text())
    assert manifest["data"]["manifest_version"] == 18
    assert manifest["data"]["routes"] == compiled["routes"]
    assert manifest["data"]["commands"] == compiled["commands"]
    declarations = {job["name"]: job for job in manifest["data"]["jobs"]}
    assert declarations["index_bookmarks"]["chain_step"] is True
    assert declarations["refresh_bookmarks"]["batch"] == declarations["index_bookmarks"]["batch"] == {"kind": "none"}
    assert declarations["deliver_digest"]["batch"]["roles"] == ["member", "success_callback", "failure_callback"]
    assert declarations["deliver_digest"]["batch"]["callbacks"]["cancellation"] == "suppress"
    assert declarations["deliver_digest"]["batch"]["callbacks"]["unconfigured"] == "no_job_reserved"
    print("Installed batch generation, typed plans and v18 discovery verified without database access.")

    for name in ("finish_bookmarks", "record_bookmark_failure"):
        args = [name, "--job-version", "1", "--chain-step", "--json"]
        preview = json.loads(run([exe, "make:job:preview", *args], work, unusable))["data"]
        made = json.loads(run([exe, "make:job", *args], app, unusable))["data"]
        assert made == {key: value for key, value in preview.items() if key != "source"}
        assert (app / made["path"]).read_bytes() == preview["source"].encode()
    assert inspect() == manifest["data"]
    dune.write_text(dune.read_text().replace("job_index_bookmarks_v1 job_deliver_digest_v2)",
        "job_index_bookmarks_v1 job_deliver_digest_v2 job_finish_bookmarks_v1 job_record_bookmark_failure_v1)"))
    registry.write_text(registry.read_text().replace("Declare Job_deliver_digest_v2.job]",
        "Declare Job_deliver_digest_v2.job; Declare Job_finish_bookmarks_v1.job; "
        "Declare Job_record_bookmark_failure_v1.job]").replace(
        "Job_deliver_digest_v2.job (fun _ _ -> Done)]",
        "Job_deliver_digest_v2.job (fun _ _ -> Done); "
        "Queue_bootstrap.bind Job_finish_bookmarks_v1.job (fun ctx Job_finish_bookmarks_v1.Run -> "
        "if Queue_bootstrap.record_receipt ctx then Done else Retry); "
        "Queue_bootstrap.bind Job_record_bookmark_failure_v1.job (fun ctx Job_record_bookmark_failure_v1.Run -> "
        "if Queue_bootstrap.record_receipt ctx then Done else Retry)]"))
    plans = app / "bootstrap/chain_catalog.ml"
    generated = plans.read_text()
    assert generated.count("let registrations _ = Ok []") == 1
    plans.write_text(generated.replace("let registrations _ = Ok []", """let registrations jobs =
  let module C = Queue_producer.Chain in
  let step = C.Step (Job_index_bookmarks_v1.job, Job_index_bookmarks_v1.Run) in
  let on_success = C.Step (Job_finish_bookmarks_v1.job, Job_finish_bookmarks_v1.Run) in
  let on_failure = C.Step (Job_record_bookmark_failure_v1.job, Job_record_bookmark_failure_v1.Run) in
  Result.bind (C.plan_with_callbacks jobs ~on_success ~on_failure [step;step]) (fun plan ->
    Result.map (fun entry -> [entry]) (C.Catalog.register ~name:"bookmarks.refresh" ~version:2 plan))
"""))
    callback_scope = app / "callback_consumer"
    callback_scope.mkdir()
    for source in [HERE / "registered_callbacks.ml", *fixture_sources[1:],
                   ROOT / "database/migrations/m20261204020000_create_queue_storage.ml",
                   ROOT / "database/migrations/m20261204020001_create_work_items.ml"]:
        shutil.copyfile(source, callback_scope / source.name)
    (callback_scope / "dune").write_text("""(executable
 (name registered_callbacks)
 (libraries app_jobs chain_catalog framework-db framework-migrate framework-queue.declaration
   framework-queue.bootstrap framework-queue.producer framework-queue.worker
   framework-queue.storage eio_main caqti-eio))
""")
    build("callback_consumer/registered_callbacks.exe", "bootstrap/main.exe", package + ".install", "@runtest")
    installed_callbacks = work / "callback-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", installed_callbacks, package], app, env)
    callback_inspect = installed_callbacks / "bin" / package
    linked = json.loads(run([callback_inspect, "inspect", "--json"], work, unusable))
    contract = json.loads(run([callback_inspect, "schema", "inspect-output-v19", "--json"], work, unusable))
    assert contract["data"]["document"] == json.loads((ROOT / "docs/inspect-output-v19.schema.json").read_text())
    assert DiscoverySchema(contract["data"]["document"]).accepts(linked)
    assert linked["data"]["manifest_version"] == 19
    assert linked["data"]["routes"] == manifest["data"]["routes"]
    assert linked["data"]["commands"] == manifest["data"]["commands"]
    assert linked["data"]["chains"] == [{
        "name": "bookmarks.refresh", "version": 2,
        "steps": [{"name": "index_bookmarks", "version": 1}] * 2,
        "on_success": {"name": "finish_bookmarks", "version": 1},
        "on_failure": {"name": "record_bookmark_failure", "version": 1},
    }]
    queue_data = Path(env["PATH"].split(os.pathsep)[0]).parent / "share" / "framework-queue"
    callback_exe = app / "_build/default/callback_consumer/registered_callbacks.exe"
    evidence = run([sys.executable, "-B", ROOT / "test/with_postgres.py",
                    sys.executable, "-B", HERE / "test_registered_callbacks.py", callback_exe,
                    queue_data / "examples/queue-grants.sql", queue_data / "queue-chain-grants.sql"], app, env)
    print(evidence.rstrip())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True, choices=("dev", "release"))
    installed(parser.parse_args().profile, qualify=qualify_job)
