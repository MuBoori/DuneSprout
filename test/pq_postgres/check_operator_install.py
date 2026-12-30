"""Compile and execute external consumers of the separately installed connector."""
import argparse
import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev","release"], required=True)
    parser.add_argument("--wal-listener", action="store_true",
                        help="Qualify the separately installed listening service on the owned PG19 pair")
    parser.add_argument("--wal-startup", action="store_true",
                        help="Qualify the separate installed WAL startup command")
    parser.add_argument("--floor-store", action="store_true",
                        help="Run installed durable floor consumers against an owned private cluster")
    parser.add_argument("--jobs", type=int, choices=range(1, 4), default=2)
    parser.add_argument("--private-pair-binding", action="store_true",
                        help="Run installed binding-store consumers against owned private PostgreSQL")
    for arg in ("pg-bindir", "openssl-prefix", "server-openssl-prefix"):
        parser.add_argument("--"+arg, type=Path)
    parser.add_argument("--measure-replay", action="store_true", help="Measure durable writes on the owned PostgreSQL pair")
    args = parser.parse_args()
    measure_replay = args.measure_replay
    profile = args.profile
    floor_store = args.floor_store
    private_pair_binding = args.private_pair_binding
    jobs = str(args.jobs)
    wal_listener = args.wal_listener
    wal_startup = args.wal_startup or wal_listener

    routing = (args.pg_bindir, args.openssl_prefix, args.server_openssl_prefix)
    if wal_listener and (not all(routing) or measure_replay):
        parser.error("--wal-listener requires all three routing paths and its own qualification run")
    if (any(routing) or measure_replay) and not all(routing):
        parser.error("Provide all three routing toolchain paths")
    root = Path(__file__).resolve().parents[2]
    # Keep the private-module metadata build under the source root for Dune 3.25.
    with (tempfile.TemporaryDirectory(prefix="fw-pq-installed-", dir="/tmp") as scratch,
          tempfile.TemporaryDirectory(prefix=".fw-pq-operator-build-", dir=root) as build):
        work = Path(scratch).resolve()
        stage = work/"stage"
        env = dict(os.environ, OCAMLPATH=str(stage/"lib")+(":"+os.environ["OCAMLPATH"] if os.environ.get("OCAMLPATH") else ""))

        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)

        def run(argv, cwd=work, diagnostic=None, *, timeout=180):
            result = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
            if (diagnostic is None and result.returncode == 0) or (diagnostic and result.returncode and diagnostic in result.stderr):
                return result.stdout
            raise RuntimeError(f"Unexpected installed decision for {Path(argv[0]).name}: "+result.stderr[:800])

        args = ["--root",".","--build-dir",Path(build).name,"--profile",profile]
        packages = ["framework-core", "framework-db", "framework-db-pq"]
        run(["dune", "build", *args, "-j", jobs, *(p + ".install" for p in packages), "bin/policy_main.exe"], root)
        run(["dune", "install", *args, "--prefix", stage, *packages], root)
        deploy = stage / "bin/framework-pq-deployment-probe"
        deploy_fixture = stage / "share/framework-db-pq/deploy_fixture.sql"
        assert deploy.is_file() and os.access(deploy, os.X_OK), "installed SQL routing probe missing"
        assert deploy_fixture.is_file(), "installed SQL routing fixture missing"
        run(["python3", "-B", root / "test/pq_postgres/test_config_check.py", deploy,
             stage / "share/framework-db-pq/pq-postgres-config-check-v1.schema.json"])
        run(["python3", "-B", root / "test/pq_postgres/test_pair_check.py", deploy,
             stage / "share/framework-db-pq/pq-postgres-private-pair-check-v1.schema.json",
             stage / "share/framework-db-pq/pq-postgres-private-pair-input-v1.schema.json"])
        standby_input = "pq-postgres-private-standby-input-v1.schema.json"
        standby_output = "pq-postgres-private-standby-output-v1.schema.json"
        for filename in (standby_input, standby_output):
            assert (stage / "share/framework-db-pq" / filename).read_bytes() == (root / "docs" / filename).read_bytes()
        assert (stage / "share/framework-db-pq/deploy_fixture_v2.sql").read_bytes() == (
            root / "bin/pq_deployment_probe/deploy_fixture_v2.sql"
        ).read_bytes()
        run(["python3", "-B", root / "test/pq_postgres/test_private_standby_probe.py", deploy,
             stage / "share/framework-db-pq" / standby_input,
             stage / "share/framework-db-pq" / standby_output, "--deadline"])
        schema_name = "pq-postgres-deployment-result-v1.schema.json"
        installed_schema = stage / "share/framework-db-pq" / schema_name
        assert installed_schema.read_bytes() == (root / "docs" / schema_name).read_bytes()
        for probe_args, stage_name in (([], "authorization"), (["--authorized-read-only"], "configuration")):
            denied = subprocess.run([deploy, *probe_args], cwd=work, env=env, stdin=subprocess.DEVNULL,
                                    text=True, capture_output=True, timeout=10)
            assert (denied.returncode, denied.stdout) == (2, "")
            assert json.loads(denied.stderr) == {"ok": False, "stage": stage_name}

        if wal_startup:
            # Reproduce a separate package install using only the staged operator dependencies.
            with tempfile.TemporaryDirectory(prefix=".fw-wal-only-", dir=root) as wal_build:
                wal_args = ["--root", ".", "--build-dir", Path(wal_build).name, "--profile", profile]
                run(["dune", "build", *wal_args, "--only-packages", "framework-db-pq-wal",
                     "-j", jobs, "framework-db-pq-wal.install"], root)
                run(["dune", "install", *wal_args, "--prefix", stage, "framework-db-pq-wal"], root)
        helper = stage/"lib/framework-db-pq/framework-pq-transport-helper"
        pack = stage/"bin/framework-pq-pack-generation"
        if not helper.is_file() or not os.access(helper,os.X_OK) or not os.access(pack,os.X_OK):
            raise RuntimeError("Missing installed deployment tools")
        run([pack,"--help"])
        if Path(run(["ocamlfind","query","framework-db-pq.operator"]).strip()).resolve().is_relative_to(stage) is False:
            raise RuntimeError("Installed operator resolved outside stage")
        if any("framework-db-pq" in s for s in run(["ocamlfind","query","-recursive","framework-db"]).splitlines()):
            raise RuntimeError("Ordinary database requires operator authority")
        if (stage / "lib/framework-kit").exists():
            raise RuntimeError("Installed WAL operator qualification unexpectedly staged Kit")
        pair_source = work / "private_pair_probe.ml"
        pair_negative = work / "private_pair_negative.ml"
        shutil.copyfile(root / "test/pq_postgres/private_pair_probe.ml", pair_source)
        pair_negative.write_text("""module P = Framework_db_pq_operator.Private_pair
let fabricate (raw : P.declaration) : P.t = raw
""")
        wal_source = work / "wal_policy_probe.ml"
        wal_negative = work / "wal_policy_negative.ml"
        shutil.copyfile(root / "test/pq_postgres/wal_policy_probe.ml", wal_source)
        wal_prelude = "module O = Framework_db_pq_operator\nmodule W = O.Wal_receiver\n"
        wal_controls = [
            ('let _raw : W.cluster_id = "1"', "W.cluster_id"),
            ("let _raw : W.timeline = 1L", "W.timeline"),
            ('let _raw : W.receiver = "/local/socket"', "W.receiver"),
            ("let _wrong (p : W.primary) : O.generation = p", "O.generation"),
            ("let _wrong (p : W.t) = O.use p", "O.connector"),
            ("let _raw = W.socket_path", "Unbound value"),
            ("let _fallback = W.fallback", "Unbound value"),
        ]
        ordinary = work/"ordinary.ml"
        ordinary.write_text("let activate = Framework_db_pq_operator.activate\n")
        repo = work/"repo.ml"
        repo.write_text("module O = Framework_db_pq_operator\nlet act = O.activate\n")
        misuse = work/"misuse.ml"
        misuse.write_text("let invoke (c:Framework_db_pq_operator.connector) g = Framework_db_pq_operator.activate c g\n")
        src = work/"bootstrap.ml"
        src.write_text("""module O = Framework_db_pq_operator
let () = Eio_main.run @@ fun env ->
 let result = O.with_operator env ~helper:Sys.argv.(1) ~socket_parent:Sys.argv.(2)
   ~role:"fw_driver" ~database:"postgres" ~revoked_through:2L (fun op conn ->
     let old = Result.get_ok (O.generation ~sequence:1L ~bundle:"/missing" ~sha384:(String.make 96 '0')) in
     let domain = Domain.self () in
     Eio_unix.run_in_systhread (fun () ->
       assert (Domain.self () = domain);
       assert (O.activate op old = Error O.Unavailable);
       assert (O.revoke op ~through:99L = Error O.Unavailable);
       assert (O.read_router ~primary:conn ~standby:conn = Error O.Unavailable);
       assert (O.use conn (fun _ -> failwith "unexpected thread admission") = Error Framework_db.Error.Closed);
       assert (O.with_operator env ~helper:Sys.argv.(1) ~socket_parent:Sys.argv.(2)
         ~role:"fw_driver" ~database:"postgres" ~revoked_through:0L
         (fun _ _ -> failwith "unexpected thread operator") = Error O.Unavailable));
     assert (O.activate op old = Error O.Superseded);
     assert (O.use conn (fun _ -> failwith "unexpected admission") = Error Framework_db.Error.Closed);
     assert (O.read_router ~primary:conn ~standby:conn = Error O.Invalid)) in
 assert (result = Ok ((),O.Clean))
""")
        for compiler in ("ocamlc","ocamlopt"):
            run(["ocamlfind",compiler,"-package","framework-db","-c",ordinary], diagnostic="Unbound module Framework_db_pq_operator")
            flags = ["ocamlfind",compiler,"-thread","-package","framework-db-pq.operator,eio.unix,eio_main", "-bin-annot",
                     "-alias-deps","-w","+8+74","-warn-error","+8+74"]
            run([*flags, "-c", pair_negative], diagnostic="P.t")
            pair_exe = work / ("private-pair-" + compiler)
            run([*flags, "-linkpkg", pair_source, "-o", pair_exe])
            assert run([pair_exe]).strip() == "Approved offline private-pair enrollment and exact refusal controls."
            run([*flags,"-c",misuse],diagnostic="operator")
            run([*flags,"-c",repo])
            run([Path(build)/"default/bin/policy_main.exe",repo.with_suffix(".cmt")], diagnostic="restricted-module")
            exe = work/("consumer-"+compiler)
            run([*flags,"-linkpkg",src,"-o",exe])
            run([exe,helper,work])
            wal_exe = work / ("wal-policy-" + compiler)
            run([*flags, "-linkpkg", wal_source, "-o", wal_exe])
            with tempfile.TemporaryDirectory(prefix="wal-", dir=work) as wal_scratch:
                wal_scratch = Path(wal_scratch)
                private = wal_scratch / "private"
                opened = wal_scratch / "open"
                alias = wal_scratch / "alias"
                private.mkdir(mode=0o700)
                opened.mkdir()
                opened.chmod(0o755)
                alias.symlink_to(private, target_is_directory=True)
                output = run([wal_exe, private, opened, alias])
                if "bounded recovery passed" not in output:
                    raise RuntimeError("Installed WAL policy did not complete")
            for expression, diagnostic in wal_controls:
                wal_negative.write_text(wal_prelude + expression + "\n")
                run([*flags, "-c", wal_negative], diagnostic=diagnostic)
            wal_negative.write_text(wal_prelude + "let _start = W.start\n")
            run([*flags, "-c", wal_negative])
            run([Path(build)/"default/bin/policy_main.exe", wal_negative.with_suffix(".cmt")],
                diagnostic="restricted-module")
            if private_pair_binding:
                binding_dir = root / "test/private_pair_binding"
                source = shutil.copy(binding_dir / "consumer.ml", work / "binding_consumer.ml")
                executable = work / ("private-pair-store-" + compiler)
                run([*flags, "-linkpkg", source, "-o", executable])
                admission_source = shutil.copy(binding_dir / "admission.ml", work / "admission_consumer.ml")
                admission = work / ("private-pair-admission-" + compiler)
                run([*flags, "-linkpkg", admission_source, "-o", admission])
                admission_negative = work / "admission_negative.ml"
                for expression, diagnostic in [
                    ("let fabricate (p : A.policy) : A.attempt = p", "A.attempt"),
                    ("let wrong (p : P.Binding_store.provisioner) = A.prepare ~reader:p", "reader"),
                ]:
                    admission_negative.write_text(
                        "module P = Framework_db_pq_operator.Private_pair\n"
                        "module A = P.Receiver_admission\n" + expression + "\n")
                    run([*flags, "-c", admission_negative], diagnostic=diagnostic)
                admission_negative.write_text(
                    "let prepare = Framework_db_pq_operator.Private_pair.Receiver_admission.prepare\n")
                run([*flags, "-c", admission_negative])
                run([Path(build)/"default/bin/policy_main.exe", admission_negative.with_suffix(".cmt")],
                    diagnostic="restricted-module")
                binding_schema = stage / "share/framework-db-pq/private-pair/schema.sql"
                assert binding_schema.read_bytes() == (root / "lib/db_pq/private_pair/schema.sql").read_bytes()
                print(run(["python3", "-B", root / "test/with_postgres.py", "--fsync",
                           "python3", "-B", binding_dir / "qualify.py", executable,
                           binding_schema, admission,
                           stage / "share/framework-db-pq/wal-floor/schema.sql"]).strip())
            if floor_store:
                floor_dir = root / "test/wal_floor"
                floor_source = shutil.copy(floor_dir / "client.ml", work)
                floor_exe = work / ("wal-floor-" + compiler)
                run([*flags, "-linkpkg", floor_source, "-o", floor_exe])
                print(run(["python3", "-B", root / "test/with_postgres.py", "--fsync",
                           "python3", "-B", floor_dir / "qualify.py", floor_exe,
                           stage / "share/framework-db-pq/wal-floor/schema.sql"]).strip())
                v5_dir = root / "test/v5_reader_floor"
                v5_source = work / "v5_floor_client.ml"
                shutil.copyfile(v5_dir / "client.ml", v5_source)
                v5_exe = work / ("v5-floor-" + compiler)
                run([*flags, "-linkpkg", v5_source, "-o", v5_exe])
                negative = work / "v5_floor_role.ml"
                negative.write_text("module F = Framework_db_pq_operator.Standby_reader.Floor_store\n"
                                    "let writer (r : F.reader) : F.writer = r\n")
                run([*flags, "-c", negative], diagnostic="Framework_db_pq_operator.Standby_reader.Floor_store.writer")
                v5_schema = stage / "share/framework-db-pq/v5-reader-floor/schema.sql"
                assert v5_schema.read_bytes() == (root / "lib/db_pq/v5_reader_floor/schema.sql").read_bytes()
                print(run(["python3", "-B", root / "test/with_postgres.py", "--fsync",
                           "python3", "-B", v5_dir / "qualify.py", v5_exe, v5_schema, helper]).strip())
        print(f"Installed {profile} native/bytecode WAL policy passed independent package and authority controls.")
        if wal_startup:
            startup = stage / "bin/framework-pq-wal-receiver"
            qualification = root / "test/wal_receiver_startup/qualify.py"
            schema = stage / "share/framework-db-pq/wal-floor/schema.sql"
            probe = work / "startup_api.ml"
            probe.write_text("""module Owner = Framework_wal_receiver_startup
let _observe = Owner.serve_observed
let _stage = Owner.stage_private_observed
let _serve = Owner.serve_private_observed
""")
            offline = work / "offline_enrollment.ml"
            offline.write_text("""let serve (approved : Framework_db_pq_operator.Private_pair.t) =
  Framework_wal_receiver_startup.serve_private_observed approved
""")
            for compiler in ("ocamlc", "ocamlopt"):
                run(["ocamlfind", compiler, "-package", "framework-db", "-c", probe],
                    diagnostic="Unbound module Framework_wal_receiver_startup")
                run(["ocamlfind", compiler, "-package", "framework-db-pq-wal.startup",
                     "-bin-annot", "-c", probe])
                run([Path(build)/"default/bin/policy_main.exe", probe.with_suffix(".cmt")],
                    diagnostic="restricted-module")
                run(["ocamlfind", compiler, "-package", "framework-db-pq-wal.startup",
                     "-c", offline], diagnostic="Receiver_admission.policy")
            watch_source = shutil.copy(root / "test/wal_receiver_startup/watch.ml", work)
            watch = work / "watch"
            run(["ocamlfind", "ocamlopt", "-package", "framework-db-pq-wal.startup,eio_main,caqti-eio",
                 "-linkpkg", watch_source, "-o", watch])
            print(run(["python3", "-B", root / "test/with_postgres.py", "--fsync",
                       "python3", "-B", qualification, startup, schema, watch]).strip())

        if all(routing):
            sources = [shutil.copy(root/"test/pq_postgres"/name, work) for name in
                       ("router_checks.ml", "router_tenant_checks.ml", "operator_router_probe.ml")]
            exe = work/"operator-router-probe"
            run([*flags,"-linkpkg",*sources,"-o",exe])
            pg, ssl, server_ssl = (p.resolve() for p in routing)
            print(run(["python3","-B",root/"test/pq_postgres/routing_qualify.py",
                       "--pg-bindir",pg,"--openssl-prefix",ssl,"--server-openssl-prefix",server_ssl,
                       "--operator-probe",exe,"--operator-helper",helper,"--operator-packer",pack,
                       "--deploy-probe",deploy,"--deploy-fixture",deploy_fixture]).strip())
            print(run(["python3", "-B", root/"test/pq_postgres/wal_qualify.py",
                       "--pg-bindir", pg, "--openssl-prefix", ssl, "--server-openssl-prefix", server_ssl,
                       "--supervise", "--adopt-policy", "--physical-packer", pack,
                       *(["--installed-relay", stage / "lib/framework-db-pq-wal/framework-pq-physical-relay"]
                         if wal_startup else []),
                       *(["--measure-replay"] if measure_replay else [])]).strip())
            if wal_startup and not measure_replay:
                print(run(["python3", "-B", root / "test/pq_postgres/wal_qualify.py",
                           "--pg-bindir", pg, "--openssl-prefix", ssl, "--server-openssl-prefix", server_ssl,
                           "--supervise", "--adopt-policy", "--physical-packer", pack,
                           "--installed-owner", stage / "bin/framework-pq-wal-receiver"]).strip())
                print(run(["python3", "-B", root / "test/pq_postgres/wal_qualify.py",
                           "--pg-bindir", pg, "--openssl-prefix", ssl, "--server-openssl-prefix", server_ssl,
                           "--supervise", "--adopt-policy", "--physical-packer", pack,
                           "--installed-owner", stage / "bin/framework-pq-wal-receiver",
                           "--observe-receiver"]).strip())
            if wal_listener:
                print(run(["python3", "-B", root / "test/pq_postgres/wal_qualify.py",
                           "--pg-bindir", pg, "--openssl-prefix", ssl, "--server-openssl-prefix", server_ssl,
                           "--supervise", "--adopt-policy", "--physical-packer", pack,
                           "--installed-owner", stage / "bin/framework-pq-wal-receiver",
                           "--observe-receiver", "--listen-receiver"], timeout=240).strip())


        print(f"Installed {profile} native/bytecode deployment, exact helper, package separation and restricted authority passed.")


if __name__ == "__main__":
    main()
