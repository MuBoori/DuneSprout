"""Check installed cache package isolation, typed consumers, and owned PostgreSQL."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    with (tempfile.TemporaryDirectory(prefix="fw-cache-stage-", dir="/tmp") as temporary,
          tempfile.TemporaryDirectory(prefix=".fw-cache-build-", dir=root) as build):
        work = Path(temporary).resolve()
        stage = work / "stage"
        env = dict(os.environ)
        env["OCAMLPATH"] = os.pathsep.join(filter(None, [str(stage / "lib"), env.get("OCAMLPATH")]))
        stubs = [str(stage / "lib" / "stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib" / "stublibs"))
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(filter(None, stubs + [env.get("CAML_LD_LIBRARY_PATH")]))

        def run(argv, cwd=work, diagnostic=None):
            result = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=180)
            if result.returncode == 0 and diagnostic is None:
                return result.stdout
            if result.returncode and diagnostic and diagnostic in result.stderr:
                return result.stdout
            raise AssertionError(f"{argv}: {result.stderr[-2000:]}")

        packages = ["framework-core", "framework-db", "framework-migrate", "framework-cache"]
        flags = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
        run(["dune", "build", *flags, "-j2", *(p+".install" for p in packages), "bin/policy_main.exe"], root)
        run(["dune", "install", *flags, "--prefix", stage, *packages], root)
        assert Path(run(["ocamlfind", "query", "framework-cache"]).strip()).is_relative_to(stage)
        assert "framework-cache" not in run(["ocamlfind", "query", "-recursive", "framework-db"])

        repository = work / "repository.ml"
        repository.write_text("module C = Framework_cache\nlet use = C.get\n")
        application = work / "application.ml"
        application.write_text("""module C = Framework_cache_scoped
let read (cache : C.t) key = C.get cache key
let tag cache tag = C.invalidate_tag cache tag
let load cache key ~ttl ~policy loader = C.get_or_compute cache key ~ttl ~policy loader
let invalidate_with_work pending cache key = C.defer_invalidate pending cache key
let invalidate_durably pending key = C.defer_durable pending key
""")
        for compiler in ("ocamlc", "ocamlopt"):
            prefix = ["ocamlfind", compiler, "-thread", "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
            run([*prefix, "-package", "framework-db", "-c", repository],
                diagnostic="Unbound module Framework_cache")
            run([*prefix, "-package", "framework-cache", "-c", repository])
            run([Path(build) / "default/bin/policy_main.exe", work / "repository.cmt"],
                diagnostic="restricted-module")
            run([*prefix, "-package", "framework-cache.scoped", "-c", application])
            # The scoped cache facade is the reviewed root ordinary code names directly.
            run([Path(build) / "default/bin/policy_main.exe", "--allow-root", "Framework_cache_scoped",
                 work / "application.cmt"])
            for name, source, error in [
                ("forged_tag", "let bad cache = Framework_cache_scoped.invalidate_tag cache \"raw\"\n",
                 "Framework_cache_scoped.Tag.t"),
                ("ordinary_attach", "let _ = Framework_cache_scoped.attach\n",
                 "Unbound value Framework_cache_scoped.attach"),
                ("ordinary_create", "let _ = Framework_cache_scoped.Memory.create\n",
                 "Unbound module Framework_cache_scoped.Memory"),
                ("ordinary_delivery", "let _ = Framework_cache_scoped.Durable.worker\n",
                 "Unbound module Framework_cache_scoped.Durable"),
                ("ordinary_transaction", "let _ = Framework_cache_scoped.After_commit.run\n",
                 "Unbound module Framework_cache_scoped.After_commit"),
                ("ordinary_renew", "let _ = Framework_cache_scoped.renew\n",
                 "Unbound value Framework_cache_scoped.renew"),
                ("ordinary_release", "let _ = Framework_cache_scoped.release\n",
                 "Unbound value Framework_cache_scoped.release"),
            ]:
                unit = work / (name + ".ml")
                unit.write_text(source)
                run([*prefix, "-package", "framework-cache.scoped", "-c", unit], diagnostic=error)
            for name, source, error in [
                ("wrong_key", """let k = Result.get_ok (Framework_cache.Key.bool "flag")
let bad s ttl = Framework_cache.put s k ~ttl "wrong"
""", "bool"),
                ("forged_scope", """let bad : Framework_cache.scoped = "alice" """, "Framework_cache.scoped"),
                ("private_storage", "let _ = Framework_cache.Cache_engine.address\n",
                 "Unbound module Framework_cache.Cache_engine"),
                ("forged_owner", "let bad : Framework_cache.lease = 1L\n", "Framework_cache.lease"),
            ]:
                unit = work / (name + ".ml")
                unit.write_text(source)
                run([*prefix, "-package", "framework-cache", "-c", unit], diagnostic=error)
        shutil.copy(root / "test/cache/pg_fixture.ml", work / "consumer.ml")
        shutil.copy(root / "test/cache/durable_fixture.ml", work / "durable.ml")
        (work / "dune-project").write_text("(lang dune 3.20)\n")
        (work / "dune").write_text("""(executable
 (name consumer)
 (modules consumer)
 (modes byte exe)
 (libraries framework-cache framework-cache.scoped framework-db framework-migrate caqti-eio eio eio_main))
(executable
 (name durable)
 (modules durable)
 (modes byte exe)
 (libraries framework-cache framework-cache.scoped framework-db framework-migrate caqti-eio eio eio_main))
""")
        run(["dune", "build", "--root", ".", "--profile", args.profile, "consumer.bc", "consumer.exe", "durable.bc", "durable.exe"])
        for executable in ("consumer.bc", "consumer.exe"):
            observed = run([sys.executable, "-B", root / "test/with_postgres.py",
                            sys.executable, "-B", root / "test/cache/test_cache_postgres.py",
                            work / "_build/default" / executable])
            assert all(expected in observed for expected in ("installation reset", "Independent PostgreSQL processes",
                                                              "PostgreSQL tag migration", "Verified lease renewal")), observed
            lifecycle = run([sys.executable, "-B", root / "test/with_postgres.py", sys.executable,
                             "-B", root / "test/cache/test_cache_lifecycle.py",
                             work / "_build/default" / executable])
            assert "visibility window" in lifecycle, lifecycle
            durable = run([sys.executable, "-B", root / "test/with_postgres.py", "--fsync",
                           sys.executable, "-B", root / "test/cache/test_cache_durable.py",
                           work / "_build/default" / executable.replace("consumer", "durable")])
            assert "Durable fsync outbox verified" in durable, durable
        print(f"Installed {args.profile} cache consumers passed native and bytecode PostgreSQL and compile controls.")


if __name__ == "__main__":
    main()
