"""Inspect standalone, ordered chain and independent batch job declarations in an installed starter."""

import argparse
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
sys.path.insert(0, str(ROOT / "test/application_skeleton"))
from discovery_schema import DiscoverySchema
from test_generator import installed, qualify_catalog, repin, run


JOBS = """module D = Queue_declaration
module B = Queue_bootstrap
let checked = Result.get_ok
let codec = checked (D.Codec.enum [(), "admitted"] ~equal:( = ))
let priority = checked (D.Queue.make "priority")
let named = checked (D.declare_routed_job ~name:"app.named" ~version:65535
  ~codec ~default:priority ~allow:[D.Queue.default] ())
let batch = checked (D.declare_batch_job ~name:"app.batch" ~version:1 ~codec)
let compile job = B.bind job (fun _ () -> failwith "inspection ran the job")

let () =
  let legacy = Job_legacy_default_v3.job in
  let routed = Job_routed_default_v3.job in
  assert (D.routing legacy = None);
  assert (D.Storage.(decode_version (version legacy) = Some (Ordinary, 3)));
  assert (D.Storage.(decode_version (version routed) = Some (Routed, 3)));
  match D.routing routed with
  | Some route -> assert (route.default = D.Queue.default && route.allowed = [D.Queue.default])
  | None -> failwith "explicit default lost its routed declaration"

let declarations =
  [B.Declare named; B.Declare batch; B.Declare Job_legacy_default_v3.job;
   B.Declare Job_routed_default_v3.job; B.Declare Job_routed_fanout_v65535.job]

let bindings =
  [compile named; compile batch;
   B.bind Job_legacy_default_v3.job (fun _ Job_legacy_default_v3.Run -> failwith "inspection ran the job");
   B.bind Job_routed_default_v3.job (fun _ Job_routed_default_v3.Run -> failwith "inspection ran the job");
   B.bind Job_routed_fanout_v65535.job (fun _ Job_routed_fanout_v65535.Run -> failwith "inspection ran the job")]
"""


CHAIN_JOBS = """let ordinary_step = checked (D.declare_chain_job ~name:"fixture.ordinary_step"
  ~version:3 ~codec)
let default_queue = D.Queue.default
let routed_step = Job_routed_chain_v5.job
let routed_payload = Job_routed_chain_v5.Run
let () =
  let physical = D.Storage.version routed_step in
  assert (D.Storage.decode_routed_chain_version physical = Some 5);
  assert (D.Storage.decode_version physical = None)

let reject_dispatch _ _ =
  print_endline "inspection unexpectedly invoked a chain handler";
  failwith "inspection ran a chain handler"

let declarations = declarations @ [B.Declare ordinary_step; B.Declare routed_step]
let bindings = bindings @ [B.bind ordinary_step reject_dispatch; B.bind routed_step reject_dispatch]
"""

REGISTRY = "let registry = B.registry declarations bindings\n"

BATCH_JOB = """let batch_notice = Job_batch_notice_v65535.job
let batch_payload = Job_batch_notice_v65535.Run
let () =
  assert (D.batch_job batch_notice);
  assert (D.Storage.version batch_notice = 262140L)
let declarations = B.Declare batch_notice :: declarations
let bindings = B.bind batch_notice reject_dispatch :: bindings
"""

BATCH_PLAN = """let registrations supplied_jobs =
  let module R = Queue_producer.Job_batch.Routed in
  let open App_jobs in
  let member = R.step batch_notice batch_payload in
  let override = R.step ~destination:default_queue batch_notice batch_payload in
  let plan = checked (R.plan supplied_jobs ~members:[member; override] ~on_success:override ()) in
  let description = R.describe plan in
  assert (List.map (fun (item : R.member) -> item.queue) description.members = [priority; default_queue]);
  assert (Option.map (fun (item : R.member) -> item.queue) description.success = Some default_queue);
  registrations supplied_jobs
"""


CHAIN_REGISTRATIONS = """let registrations jobs =
  let module C = Queue_producer.Chain in
  let open App_jobs in
  let ( let* ) = Result.bind in
  let ordinary = C.Step (ordinary_step, ()) in
  let routed = C.Routed.step routed_step routed_payload in
  let override = C.Routed.step ~destination:priority routed_step routed_payload in
  let* plain = C.plan_with_callbacks jobs ~on_success:ordinary [ordinary; ordinary] in
  let* named = C.Routed.plan jobs ~default:default_queue ~on_success:override
    ~on_failure:routed [routed; override] in
  let* last = C.Catalog.register ~name:"fixture.sequence" ~version:3 plain in
  let* middle = C.Catalog.register_routed ~name:"fixture.sequence" ~version:2 named in
  let* first_version = C.Catalog.register ~name:"fixture.sequence" ~version:1 plain in
  let* first_name = C.Catalog.register_routed ~name:"fixture.before" ~version:7 named in
  Ok [last; middle; first_version; first_name]
"""


def scaffold(app, exe, safe):
    plans = (
        ("legacy_default", "3", ()),
        ("routed_default", "3", ("--queue", "default")),
        ("routed_fanout", "65535", ("--queue", "priority", "--allow-queue", "mail", "--allow-queue", "bulk")),
        ("routed_chain", "5", ("--routed-chain-step", "--queue", "priority", "--allow-queue", "default")),
        ("batch_notice", "65535", ("--routed-batch-job", "--queue", "priority", "--allow-queue", "default")),
    )
    contract = json.loads(run([exe, "schema", "make-job-output-v1", "--json"], app, safe))["data"]["document"]
    assert contract == json.loads((ROOT / "docs/make-job-output-v1.schema.json").read_text())
    shape = DiscoverySchema(contract)
    jobs = app / "app/jobs"
    original = {path: path.read_bytes() for path in jobs.iterdir()}
    modules = []
    with tempfile.TemporaryDirectory(prefix="fw-routing-preview-") as empty:
        directory = Path(empty)
        directory.chmod(0o500)
        try:
            for name, version, flags in plans:
                args = [name, "--job-version", version, *flags, "--json"]
                preview = json.loads(run([exe, "make:job:preview", *args], directory, safe))
                assert shape.accepts(preview)
                reviewed = preview["data"]
                source_file = app / f"app/jobs/job_{name}_v{version}.ml"
                assert app / reviewed["path"] == source_file and not source_file.exists()
                made = json.loads(run([exe, "make:job", *args], app, safe))
                assert shape.accepts(made)
                assert made["data"] == {key: value for key, value in reviewed.items() if key != "source"}
                assert source_file.read_bytes() == reviewed["source"].encode()
                assert not any(word in reviewed["source"] for word in (
                    "Queue_worker", "Queue_producer", "FRAMEWORK_", "Postgres", "Migration"))
                modules.append(source_file)
            for command in ("make:job:preview", "make:job"):
                for flags in (("--allow-queue", "mail"), ("--queue", "priority", "--batch-job"),
                              ("--queue", "priority", "--chain-step"), ("--routed-chain-step",),
                              ("--routed-chain-step", "--queue", "priority", "--chain-step"),
                              ("--routed-chain-step", "--queue", "priority", "--batch-job"),
                              ("--routed-batch-job",), ("--routed-batch-job", "--allow-queue", "default"),
                              ("--routed-batch-job", "--queue", "priority", "--chain-step"),
                              ("--routed-batch-job", "--queue", "priority", "--batch-job"),
                              ("--routed-batch-job", "--queue", "priority", "--routed-chain-step")):
                    invalid = json.loads(run([exe, command, "denied_notification", "--job-version", "1",
                                              *flags, "--json"], app, safe, code=2))
                    assert shape.accepts(invalid) and invalid["error"]["code"] == "invalid_job_declaration"
            assert not list(directory.iterdir())
        finally:
            directory.chmod(0o700)
    assert {path: path.read_bytes() for path in jobs.iterdir() if path not in modules} == original
    return [path.stem for path in modules]


def qualify_batch(app, env, safe, profile, build, exe, package, chain_report):
    jobs = app / "app/jobs/app_jobs.ml"
    jobs.write_text(JOBS + CHAIN_JOBS + BATCH_JOB + REGISTRY)
    catalog = app / "bootstrap/chain_catalog.ml"
    catalog.write_text(catalog.read_text() + "\n" + BATCH_PLAN)
    run([*build, package + ".install"], app, env)
    prefix = app.parent / "routed-batch-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", prefix, package], app, env)
    installed_app = prefix / "bin" / package
    with tempfile.TemporaryDirectory(prefix="fw-batch-inspect-") as empty:
        directory = Path(empty)
        directory.chmod(0o500)
        try:
            report = run([installed_app, "inspect", "--json"], directory, safe)
            assert run([exe, "inspect", "--json"], directory, safe) == report
            record = json.loads(report)
            expected = deepcopy(json.loads(chain_report))
            previous = expected["data"]
            ordinary_batch = next(row for row in previous["jobs"] if row["name"] == "app.batch")
            # Generated declaration uses the fixed placeholder payload and existing batch policy.
            added = dict(ordinary_batch, name="batch_notice", version=65535,
                         payload={"kind": "enum", "codes": ["run"], "max_bytes": 32},
                         route={"driver": "postgresql", "queue": "priority",
                                "destinations": ["default", "priority"]})
            previous["jobs"].append(added)
            previous["jobs"].sort(key=lambda job: (job["name"], job["version"]))
            previous["manifest_version"] = 25
            assert record == expected
            contract = json.loads(run([installed_app, "schema", "inspect-output-v25", "--json"],
                                      directory, safe))["data"]
            reviewed = json.loads((ROOT / "docs/inspect-output-v25.schema.json").read_text())
            assert contract == {"contract": "inspect-output-v25", "document": reviewed}
            schema = DiscoverySchema(reviewed)
            assert schema.accepts(record)
            earlier = json.loads((ROOT / "docs/inspect-output-v24.schema.json").read_text())
            assert not DiscoverySchema(earlier).accepts(record)
            added["chain_step"] = True
            assert not schema.accepts(expected)
            assert not list(directory.iterdir())
        finally:
            directory.chmod(0o700)
    qualify_catalog(installed_app, safe, inspect_contract="inspect-output-v25")
    print("Installed inspect v25 exposed the named batch declaration alongside unchanged chain plans.")


def qualify_chains(app, env, safe, profile, build, exe, package, ordinary_report, earlier):
    jobs = app / "app/jobs/app_jobs.ml"
    catalog = app / "bootstrap/chain_catalog.ml"
    prior_jobs = jobs.read_bytes()
    prior_catalog = catalog.read_text()
    empty_registration = "let registrations _ = Ok []\n"
    assert prior_catalog.count(empty_registration) == 1
    jobs.write_text(JOBS + CHAIN_JOBS + REGISTRY)
    catalog.write_text(prior_catalog.replace(empty_registration, CHAIN_REGISTRATIONS))
    run([*build, package + ".install"], app, env)
    prefix = app.parent / "routed-chain-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", prefix, package], app, env)
    installed_app = prefix / "bin" / package

    with tempfile.TemporaryDirectory(prefix="fw-routed-chain-inspect-") as empty:
        directory = Path(empty)
        directory.chmod(0o500)
        try:
            def inspect(executable):
                result = subprocess.run([executable, "inspect", "--json"], cwd=directory, env=safe,
                                        text=True, capture_output=True, timeout=10)
                assert (result.returncode, result.stderr) == (0, ""), result
                assert result.stdout.count("\n") == 1
                return result.stdout

            deployed = inspect(installed_app)
            assert inspect(exe) == deployed
            record = json.loads(deployed)
            manifest = record["data"]
            assert manifest["manifest_version"] == 24
            previous = json.loads(earlier)["data"]
            for field in ("application", "routes", "migrations", "commands", "events"):
                assert manifest[field] == previous[field]
            inspector, = (entry for entry in manifest["commands"] if entry["name"] == "inspect")
            assert inspector == {"name": "inspect", "effect": "offline_read", "json_output": True, "variants": []}
            for prior_job in previous["jobs"]:
                assert prior_job in manifest["jobs"]

            ordinary = {"name": "fixture.ordinary_step", "version": 3}
            default = {"name": "routed_chain", "version": 5, "queue": "default"}
            priority = dict(default, queue="priority")
            plain = {"name": "fixture.sequence", "steps": [ordinary, ordinary], "on_success": ordinary}
            named = {"steps": [default, priority], "default_queue": "default",
                     "on_success": priority, "on_failure": default}
            assert manifest["chains"] == [
                dict(named, name="fixture.before", version=7), dict(plain, version=1),
                dict(named, name="fixture.sequence", version=2), dict(plain, version=3),
            ]

            schemas = {}
            for version in (7, 23, 24):
                selector = f"inspect-output-v{version}"
                embedded = json.loads(run([installed_app, "schema", selector, "--json"], directory, safe))["data"]
                reviewed = json.loads((ROOT / "docs" / f"{selector}.schema.json").read_text())
                assert embedded == {"contract": selector, "document": reviewed}
                schemas[version] = DiscoverySchema(reviewed)
            assert schemas[7].accepts(json.loads(ordinary_report))
            assert schemas[23].accepts(json.loads(earlier))
            assert schemas[24].accepts(record)
            assert not schemas[23].accepts(record)
            invalid = deepcopy(record)
            invalid["data"]["chains"][0]["steps"][0]["queue"] = "priority\n"
            assert not schemas[24].accepts(invalid)
            assert not list(directory.iterdir())
        finally:
            directory.chmod(0o700)

    qualify_catalog(installed_app, safe, inspect_contract="inspect-output-v24")
    qualify_batch(app, env, safe, profile, build, exe, package, deployed)
    jobs.write_bytes(prior_jobs)
    catalog.write_text(prior_catalog)
    run([*build, "bootstrap/main.exe"], app, env)
    assert run([exe, "inspect", "--json"], app, safe) == earlier
    print("Installed inspect v24 verified globally ordered mixed chains and earlier contract compatibility.")


def qualify(app, env, profile):
    source = app / "app/jobs/app_jobs.ml"
    original = source.read_bytes()
    dune = source.with_name("dune")
    original_dune = dune.read_text()
    build = ["dune", "build", "--profile", profile, "-j", "1"]
    exe = app / "_build/default/bootstrap/main.exe"
    package = "app-" + app.name
    safe = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
                FRAMEWORK_MIGRATION_DATABASE_URL="invalid", FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL="invalid",
                FRAMEWORK_QUEUE_WORKER_DATABASE_URL="invalid")
    run([*build, package + ".install"], app, env)
    ordinary = run([exe, "inspect", "--json"], app, safe)
    assert json.loads(ordinary)["data"]["manifest_version"] == 7
    ordinary_prefix = app.parent / "ordinary-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", ordinary_prefix, package], app, env)
    installed_ordinary = ordinary_prefix / "bin" / package
    assert run([installed_ordinary, "inspect", "--json"], app, safe) == ordinary
    qualify_catalog(installed_ordinary, safe)

    modules = scaffold(app, installed_ordinary, safe)
    run([*build, "bootstrap/main.exe"], app, env)
    assert run([exe, "inspect", "--json"], app, safe) == ordinary
    assert original_dune.count("(modules app_jobs)") == 1
    dune.write_text(original_dune.replace("(modules app_jobs)", f"(modules app_jobs {' '.join(modules)})"))
    # app/jobs/dune is a pinned build input: record the reviewed registration.
    repin(app)
    source.write_text(JOBS + "\nlet registry = B.registry declarations bindings\n")
    run([*build, package + ".install"], app, env)
    prefix = app.parent / "deployment"
    run(["dune", "install", "--profile", profile, "--prefix", prefix, package], app, env)
    installed_app = prefix / "bin" / package
    with tempfile.TemporaryDirectory(prefix="fw-routing-inspect-") as empty:
        directory = Path(empty)
        directory.chmod(0o500)
        try:
            generated = run([exe, "inspect", "--json"], directory, safe)
            deployed = run([installed_app, "inspect", "--json"], directory, safe)
            assert generated == deployed
            record = json.loads(deployed)
            manifest = record["data"]
            assert manifest["manifest_version"] == 23
            assert [(job["name"], job["version"]) for job in manifest["jobs"]] == [
                ("app.batch", 1), ("app.named", 65535), ("legacy_default", 3),
                ("routed_default", 3), ("routed_fanout", 65535)]
            batch, named, legacy, routed, fanout = manifest["jobs"]
            assert batch["batch"]["kind"] == "independent"
            assert batch["route"] == legacy["route"] == {"driver": "postgresql", "queue": "default"}
            assert named["route"] == {"driver": "postgresql", "queue": "priority",
                                      "destinations": ["default", "priority"]}
            assert routed["route"] == {"driver": "postgresql", "queue": "default", "destinations": ["default"]}
            assert fanout["route"] == {"driver": "postgresql", "queue": "priority",
                                       "destinations": ["bulk", "mail", "priority"]}
            contract = json.loads(run([installed_app, "schema", "inspect-output-v23", "--json"],
                                      directory, safe))["data"]["document"]
            assert contract == json.loads((ROOT / "docs/inspect-output-v23.schema.json").read_text())
            shape = DiscoverySchema(contract)
            assert shape.accepts(record)
            invalid = deepcopy(record)
            invalid["data"]["jobs"][1]["route"]["destinations"] = ["priority"] * 2
            assert not shape.accepts(invalid)
            assert not list(directory.iterdir())
        finally:
            directory.chmod(0o700)
    qualify_catalog(installed_app, safe, inspect_contract="inspect-output-v23")
    qualify_chains(app, env, safe, profile, build, exe, package, ordinary, deployed)
    source.write_bytes(original)
    dune.write_text(original_dune)
    repin(app)
    run([*build, "bootstrap/main.exe"], app, env)
    assert run([exe, "inspect", "--json"], app, safe) == ordinary


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release")
    options = parser.parse_args()
    installed(options.profile, qualify=qualify, jobs=1)
