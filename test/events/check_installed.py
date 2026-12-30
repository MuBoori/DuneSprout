"""Build the event package with staged dependencies, then qualify external consumers."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def run(args, cwd, env):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True, timeout=180)
    if result.returncode:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout}{result.stderr}")
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--with-postgres", action="store_true")
    args = parser.parse_args()
    profile = args.profile
    root = Path(__file__).resolve().parents[2]
    env = dict(os.environ)
    env.pop("DUNE_BUILD_DIR", None)
    with tempfile.TemporaryDirectory(prefix="fw-events-install-") as temp:
        tmp = Path(temp).resolve()
        stage, kit, app = tmp / "prefix", tmp / "events", tmp / "application"
        kit.mkdir()
        app.mkdir()
        build = ["dune", "build", "--root", ".", "--profile", profile, "-j", "2"]
        install = ["dune", "install", "--root", ".", "--profile", profile, "--prefix", stage]
        dependencies = ["framework-core", "framework-db", "framework-queue", "framework-view",
                        "framework-http", "framework-storage", "framework-cache"]
        run([*build, "bin/policy_main.exe", *(p + ".install" for p in dependencies)], root, env)
        run([*install, *dependencies], root, env)
        env["OCAMLPATH"] = os.pathsep.join(filter(None, [str(stage / "lib"), env.get("OCAMLPATH")]))
        for file in ["dune", "dune-project", "framework-events.opam"]:
            shutil.copy(root / file, kit / file)
        shutil.copytree(root / "lib/events", kit / "lib/events")
        run([*build, "framework-events.install"], kit, env)
        run([*install, "framework-events"], kit, env)
        names = ["framework-events", "framework-events.internal", "framework-events.bootstrap",
                 "framework-events.testing", "framework-events.plan", "framework-events.after-commit", "framework-db", "framework-core.request-context"]
        dirs = [Path(run(["ocamlfind", "query", name], app, env).strip()).resolve() for name in names]
        assert all(p.is_relative_to(stage) for p in dirs)
        for name in ["framework-events.discovery", "framework-http.internal", "framework-storage.bootstrap",
                     "framework-cache.scoped"]:
            assert Path(run(["ocamlfind", "query", name], app, env).strip()).resolve().is_relative_to(stage)
        facade_deps = run(["ocamlfind", "query", "-recursive", "-format", "%p", "framework-events"], app, env).splitlines()
        assert not {"eio", "framework-http", "framework-events.testing", "framework-db", "framework-queue.bootstrap",
                    "framework-core.request-context", "framework-events.discovery"}.intersection(facade_deps)
        for file in ("request_isolation.ml", "event_listener_example.ml", "catalog_contract.ml", "test_sync.ml"):
            shutil.copy(root / "test/events" / file, app / file)
        shutil.copy(root / "test/event_after_commit/fixture.ml", app / "after_commit.ml")
        (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
        (app / "dune").write_text("""(env (_ (flags (:standard -w +8+74 -warn-error +8+74))))
(library
 (name ordinary)
 (modules ordinary)
 (libraries framework-events))
(library
 (name event_listener_example) (modules event_listener_example)
 (libraries framework-events framework-http framework-core framework-storage framework-cache.scoped))
(executable
 (name request_isolation) (modules request_isolation) (modes native byte)
 (libraries event_listener_example framework-events framework-events.bootstrap framework-events.plan
            framework-queue.bootstrap framework-http framework-http.internal framework-core framework-storage
            framework-storage.bootstrap framework-cache framework-cache.scoped eio eio_main mtime unix))
(executable
 (name catalog_contract) (modules catalog_contract) (modes native byte)
 (libraries framework-events.bootstrap framework-events.plan framework-events.discovery framework-queue.bootstrap yojson))
(executable
 (name test_sync) (modules test_sync) (modes native byte)
 (libraries framework-events framework-events.bootstrap framework-events.testing alcotest eio))
(executable
 (name after_commit) (modules after_commit) (modes native byte)
 (libraries framework-events framework-events.bootstrap framework-events.after-commit
            framework-http framework-http.internal framework-core framework-db caqti-eio eio eio_main mtime))
(executable
 (name main)
 (modules main)
 (modes native byte)
 (libraries ordinary framework-events framework-events.bootstrap framework-events.testing framework-events.after-commit))
""")
        (app / "ordinary.ml").write_text("""let handle value : Framework_events.decision =
  if value then Accept else Refuse

let stage publisher value = Framework_events.defer publisher value

let dispatch publisher value =
  match Framework_events.publish publisher value with
  | Ok [{disposition=Accepted; _}] -> true
  | Error _ | Ok _ -> false
""")
        (app / "main.ml").write_text("""module B = Event_bootstrap
let ok = function Ok x -> x | Error _ -> failwith "event contract failed"
let () =
  let e = ok (B.enum ~name:"installed.sample" ~version:2 [true,"yes"; false,"no"] ~equal:Bool.equal) in
  let l = ok (B.listener e ~name:"example" ~version:1 ~slot:0 ~order:1) in
  let r = ok (B.registry [Event e] [Listener l] [B.bind l Ordinary.handle]) in
  let target = ok (Event_after_commit.bind r e) in
  let from_service scope = Ordinary.stage (Event_after_commit.publisher scope target) true in
  ignore (from_service : Event_after_commit.scope -> (unit, Framework_events.error) result);
  let p = ok (B.publisher r e) in
  assert (Ordinary.dispatch p true && not (Ordinary.dispatch p false));
  let p, codes = ok (Event_testing.with_fake ~capacity:1 e (fun p ->
    assert (Framework_events.publish p false = Ok []); p)) in
  assert (codes = ["no"] && Framework_events.publish p true = Error Framework_events.Closed)
""")
        binaries = ["main", "request_isolation", "catalog_contract", "test_sync"] + (
            ["after_commit"] if args.with_postgres else [])
        run([*build, *(name + ext for name in binaries for ext in (".exe", ".bc"))], app, env)
        stubs = [str(stage / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
        sys.path.insert(0, str(root / "test"))
        from discovery_schema import DiscoverySchema
        projections = []
        for ext, prefix in [(".exe", []), (".bc", ["ocamlrun"])]:
            for name in binaries:
                binary = app / "_build/default" / (name + ext)
                if name == "after_commit":
                    run([sys.executable, "-B", root / "test/with_postgres.py", sys.executable, "-B",
                         root / "test/event_after_commit/test_confirmation.py",
                         *(["--bytecode"] if prefix else []), binary], app, env)
                else:
                    output = run([*prefix, binary], app, env)
                    if name == "catalog_contract":
                        projections.append(output)
        assert len(projections) == 2 and projections[0] == projections[1]
        projection = json.loads(projections[0])
        schema_files = sorted((root / "docs").glob("inspect-output-v*.schema.json"))
        assert root / "docs/inspect-output-v9.schema.json" in schema_files
        for path in schema_files:
            version = int(path.name.split("-v")[1].split(".")[0])
            if version >= 9:  # v9 introduced the event contract.
                schema = DiscoverySchema(json.loads(path.read_text()))
                contract = schema.definitions["manifest"]["properties"]["events"]
                assert schema.matches(contract, projection), path.name
        checker = root / "_build/default/bin/policy_main.exe"
        run([sys.executable, "-B", root / "test/events/test_authority.py", checker,
             *(d / (module + ".cmi") for d, module in zip(dirs, ["framework_events", "event_capability",
                                                                  "event_bootstrap", "event_testing", "event_plan", "event_after_commit", "framework_db",
                                                                  "framework_request_context"]))], app, env)
        ordinary_cmt = app / "_build/default/.ordinary.objs/byte/ordinary.cmt"
        # Reviewed facade roots the ordinary consumer and listener example name directly.
        run([checker, "--allow-root", "Framework_events", ordinary_cmt], app, env)
        listener_cmt = app / "_build/default/.event_listener_example.objs/byte/event_listener_example.cmt"
        run([checker, *(item for root in ("Framework_events", "Framework_cache_scoped", "Framework_storage")
                        for item in ("--allow-root", root)), listener_cmt], app, env)
        info = run(["ocamlobjinfo", ordinary_cmt], app, env)
        visible = set(next(line for line in info.splitlines() if line.startswith("  Visible:")).split()[1:])
        assert str(dirs[0]) in visible and not visible.intersection(map(str, dirs[1:])), visible
        print(f"{profile} standalone event package, native and bytecode consumers, and owner controls passed")


if __name__ == "__main__":
    main()
