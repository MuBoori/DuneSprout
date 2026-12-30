"""Compile the optional repository using the staged packages and their declared dependencies."""
import argparse
import os
from pathlib import Path
import shutil
import sys
import tempfile

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
from test_http_consumer import ROOT, copy_project, run
from test_account_install import stage_binding


def qualify(profile):
    with tempfile.TemporaryDirectory(prefix="fw-tracked-install-") as tmp:
        base=Path(tmp).resolve()
        producer, example, stage, app=(base/name for name in ("producer","example","stage","app"))
        copy_project(producer)
        env=dict(os.environ)
        env.pop("DUNE_BUILD_DIR",None)
        env.pop("OCAMLPATH",None)
        build=["dune","build","--profile",profile]
        prereqs=["framework-core","framework-db","framework-migrate"]
        run([*build,*[pkg+".install" for pkg in prereqs]],producer,env)
        run(["dune","install","--profile",profile,"--prefix",stage,*prereqs],producer,env)
        stage_binding(stage,producer,env)
        env["OCAMLPATH"]=str(stage/"lib")
        stubs=[str(stage/"lib/stublibs")]
        if switch:=env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch)/"lib/stublibs"))
        if inherited:=env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"]=os.pathsep.join(stubs)
        example.mkdir()
        (example/"docs").mkdir()
        shutil.copyfile(ROOT/"docs/versioned-models.md",example/"docs/versioned-models.md")
        shutil.copytree(ROOT/"examples/versioned_notes",example/"examples/versioned_notes")
        for file in ["dune-project","framework-versioned-example.opam"]:
            shutil.copyfile(ROOT/file,example/file)
        run([*build,"--only-packages","framework-versioned-example","framework-versioned-example.install"],example,env)
        run(["dune","install","--profile",profile,"--prefix",stage,"framework-versioned-example"],example,env)
        assert (stage/"doc/framework-versioned-example/versioned-models.md").is_file()
        app.mkdir()
        (app/"dune-project").write_text("(lang dune 3.20)\n")
        (app/"dune").write_text("(executable (name main) (modes exe byte) "
                               "(libraries framework-versioned-example framework-db framework-migrate))\n")
        source=app/"main.ml"
        source.write_text("""module V=Framework_db.Versioned_model
let _revision n=V.revision_number (V.revision (n : Versioned_notes.note))
let ()=
  assert (Result.is_error (Versioned_notes.input "") && Result.is_ok (Versioned_notes.input "valid"));
  let versions=List.map Framework_migrate.Migration.version (Framework_migrate.Migration.entries Versioned_notes.manifest) in
  assert (versions=["20261205010000"]); print_endline "tracked repository"
""")
        run([*build,"main.exe","main.bc"],app,env)
        for cmd in [[app/"_build/default/main.exe"],["ocamlrun",app/"_build/default/main.bc"]]:
            assert "tracked repository" in run(cmd,app,env)
        source.write_text('let bad repo (n:Versioned_notes.note)=Versioned_notes.replace repo n "unvalidated"\n')
        run([*build,"main.bc"],app,env,rejection="Versioned_notes.input")
        print(f"{profile}: independent installed versioned repository ran native and bytecode; "
              "assignment rejection and separate manifest verified")


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--profile",choices=["dev","release"],required=True)
    qualify(parser.parse_args().profile)
