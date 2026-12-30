"""Qualify external consumers against the separately installed optional facade."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    parser.add_argument("--runtime", action="store_true",
                        help="link and run each installed consumer on the owned PostgreSQL 19.0 fixture")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    # Dune rewrites private module metadata when the build is within its source root.
    with (tempfile.TemporaryDirectory(prefix="fw-vector-stage-", dir="/tmp") as scratch,
          tempfile.TemporaryDirectory(prefix=".fw-vector-build-", dir=root) as build):
        work = Path(scratch).resolve()
        stage = work / "stage"
        env = dict(os.environ, OCAMLPATH=os.pathsep.join(
            filter(None, [str(stage / "lib"), os.getenv("OCAMLPATH")])))

        if args.runtime:
            stublibs = [str(stage / "lib" / "stublibs")]
            if switch := os.getenv("OPAM_SWITCH_PREFIX"):
                stublibs.append(str(Path(switch) / "lib" / "stublibs"))
            if inherited := os.getenv("CAML_LD_LIBRARY_PATH"):
                stublibs.append(inherited)
            env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stublibs)

        def run(argv, cwd=work, diagnostic=None, *, settings=None, timeout=180):
            result = subprocess.run(argv, cwd=cwd, env=env if settings is None else settings,
                                    capture_output=True, text=True, timeout=timeout)
            if diagnostic is None and result.returncode == 0:
                return result.stdout
            if diagnostic and result.returncode and diagnostic in result.stderr:
                return result.stdout
            raise AssertionError(f"{argv}: {result.stderr[-2000:]}")

        packages = ["framework-core", "framework-db", "framework-db-vector"]
        if args.runtime:
            packages += ["framework-view", "framework-http", "framework-migrate", "framework-crypto",
                         "framework-auth", "framework-queue", "framework-events",
                         "framework-notifications", "framework-kit"]
        options = ["--root", ".", "--build-dir", Path(build).name, "--profile", args.profile]
        run(["dune", "build", *options, "-j2", *(p + ".install" for p in packages), "bin/policy_main.exe"], root)
        run(["dune", "install", *options, "--prefix", stage, *packages], root)
        assert Path(run(["ocamlfind", "query", "framework-db-vector"]).strip()).is_relative_to(stage)
        assert "framework-db-vector" not in run(["ocamlfind", "query", "-recursive", "framework-db"])

        positive = "module V = Framework_db_vector\nlet nearest = V.Public.nearest\nlet tenant = V.shared_tenant\n"
        for compiler in ("ocamlc", "ocamlopt"):
            prefix = ["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74"]
            for name, source, package, error in [
                ("ordinary", positive, "framework-db", "Unbound module Framework_db_vector"),
                ("repository", positive, "framework-db-vector", None),
                ("raw", "let _ = Framework_db_vector.Adapter.evidence\n", "framework-db-vector",
                 "Unbound module Framework_db_vector.Adapter"),
                ("wrong_key", """module D = Framework_db
let col = D.Query.column (D.Query.table "t") "k" D.Sql_type.bool
let _ = Framework_db_vector.column ~key:(D.Query.Key.identity col) ~name:"v" ~dimensions:3
""", "framework-db-vector", "int64"),
                ("change_reader", """module T = Framework_db.Postgres.Shared_tenant
let read (a : T.change T.access) = Framework_db_vector.shared_tenant a
""", "framework-db-vector", "Framework_db.Postgres.Shared_tenant.read"),
            ]:
                unit = work / (name + ".ml")
                unit.write_text(source)
                run([*prefix, "-package", package, "-c", unit], diagnostic=error)
            run([Path(build) / "default/bin/policy_main.exe", work / "repository.cmt"],
                diagnostic="restricted-module")
            if args.runtime:
                consumer = work / "installed_vector.ml"
                consumer.write_bytes((root / "test/pgvector/fixture.ml").read_bytes())
                executable = work / ("installed_vector." + compiler)
                run([*prefix, "-package", "framework-db-vector,caqti-eio,eio_main", "-linkpkg",
                     "-o", executable, consumer])
                output = run([
                    sys.executable, "-B", root / "test/with_postgres.py", "--expect-server", "19.0",
                    sys.executable, "-B", root / "test/pgvector/test_vector.py", executable
                ])
                print(f"{args.profile} installed {compiler} consumer:\n{output.rstrip()}")
        if args.runtime:
            shared = Path("test/shared_tenant")
            (work / shared).mkdir(parents=True)
            for name in ("dune", "member_fixture.ml", "schema_fixture.ml", "shared_table.ml",
                         "related_tables.ml", "test_contract.ml"):
                (work / shared / name).write_bytes((root / shared / name).read_bytes())
            helper = Path("test/account_service_fixture.ml")
            (work / helper).write_bytes((root / helper).read_bytes())
            (work / "dune-project").write_text("(lang dune 3.20)\n")
            run(["dune", "build", "--root", ".", "--profile", args.profile, "-j2",
                 *(shared / f"{name}.{mode}" for name in ("schema_fixture", "member_fixture")
                   for mode in ("bc", "exe"))])
            for mode in ("bc", "exe"):
                output = run([
                    sys.executable, "-B", root / "test/with_postgres.py", "--expect-server", "19.0",
                    "--suite-timeout", "360", "--owned-tree",
                    sys.executable, "-B", root / shared / "test_shared.py",
                    *(work / "_build/default" / shared / f"{name}.{mode}"
                      for name in ("schema_fixture", "member_fixture")),
                ], settings=dict(env, FRAMEWORK_VECTOR_QUALIFY="1"), timeout=390)
                assert "Verified shared tenant vector scope, cross-table refusal, and foreign tenant refusal." in output
                print(f"{args.profile} installed shared-account {mode}:\n{output.rstrip()}")
        print(f"Installed {args.profile} optional vector facade qualified in bytecode and native code.")


if __name__ == "__main__":
    main()
