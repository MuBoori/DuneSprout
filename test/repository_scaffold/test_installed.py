"""Install the scaffolder, register its exact output, and prove the shared-table grant boundary."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0,str(HERE.parent / "application_skeleton"))
from test_generator import ROOT, installed, qualify_catalog, repin, run

VERSION = "20261206000000"
MIGRATION = "m" + VERSION + "_create_bookmarks"
ARGS = ["bookmarks","--table","bookmarks","--text-column","caption","--json"]


def qualify(app, env, profile):
    work = app.parent
    exe = app / "_build/default/bootstrap/main.exe"
    stage_demo = Path(env["PATH"].split(os.pathsep)[0]) / "framework-demo"
    invalid = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
                   FRAMEWORK_MIGRATION_DATABASE_URL="invalid")

    def build(*targets):
        # Each step below is a reviewed registration: record the digests of
        # the edited and added dune files (every build file is pinned).
        repin(app)
        run(["dune","build","--profile",profile,*targets], app, env)

    build("@all","@runtest")
    launch = json.loads(run([exe,"inspect","--json"],work,invalid))["data"]
    effects = {entry["name"]:entry["effect"] for entry in launch["commands"]}
    assert effects["make:repository:preview"] == "offline_read"
    assert effects["make:repository"] == "workspace_write"
    preview = run([exe,"make:repository:preview",*ARGS],work,invalid)
    assert preview == run([stage_demo,"make:repository:preview",*ARGS],work,invalid)
    plan = json.loads(preview)["data"]
    source = app / plan["path"]
    assert not source.exists()
    repository_dir = source.parent
    registered = repository_dir / "dune"
    initial = registered.read_bytes()
    written = json.loads(run([exe,"make:repository",*ARGS],app,invalid))["data"]
    assert written == {key:value for key,value in plan.items() if key != "source"}
    assert source.read_bytes() == plan["source"].encode() and registered.read_bytes() == initial
    build("@all")
    assert json.loads(run([exe,"inspect","--json"],work,invalid))["data"] == launch

    sql_plan = [exe,"make:migration","create_bookmarks","--migration-version",VERSION,"--json"]
    run(sql_plan,app,invalid)
    target = app / "database/migrations" / (MIGRATION + ".ml")
    target.write_text("""open Framework_db
let shared = Query.table "bookmarks"
let restricted = Query.table "fixture_private_notes"
let migration = Framework_migrate.Migration.create ~version:"20261206000000" ~name:"create_bookmarks"
  ~up:[
    Schema.create_table shared [Schema.id "id"; Schema.column "caption" (Sql_type.text ~max_bytes:256 ())];
    Schema.create_table restricted [Schema.id "id"; Schema.column "owner_id" Sql_type.int64;
      Schema.column "body" (Sql_type.text ~max_bytes:256 ())]
  ]
  ~down:(Some [Schema.drop_table restricted; Schema.drop_table shared])
""")
    migrations_dune = target.parent / "dune"
    migrations_dune.write_text(migrations_dune.read_text().replace(
        "(modules app_migrations ",f"(modules app_migrations {MIGRATION} "))
    migrations = target.parent / "app_migrations.ml"
    migrations.write_text(migrations.read_text().replace(
        "\n]",f"\n  {MIGRATION.capitalize()}.migration;\n]"))
    registered.write_text(initial.decode().replace("(modules notes_repository)","(modules notes_repository bookmarks_repository)"))
    bootstrap = app / "bootstrap"
    shutil.copyfile(HERE / "registered_fixture.ml",bootstrap / "registered_fixture.ml")
    with (bootstrap / "dune").open("a") as manifest:
        manifest.write("""
(executable
 (name registered_fixture)
 (modules registered_fixture)
 (libraries app_repository framework-db caqti-eio eio_main))
""")
    build("bootstrap/main.exe","bootstrap/registered_fixture.exe","@runtest")
    fixture = app / "_build/default/bootstrap/registered_fixture.exe"

    # The source's public interface exports the reviewed CRUD operations, not
    # its internals or an ambient database alias. Ordinary views cannot link it.
    author = app / "resources/views/home_page.ml"
    original = author.read_text()
    try:
        author.write_text(original + "\nlet _ = Bookmarks_repository.find\n")
        denied = subprocess.run(["dune","build","--profile",profile,"bootstrap/main.exe"],
                                cwd=app,env=env,text=True,capture_output=True,timeout=40)
        assert denied.returncode and "Unbound module Bookmarks_repository" in denied.stderr
    finally:
        author.write_text(original)
    entry = bootstrap / "registered_fixture.ml"
    contents = entry.read_text()
    try:
        entry.write_text(contents + "\nmodule Forbidden = Bookmarks_repository.P\n")
        denied = subprocess.run(["dune","build","--profile",profile,"bootstrap/registered_fixture.exe"],
                                cwd=app,env=env,text=True,capture_output=True,timeout=40)
        assert denied.returncode and "Unbound module Bookmarks_repository.P" in denied.stderr
    finally:
        entry.write_text(contents)

    probe = app / "scaffold_policy_probe"
    probe.mkdir()
    (probe / "dune").write_text("(library (name probe) (libraries framework-db.scaffold))\n")
    (probe / "probe.ml").write_text("let blocked = Repository_scaffold.plan\n")
    artifact = "scaffold_policy_probe/.probe.objs/byte/probe.cmt"
    build(artifact)
    denied = subprocess.run(["framework-policy", app / "_build/default" / artifact],
                            cwd=app,env=env,text=True,capture_output=True,timeout=30)
    assert denied.returncode and "restricted-module" in denied.stderr

    package = "app-" + app.name
    build(package + ".install","bootstrap/registered_fixture.exe")
    deployment = work / "repository-deployment"
    run(["dune","install","--profile",profile,"--prefix",deployment,package],app,env)
    installed_exe = deployment / "bin" / package
    qualify_catalog(installed_exe,env)
    proof = run([sys.executable,"-B",ROOT/"test/with_postgres.py",sys.executable,"-B",
                 Path(__file__).resolve(),"--owned",installed_exe,fixture],deployment,env)
    print(proof.rstrip())


def owned(exe,fixture):
    sys.path.insert(0,str(ROOT / "test"))
    import test_account_catalog as catalog
    catalog.require_owned_environment()
    env = dict(os.environ,FRAMEWORK_TEST_REPOSITORY_URI=os.environ["FRAMEWORK_TEST_APP_URI"])
    preview = json.loads(run([exe,"migrate","--pretend","--json"],exe.parent,env))["data"]
    assert any(row["version"] == VERSION for row in preview)
    assert catalog.psql("MIGRATION","SELECT to_regclass('bookmarks') IS NULL") == "t"
    run([exe,"migrate","--json"],exe.parent,env)
    assert run([fixture,"denied"],fixture.parent,env) == "Runtime grants have not been registered.\n"
    catalog.psql("APP","SELECT id FROM bookmarks",error="42501")
    catalog.psql("ACCOUNT","SELECT id FROM bookmarks",error="42501")
    catalog.psql("MIGRATION","""
        INSERT INTO fixture_private_notes(owner_id,body) VALUES (1,'owner row one'),(2,'owner row two');
        GRANT SELECT (id,caption), INSERT (caption), UPDATE (caption), DELETE ON bookmarks TO framework_app;
        GRANT USAGE ON SEQUENCE bookmarks_id_seq TO framework_app;
    """)
    catalog.psql("APP","SELECT body FROM fixture_private_notes",error="42501")
    catalog.psql("APP","UPDATE fixture_private_notes SET body='foreign'",error="42501")
    catalog.psql("APP","UPDATE bookmarks SET id=DEFAULT",error="42501")
    assert run([fixture,"crud"],fixture.parent,env) == "Generated repository CRUD and scoped rollback passed.\n"
    assert catalog.psql("MIGRATION","SELECT caption FROM bookmarks") == "second reviewed entry"
    assert catalog.psql("MIGRATION","SELECT body FROM fixture_private_notes ORDER BY id") == "owner row one\nowner row two"
    catalog.psql("MIGRATION","ALTER SEQUENCE bookmarks_id_seq MINVALUE -1 RESTART WITH -1")
    assert run([fixture,"invalid-return"],fixture.parent,env) == "Invalid stored identity rolled back.\n"
    assert catalog.psql("MIGRATION","SELECT caption FROM bookmarks") == "second reviewed entry"
    print("Installed generated repository passed typed CRUD, rollback and explicit shared-table authorization controls.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile",choices=("dev","release"),default="release")
    parser.add_argument("--owned",nargs=2,type=Path)
    args = parser.parse_args()
    if args.owned:
        owned(*[path.resolve() for path in args.owned])
    else:
        installed(args.profile,qualify=qualify)
