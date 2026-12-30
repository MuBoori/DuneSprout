"""Build and run an external consumer against a freshly staged queue package."""
import argparse
import os
from shutil import copyfile
from pathlib import Path
import subprocess
import tempfile


def run(args, cwd, env):
    subprocess.run(args, cwd=cwd, env=env, check=True, timeout=180)


def copy_scenario(root, app, directory, source, shared_sources):
    target = app / directory
    target.mkdir()
    for path in (*shared_sources, source):
        copyfile(root / path, target / Path(path).name)
    name = Path(source).stem
    app_libs = {"job_batch": "batch_example framework-queue.batch_submission",
                "chain": "chain_example framework-queue.chain_submission"}[directory]
    (target / "dune").write_text(f"""(executable
 (name {name})
 (modes native byte)
 (modules {name} work_item_repository demo_work_effect demo_work_tables
          m20261204020000_create_queue_storage m20261204020001_create_work_items)
 (libraries {app_libs} framework-core framework-db framework-migrate framework-queue.declaration
  framework-queue.lifecycle framework-queue.bootstrap framework-queue.storage
  framework-queue.producer framework-queue.worker framework-queue.maintenance eio_main caqti-eio))
""")
    return Path(directory) / name


def verify_authority(app, stage, env):
    source = app / "ordinary.ml"
    checker = stage / "bin/framework-policy"
    explicit = ("framework-queue.declaration,framework-queue.producer,framework-queue.worker,"
                "framework-queue.dispatch,framework-queue.maintenance,framework-queue.storage,"
                "framework-queue.testing,framework-queue.submission_internal,framework-queue.submission,framework-queue.batch_submission,"
                "framework-queue.chain_submission")
    for compiler in ("ocamlc", "ocamlopt"):
        command = ["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", "-package"]
        # Match Dune's implicit_transitive_deps=false visibility. The shared
        # abstract type is available for type checking, its issuer is hidden.
        facade = stage / "lib/framework-queue/submission"
        internal = stage / "lib/framework-queue/submission_internal"
        source.write_text("module Alias = Queue_submission_capability\nlet issue = Alias.issue")
        hidden = subprocess.run([compiler, "-nocwd", "-I", str(facade), "-H", str(internal),
                                 "-c", str(source)], cwd=app, env=env, text=True, capture_output=True)
        assert hidden.returncode != 0 and "Unbound module Queue_submission_capability" in hidden.stderr
        for usage, package, diagnostic in [
            ("let forged : bool Queue_submission.submitter = fun _ -> Queue_submission.Accepted",
             "framework-queue.submission", "Queue_submission.submitter"),
            ("let call (s : int Queue_submission.submitter) = Queue_submission.submit s ~operation_id:\"\" true ~delay_ms:0L",
             "framework-queue.submission", "int"),
            ('let bad cap = Queue_chain_submission.submit ~trace:"raw" cap', explicit, "Trace_id.t"),
            ("let bad cap (id:Queue_declaration.Batch_key.id) = Queue_chain_submission.submit cap id",
             explicit, "Chain_key.id"),
            ("let bad (cap:Queue_chain_submission.submitter) = Queue_chain_submission.Routed.submit cap",
             explicit, "Queue_chain_submission.Routed.submitter"),
            ("let bad (cap:Queue_batch_submission.submitter) = Queue_chain_submission.submit cap",
             explicit, "Queue_chain_submission.submitter"),
            ("let forged : Queue_chain_submission.submitter = fun _ -> Queue_chain_submission.Recorded",
             explicit, "Queue_chain_submission.submitter"),
            ("let mixed cap id (step:Queue_chain_submission.Routed.step) = "
             "Queue_chain_submission.submit cap id ~steps:[step] ()", explicit, "Queue_chain_submission.step"),
            ("let issue = Queue_chain_submission.bind_group", "framework-queue.chain_submission", "Unbound value"),
            ("let fake = Queue_testing.Chain.with_fake", "framework-queue.chain_submission",
             "Unbound module Queue_testing"),
            ('let send cap = Queue_batch_submission.submit ~trace:"raw" cap', explicit, "Trace_id.t"),
            ('let send cap = Queue_batch_submission.submit cap "raw"', explicit, "Batch_key.id"),
            ("let send (cap:Queue_batch_submission.submitter) = Queue_batch_submission.Routed.submit cap",
             explicit, "Queue_batch_submission.Routed.submitter"),
            ("let forged : Queue_batch_submission.submitter = fun _ -> Queue_batch_submission.Recorded",
             explicit, "Queue_batch_submission.submitter"),
            ("let mint = Queue_testing.Job_batch.with_fake", "framework-queue.batch_submission",
             "Unbound module Queue_testing"),
            ("let issue = Queue_submission.issue", "framework-queue.submission", "Unbound value"),
            ("let fake = Queue_testing.with_fake", "framework-queue.submission", "Unbound module Queue_testing"),
            ("let live = Queue_producer.submitter", "framework-queue.submission", "Unbound module Queue_producer"),
            ("let submit = Queue_producer.Chain.submit", "framework-core", "Unbound module Queue_producer"),
            ("let submit = Queue_producer.Job_batch.submit", "framework-core", "Unbound module Queue_producer"),
            ('let bad = Queue_producer.Job_batch.submit_traced ~trace:"untrusted"', explicit, "Trace_id.t"),
            ('let bad = Queue_producer.Job_batch.Routed.enqueue_traced ~trace:"untrusted"', explicit, "Trace_id.t"),
            ('let id : Queue_declaration.Chain_key.id = "raw"', explicit, "Queue_declaration.Chain_key.id"),
            ('let id : Queue_declaration.Batch_key.id = "raw"', explicit, "Queue_declaration.Batch_key.id"),
            ("let forget (p : Queue_producer.Chain.routed_plan) : Queue_producer.Chain.plan = p", explicit, "Queue_producer.Chain.plan"),
            ("let plan : Queue_producer.Chain.plan = []", explicit, "Queue_producer.Chain.plan"),
            ("let forget (p : Queue_producer.Job_batch.routed_plan) : Queue_producer.Job_batch.plan = p", explicit, "Queue_producer.Job_batch.plan"),
            ("let plan : Queue_producer.Job_batch.plan = []", explicit, "Queue_producer.Job_batch.plan"),
            ("let budget : Queue_worker.Budget.t = []", explicit, "Queue_worker.Budget.t"),
            ('let route : Queue_declaration.Queue.t = "anything"', explicit, "Queue_declaration.Queue.t"),
            ("let authority : Queue_producer.Chain.canceller = ()", explicit, "Queue_producer.Chain.canceller"),
            ("let authority : Queue_producer.Job_batch.canceller = ()", explicit, "Queue_producer.Job_batch.canceller"),
            ("let authority : Queue_producer.Job_batch.retirer = ()", explicit, "Queue_producer.Job_batch.retirer"),
        ]:
            source.write_text(usage + "\n")
            refused = subprocess.run([*command, package, "-c", str(source)], cwd=app, env=env,
                                     text=True, capture_output=True, timeout=10)
            if refused.returncode == 0 or diagnostic not in refused.stderr.partition("Error:")[2]:
                raise RuntimeError(f"{compiler} did not reject queue authority: {usage}")
        for usage, forbidden in [
            ("let waiting = true", False),
            ("let send (s : bool Queue_submission.submitter) id = "
             "Queue_submission.submit s ~operation_id:id true ~delay_ms:0L", False),
            ("let send cap id job value = Queue_chain_submission.submit cap id "
             "~steps:[Queue_chain_submission.step job value] ()", False),
            ("let fake = Queue_testing.Chain.Routed.with_fake", True),
            ("let mint = Queue_submission_capability.bind_group", True),
            ("let issue = Queue_producer.Chain.Routed.submitter", True),
            ("let send cap id job value = Queue_batch_submission.submit cap id "
             "~members:[Queue_batch_submission.step job value] ()", False),
            ("let fake = Queue_testing.Job_batch.Routed.with_fake", True),
            ("let mint = Queue_submission_capability.bind_batch", True),
            ("let narrow = Queue_producer.Job_batch.submitter", True),
            ("module Test = Queue_testing\nlet record = Test.with_fake", True),
            ("module Issuer = Queue_submission_capability\nlet mint = Issuer.issue", True),
            ("let narrow = Queue_producer.submitter", True),
            ("let submit = Queue_producer.submit", True),
            ("let bind = Queue_producer.bind_routed", True),
            ("let claim = Queue_worker.claim_one", True),
            ("let retry = Queue_producer.retry_exhausted", True),
            ("let reserve = Queue_storage.Unique.attach", True),
            ("let provision = Queue_worker.Execution_mutex.provision", True),
            ("let provision = Queue_worker.Budget.schema", True),
            ("module Dispatcher = Queue_dispatch\nlet run = Dispatcher.run", True),
            ("let prune = Queue_maintenance.prune", True),
            ("let observe = Queue_maintenance.failed", True),
            ("let submit = Queue_producer.Chain.submit", True),
            ("let submit = Queue_producer.Chain.Routed.submit", True),
            ("let submit = Queue_producer.Job_batch.submit", True),
            ("let submit = Queue_producer.Job_batch.Routed.submit", True),
            ("let submit = Queue_producer.Job_batch.submit_traced", True),
            ("let enqueue = Queue_producer.Job_batch.Routed.enqueue_traced", True),
            ("let status = Queue_producer.Job_batch.status", True),
            ("let cancel = Queue_producer.Chain.cancel", True),
            ("let cancel = Queue_producer.Job_batch.cancel", True),
            ("let retire = Queue_producer.Job_batch.retire", True),
            ("let attach = Queue_storage.Chain.attach", True),
            ("let settle = Queue_storage.Job_batch.settle_member", True),
        ]:
            source.write_text(usage + "\n")
            run([*command, explicit, "-c", str(source)], app, env)
            # The reviewed submission facades ordinary producers name directly.
            checked = subprocess.run([str(checker), "--allow-root", "Queue_submission",
                                      "--allow-root", "Queue_chain_submission",
                                      "--allow-root", "Queue_batch_submission", str(source.with_suffix(".cmt"))],
                                     cwd=app, env=env, text=True, capture_output=True, timeout=10)
            if forbidden:
                if checked.returncode != 1 or "restricted-module" not in checked.stderr:
                    raise RuntimeError(f"Installed policy failed to reject {compiler} authority: {usage}")
            elif checked.returncode:
                raise RuntimeError(checked.stderr)


def copy_queue_fixture(root, app, directory, libraries, extra_sources=()):
    target = app / directory
    target.mkdir()
    for source in (f"test/{directory}/fixture.ml", *extra_sources,
                   "database/migrations/m20261204020000_create_queue_storage.ml",
                   "database/migrations/m20261204020001_create_work_items.ml"):
        copyfile(root / source, target / Path(source).name)
    (target / "dune").write_text(f"""(executable
 (name fixture)
 (modes native byte)
 (libraries {libraries}))
""")
    return Path(directory) / "fixture"


def run_scenarios(root, app, env, profile, scenarios, preflight):
    for _, _, _, grants in scenarios:
        for grant in grants:
            if not grant.is_file():
                raise RuntimeError(f"Installed queue data missing: {grant.name}")
    executables = [*preflight, *(source for source, _, _, _ in scenarios)]
    targets = [str(source.with_suffix(suffix)) for source in executables for suffix in (".exe", ".bc")]
    run(["dune", "build", "--root", str(app), "--profile", profile, "-j", "1", *targets], app, env)
    stubs = [str(Path(env["OCAMLPATH"]) / "stublibs")]
    if switch := env.get("OPAM_SWITCH_PREFIX"):
        stubs.append(str(Path(switch) / "lib/stublibs"))
    if inherited := env.get("CAML_LD_LIBRARY_PATH"):
        stubs.append(inherited)
    env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
    for name in preflight:
        run([str(app / "_build/default" / name.with_suffix(".exe"))], app, env)
        run(["ocamlrun", str(app / "_build/default" / name.with_suffix(".bc"))], app, env)
    for source, test, postgres_options, grants in scenarios:
        for suffix, options in [(".exe", []), (".bc", ["--bytecode"])]:
            binary = app / "_build/default" / source.with_suffix(suffix)
            run(["python3", "-B", str(root / "test/with_postgres.py"), *postgres_options,
                 "python3", "-B", str(root / test), *options, str(binary),
                 *map(str, grants)], app, env)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    profiles = parser.add_mutually_exclusive_group()
    profiles.add_argument("--budget-only", action="store_true")
    profiles.add_argument("--routes-only", action="store_true")
    profiles.add_argument("--routed-chain-only", action="store_true")
    profiles.add_argument("--routed-batch-only", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    with tempfile.TemporaryDirectory(prefix="fw-queue-install-") as tmp:
        stage, app = Path(tmp) / "prefix", Path(tmp) / "consumer"
        app.mkdir()
        run(["dune", "build", "--root", str(root), "--profile", args.profile, "-j", "1",
             "framework-core.install", "framework-db.install", "framework-migrate.install",
             "framework-queue.install", "framework-policy.install"], root, env)
        run(["dune", "install", "--root", str(root), "--profile", args.profile,
             "--prefix", str(stage), "framework-core", "framework-db", "framework-migrate",
             "framework-queue", "framework-policy"], root, env)
        env["OCAMLPATH"] = str(stage / "lib")
        data = stage / "share/framework-queue"
        for relative in ("queue-uniqueness.md", "queue-chains.md", "queue-batches.md", "queue-lease-budgets.md", "queue-named-routing.md"):
            if not (data / relative).is_file():
                raise RuntimeError(f"Installed queue data missing: {relative}")
        for library in ["framework-db", "framework-migrate", "framework-queue.declaration",
                        "framework-queue.discovery", "framework-queue.submission",
                        "framework-queue.submission_internal", "framework-queue.batch_submission", "framework-queue.chain_submission", "framework-queue.testing",
                        "framework-queue.bootstrap", "framework-queue.lifecycle", "framework-queue.storage",
                        "framework-queue.producer", "framework-queue.worker", "framework-queue.dispatch", "framework-queue.maintenance"]:
            resolved = Path(subprocess.check_output(
                ["ocamlfind", "query", library], env=env, cwd=app, text=True).strip()).resolve()
            if not resolved.is_relative_to(stage.resolve()):
                raise RuntimeError(f"{library} resolved outside the installed prefix")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        fake = app / "queue_fake"
        fake.mkdir()
        for name in ("submission_example.ml", "test_fake.ml", "batch_example.ml", "test_batch_fake.ml",
                     "chain_example.ml", "test_chain_fake.ml"):
            copyfile(root / "test/queue_fake" / name, fake / name)
        (fake / "dune").write_text("""(library
 (name submission_example) (modules submission_example) (libraries framework-queue.submission))
(library
 (name batch_example) (modules batch_example) (libraries framework-queue.batch_submission))
(library
 (name chain_example) (modules chain_example) (libraries framework-queue.chain_submission))
(executable
 (name test_chain_fake) (modules test_chain_fake) (modes native byte)
 (libraries chain_example framework-core framework-queue.testing framework-queue.chain_submission
            framework-queue.bootstrap framework-queue.declaration))
(executable
 (name test_batch_fake) (modules test_batch_fake) (modes native byte)
 (libraries batch_example framework-core framework-queue.testing framework-queue.batch_submission
            framework-queue.bootstrap framework-queue.declaration))
(executable
 (name test_fake) (modules test_fake) (modes native byte)
 (libraries submission_example framework-queue.testing framework-queue.submission
            framework-queue.bootstrap framework-queue.declaration))
""")
        fake_test = Path("queue_fake/test_fake")
        batch_fake = Path("queue_fake/test_batch_fake")
        chain_fake = Path("queue_fake/test_chain_fake")
        for library in ("framework-queue.submission", "framework-queue.batch_submission", "framework-queue.chain_submission", "framework-queue.testing"):
            deps = subprocess.check_output(["ocamlfind", "query", "-recursive", "-format", "%p", library],
                                           cwd=app, env=env, text=True).splitlines()
            forbidden = {"framework-db", "framework-queue.producer", "framework-queue.worker", "caqti"}
            if library != "framework-queue.testing":
                forbidden.update({"framework-queue.testing", "framework-queue.bootstrap", "eio"})
            assert not forbidden.intersection(deps), (library, deps)
        budget_fixture = copy_queue_fixture(root, app, "queue_budget", """
            framework-db framework-migrate framework-queue.bootstrap framework-queue.declaration
            framework-queue.worker framework-queue.producer framework-queue.storage eio_main caqti-eio yojson""")
        route_fixture = copy_queue_fixture(root, app, "queue_routes", """
            framework-db framework-core framework-migrate framework-queue.declaration
            framework-queue.bootstrap framework-queue.storage framework-queue.producer
            framework-queue.worker framework-queue.maintenance framework-queue.dispatch framework-queue.submission
            eio eio_main caqti-eio yojson submission_example""")
        budget_scenario = (budget_fixture, "test/queue_budget/test_budget.py", [], (
            data / "examples/queue-grants.sql", data / "queue-budget-cutover.sql",
            data / "queue-lease-budgets-v1.schema.json", data / "queue-chain-cancel-grants.sql",
            data / "queue-batch-cancel-grants.sql", data / "queue-batch-retire-grants.sql"))
        route_scenario = (route_fixture, "test/queue_routes/test_routes.py", ["--fsync", "--owned-tree"], (
            data / "examples/queue-grants.sql", data / "queue-routes-grants.sql",
            data / "queue-unique-grants.sql", data / "queue-budget-cutover.sql",
            data / "queue-named-routing-v1.schema.json", data / "queue-lease-budgets-v2.schema.json",
            data / "queue-lease-budgets-v1.schema.json"))
        routed_chain_fixture = copy_queue_fixture(root, app, "queue_routed_chain", """
            chain_example framework-queue.chain_submission framework-db framework-core framework-migrate framework-queue.declaration
            framework-queue.bootstrap framework-queue.storage framework-queue.producer
            framework-queue.worker framework-queue.maintenance framework-queue.discovery
            eio_main caqti-eio yojson""", ("test/queue_routed_chain/route_ledger.ml",))
        routed_chain_scenario = (routed_chain_fixture, "test/queue_routed_chain/test_routed_chain.py",
                                 ["--fsync", "--owned-tree"], (
            data / "examples/queue-grants.sql", data / "queue-chain-grants.sql",
            data / "queue-chain-cancel-grants.sql", data / "queue-routes-grants.sql",
            data / "queue-chain-routes-grants.sql", data / "queue-chain-routes-cancel-grants.sql",
            data / "queue-budget-cutover.sql", data / "queue-lease-budgets-v3.schema.json", root / "docs/inspect-output-v24.schema.json",
            data / "queue-trace-grants.sql"))
        routed_batch_fixture = copy_queue_fixture(root, app, "queue_routed_batch", """
            batch_example framework-queue.batch_submission framework-db framework-core framework-migrate framework-queue.declaration framework-queue.lifecycle
            framework-queue.bootstrap framework-queue.storage framework-queue.producer
            framework-queue.worker framework-queue.maintenance eio_main caqti-eio yojson""",
            ("test/queue_routed_batch/route_ledger.ml",))
        routed_batch_scenario = (routed_batch_fixture, "test/queue_routed_batch/test_routed_batch.py",
                                 ["--fsync", "--owned-tree"], (
            data / "examples/queue-grants.sql", data / "queue-batch-grants.sql",
            data / "queue-batch-cancel-grants.sql", data / "queue-batch-retire-grants.sql",
            data / "queue-routes-grants.sql", data / "queue-batch-routes-grants.sql",
            data / "queue-batch-routes-cancel-grants.sql",
            data / "queue-budget-cutover.sql", data / "queue-lease-budgets-v4.schema.json", data / "queue-trace-grants.sql"))
        selected = (
            (args.budget_only, budget_scenario), (args.routes_only, route_scenario),
            (args.routed_chain_only, routed_chain_scenario), (args.routed_batch_only, routed_batch_scenario),
        )
        scenario = next((scenario for enabled, scenario in selected if enabled), None)
        if scenario is not None:
            preflight = [fixture for enabled, fixture in (
                (args.routes_only, fake_test), (args.routed_batch_only, batch_fake),
                (args.routed_chain_only, chain_fake)) if enabled]
            run_scenarios(root, app, env, args.profile, [scenario], preflight)
            verify_authority(app, stage, env)
            print(f"{args.profile} installed queue scenario passed in native and bytecode modes")
            return
        shared_sources = [
            "examples/queue/work_item_repository.ml",
            "examples/queue_worker/demo_work_effect.ml",
            "examples/queue/demo_work_tables.ml",
            "examples/queue/demo_work_tables.mli",
            "database/migrations/m20261204020000_create_queue_storage.ml",
            "database/migrations/m20261204020001_create_work_items.ml",
        ]
        for path in (*shared_sources, "test/queue/unique_fixture.ml",
                     "database/migrations/m20261204060000_create_work_retries.ml"):
            copyfile(root / path, app / Path(path).name)
        chain = copy_scenario(root, app, "chain", "test/queue_chain/chain_fixture.ml", shared_sources)
        batch = copy_scenario(root, app, "job_batch", "test/queue_job_batch/batch_fixture.ml", shared_sources)
        (app / "dune").write_text("""(executable
 (name main)
 (modules main)
 (modes native byte)
 (libraries framework-queue.declaration framework-queue.bootstrap framework-queue.lifecycle
            framework-queue.producer framework-queue.worker framework-queue.dispatch framework-queue.maintenance
            framework-queue.discovery framework-db yojson))
(executable
 (name unique_fixture)
 (modes native byte)
 (modules unique_fixture work_item_repository demo_work_effect demo_work_tables
  m20261204020000_create_queue_storage m20261204020001_create_work_items m20261204060000_create_work_retries)
 (libraries framework-db framework-migrate framework-queue.declaration
  framework-queue.lifecycle framework-queue.bootstrap framework-queue.storage framework-queue.producer
  framework-queue.worker eio_main caqti-eio))
""")
        (app / "main.ml").write_text("""module D = Queue_declaration
module B = Queue_bootstrap
module L = Queue_lifecycle
let checked = function Ok x -> x | Error _ -> failwith "invalid queue contract"
let () =
  let codec = checked (D.Codec.enum [true, "yes"; false, "no"] ~equal:Bool.equal) in
  let job = checked (D.declare ~name:"consumer.test" ~version:1 ~codec) in
  let scheduled = checked (D.declare_exclusive_job ~slot:1 ~name:"consumer.scheduled" ~version:1 ~codec) in
  assert (D.execution_slot job = None && D.execution_slot scheduled = Some 1);
  assert (Queue_worker.Execution_mutex.provision job = Error D.Invalid_declaration);
  ignore (checked (Queue_worker.Execution_mutex.provision scheduled));
  let registry = checked (B.registry [B.Declare job] [B.bind job (fun _ _ -> B.Done)]) in
  assert (B.registered_jobs registry = ["consumer.test", 1]);
  let unique_scope = checked (D.Uniqueness_scope.make "internal-label") in
  let unique_job = checked (D.declare_unique_job ~name:"consumer.unique" ~version:1 ~codec
    ~scope:(fun _ -> unique_scope)) in
  let mixed = [B.Declare job; B.Declare unique_job] in
  assert (Queue_discovery.inspect_version ~baseline:7 mixed = 16);
  (match Queue_discovery.entries mixed with
   | [first; second] ->
       let equal = Yojson.Basic.equal in
       let policy = Yojson.Basic.Util.member "uniqueness" in
       assert (equal (policy first) (`Assoc ["kind", `String "none"]));
       assert (equal (policy second)
         (`Assoc ["kind", `String "active_scope";
                  "partition", `List [`String "job_name"; `String "version"; `String "scope"];
                  "release", `String "terminal_settlement"]))
   | _ -> failwith "invalid queue discovery");
  assert (Queue_producer.valid_request ~operation_id:(String.make 32 'a') ~delay_ms:0L);
  ignore (checked (Queue_dispatch.limits ~slots:4 ~max_jobs:1000 ()));
  assert (Result.is_error (Queue_dispatch.limits ~slots:5 ()));
  assert (Queue_maintenance.valid_limit 1 && not (Queue_maintenance.valid_limit 33));
  assert (Result.is_ok (Queue_maintenance.failed_request ~limit:1 ()));
  assert (Queue_maintenance.failed_request ~before:0L ~limit:1 () = Error `Invalid_before);
  let handler = Queue_worker.Register (job, fun _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ -> Ok (fun () -> Ok ())) in
  (match handler with Queue_worker.Register (declared, _) -> assert (D.name declared = "consumer.test"));
  let now = checked (Framework_db.Db_time.of_epoch_ms 0L) in
  let queued = checked (L.waiting ~floor:now ~available:now) in
  match checked (L.claim ~now queued) with
  | L.Claimed (state, L.First) -> assert (L.restore (L.store state) = Ok state)
  | _ -> failwith "first claim missing"
""")
        examples = data / "examples"
        scenarios = [budget_scenario, route_scenario, routed_chain_scenario, routed_batch_scenario,
            (Path("unique_fixture"), "test/queue/test_uniqueness.py", [], (
                examples / "queue-grants.sql", examples / "queue-retry-grants.sql",
                data / "queue-unique-grants.sql", data / "queue-unique-retry-grants.sql")),
            (chain, "test/queue_chain/test_chain.py", ["--fsync"], (
                examples / "queue-grants.sql", data / "queue-chain-grants.sql",
                data / "queue-chain-cancel-grants.sql")),
            (chain, "test/queue_chain/test_chain_trace.py", ["--fsync"], (
                examples / "queue-grants.sql", data / "queue-chain-grants.sql",
                data / "queue-chain-cancel-grants.sql", data / "queue-trace-grants.sql")),
            (batch, "test/queue_job_batch/test_job_batch.py", ["--fsync"], (
                examples / "queue-grants.sql", data / "queue-batch-grants.sql",
                data / "queue-batch-cancel-grants.sql", data / "queue-batch-retire-grants.sql", data / "queue-trace-grants.sql")),
        ]
        run_scenarios(root, app, env, args.profile, scenarios, [Path("main"), fake_test, batch_fake, chain_fake])
        verify_authority(app, stage, env)
    print(f"{args.profile} installed queue consumer passed in native and bytecode modes")


if __name__ == "__main__":
    main()
