"""Exercise both installed OCaml fence modes on owned PostgreSQL servers."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PACKAGES = ("framework-core", "framework-db", "framework-migrate", "framework-policy", "framework-kit")


def checked(argv, *, cwd, env, timeout=180):
    result = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError((Path(argv[0]).name, result.returncode, len(result.stdout), len(result.stderr)))
    return result.stdout


def run(profile):
    env = dict(os.environ, EIO_BACKEND="posix")
    env.pop("OCAMLPATH", None)
    env.pop("DUNE_BUILD_DIR", None)
    with tempfile.TemporaryDirectory(prefix="fw-read-fence-installed-") as raw:
        work = Path(raw).resolve()
        stage = work / "install"
        with tempfile.TemporaryDirectory(prefix=".read-fence-stage-", dir=ROOT) as build:
            options = ["--root", ".", "--profile", profile, "--build-dir", Path(build).name]
            checked(["dune", "build", *options, "-j1", *(p + ".install" for p in PACKAGES)], cwd=ROOT, env=env)
            checked(["dune", "install", *options, "--prefix", stage, *PACKAGES], cwd=ROOT, env=env)
        env["OCAMLPATH"] = str(stage / "lib")
        for name in ("framework-db", "framework-kit.tenant_notes"):
            package = checked(["ocamlfind", "query", name], cwd=work, env=env)
            assert Path(os.fsdecode(package.strip())).resolve().is_relative_to(stage)
        stubs = [stage / "lib/stublibs", Path(env["OPAM_SWITCH_PREFIX"]) / "lib/stublibs"]
        existing = env.get("CAML_LD_LIBRARY_PATH")
        if existing:
            stubs.append(existing)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(map(str, stubs))
        provision = stage / "share/framework-db/read-fence-observer.sql"
        assert provision.read_bytes() == (ROOT / "config/postgresql/read-fence-observer.sql").read_bytes()

        fixture = work / "routing_fixture.ml"
        shutil.copyfile(HERE / "routing_fixture.ml", fixture)
        packages = "framework-db,caqti-eio,eio_main"
        tenant_sources = [
            ROOT / "examples/demo/m20261203000001_create_notes.ml",
            ROOT / "database/migrations/m20261204050000_create_tenant_storage.ml",
            HERE / "tenant_fence_fixture.ml",
        ]
        for source in tenant_sources:
            shutil.copyfile(source, work / source.name)
        for compiler, suffix in [("ocamlopt", "native"), ("ocamlc", "bytecode")]:
            executable = work / f"routing-{suffix}"
            checked(["ocamlfind", compiler, "-thread", "-package", packages, "-linkpkg",
                     "-o", executable, fixture], cwd=work, env=env)
            tenant_executable = work / f"tenant-routing-{suffix}"
            checked(["ocamlfind", compiler, "-thread", "-package", "digestif.c," + packages + ",framework-migrate,framework-kit.tenant_notes",
                     "-linkpkg", "-o", tenant_executable, *(source.name for source in tenant_sources)],
                    cwd=work, env=env)
            output = checked(["python3", "-B", ROOT / "test/with_postgres.py", "--fsync", "--owned-tree", "python3",
                              "-B", HERE / "test_routing.py", executable, provision,
                              "--tenant-fixture", tenant_executable], cwd=work, env=env)
            assert b"Physical standby routing, confirmed write fences" in output
            assert b"Tenant repository fences, physical replay, forced row policy and replayed revocation verified." in output
            print(f"Installed {profile} {suffix} generic and tenant primary/standby fences verified")

        installed_example = stage / "share/framework-kit/examples/tenant/read_after_write.ml"
        assert installed_example.read_bytes() == (ROOT / "examples/tenant/read_after_write.ml").read_bytes()
        ordinary = work / installed_example.name
        shutil.copyfile(installed_example, ordinary)
        for compiler in ("ocamlc", "ocamlopt"):
            checked(["ocamlfind", compiler, "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74",
                     "-package", "framework-kit.tenant_notes", "-c", ordinary], cwd=work, env=env)
            # The tenant notes repository facade is the reviewed root the example names.
            checked([stage / "bin/framework-policy", "--allow-root", "Tenant_notes", ordinary.with_suffix(".cmt")],
                    cwd=work, env=env)
        print("Installed policy checker accepts the ordinary tenant repository consumer")

        construct_fence = "let token : Router.fence = {observed={database_oid=1L; position=1L}; scope=ref ()}"
        replace_scope = "let change (token : Router.fence) = {token with scope=ref ()}"
        control = work / "transparent_control.ml"
        control.write_text("""module Router = struct
  type observation = {database_oid : int64; position : int64}
  type fence = {observed : observation; scope : unit ref}
end
""" + construct_fence + "\n" + replace_scope)
        checked(["ocamlfind", "ocamlc", "-c", control], cwd=work, env=env)

        installed_router = "module Router = Framework_db.Postgres.Read_router\n"
        negatives = {
            "fabricated_fence": (installed_router + construct_fence, b"Unbound record field"),
            "replaced_fence_scope": (installed_router + replace_scope, b"Unbound record field"),
            "mutation_through_fence": ("""
open Framework_db
let insert =
  let table = Query.table "forbidden" in
  let id = Query.column table "id" Sql_type.int64 in
  Query.insert table ~params:(Sql_type.scalar Sql_type.int64)
    [Query.set id (Query.param Sql_type.int64)] ~returning:(Query.field id)
let attempt route fence = Postgres.Read_router.find_after route fence insert 1L
""", b"Query.Read.t"),
            "tenant_standby_rejects_unscoped_same_table_read": ("""
open Framework_db
let table = Query.table "demo_tenant_notes"
let id = Query.column table "id" Sql_type.int64
let unscoped = Query.Read.find table ~params:(Sql_type.scalar Sql_type.int64)
    (Query.field id) ~where:(Query.equal id (Query.param Sql_type.int64))
let attempt pair fence = Postgres.Tenant_standby.find_opt_after pair fence unscoped 17L
""", b"Query.Read.t"),
            "tenant_standby_rejects_generic_fence": ("""
open Framework_db
let attempt pair (fence : Postgres.Read_router.fence) lookup =
  Postgres.Tenant_standby.find_opt_after pair fence lookup 17L
""", b"Read_router.fence"),
            "tenant_standby_rejects_raw_pool": ("""
open Framework_db
let attempt (reader : Postgres.Tenant_standby.reader) = Postgres.use reader (fun _ -> Ok ())
""", b"Postgres.pool"),
            "tenant_standby_supplies_its_own_tenant_parameter": ("""
open Framework_db
let attempt pair fence lookup =
  Postgres.Tenant_standby.find_opt_after pair fence lookup (2L, 17L)
""", b"int64"),
            "fenced_work_exposes_no_runtime_session": ("""
open Framework_db
let attempt manager =
  Postgres.Unit_of_work.run_fenced manager (fun work ->
    let (_ : Postgres.runtime Postgres.session) = work in
    Ok ())
""", b"Postgres.session"),
        }
        for name, (source, diagnostic) in negatives.items():
            path = work / f"{name}.ml"
            path.write_text(source)
            result = subprocess.run(
                ["ocamlfind", "ocamlc", "-package", packages, "-c", path],
                cwd=work, env=env, capture_output=True, timeout=20,
            )
            assert result.returncode != 0 and diagnostic in result.stderr, name
        print("Installed types reject fabricated fences, routed writes and raw sessions from fenced work")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], required=True)
    run(parser.parse_args().profile)
