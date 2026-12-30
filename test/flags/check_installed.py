"""Exercise the installed facade, both backends, operator policy and typed migration."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument("--profile", choices=["dev","release"], default="release")
profile = parser.parse_args().profile
packages = ["framework-core","framework-db","framework-migrate","framework-policy","framework-flags"]

with tempfile.TemporaryDirectory(prefix="fw-flags-install-") as tmp:
    prefix, app = Path(tmp)/"prefix", Path(tmp)/"consumer"
    app.mkdir()
    env = dict(os.environ)
    def run(cmd, cwd=app):
        subprocess.run(cmd, cwd=cwd, env=env, check=True, timeout=240)
    run(["dune","build","--root",root,"--profile",profile,"-j","1",*[p+".install" for p in packages]],root)
    run(["dune","install","--root",root,"--profile",profile,"--prefix",prefix,*packages],root)
    env["OCAMLPATH"] = str(prefix/"lib")
    env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join([str(prefix/"lib/stublibs"),
        str(Path(env["OPAM_SWITCH_PREFIX"])/"lib/stublibs"),env.get("CAML_LD_LIBRARY_PATH","")])
    for name in ["framework-flags","framework-flags.memory","framework-flags.bootstrap","framework-flags.postgres"]:
        directory = subprocess.check_output(["ocamlfind","query",name],env=env,text=True).strip()
        assert Path(directory).is_relative_to(prefix)
    for name in ["framework-flags","framework-flags.memory"]:
        deps = subprocess.check_output(["ocamlfind","query","-recursive","-format","%p",name],env=env,text=True).splitlines()
        assert not {"framework-db","framework-flags.postgres","caqti","eio"}.intersection(deps)
    share = prefix/"share/framework-flags"
    assert (share/"feature-flags.md").read_bytes() == (root/"docs/feature-flags.md").read_bytes()
    for f in ["feature_page.ml","deployment.ml"]:
        shutil.copyfile(share/"examples"/f, app/f)
    for f in ["test_memory.ml","pg_fixture.ml"]:
        shutil.copyfile(root/"test/flags"/f, app/f)
    (app/"dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    (app/"dune").write_text("""(library (name feature_page) (modules feature_page) (libraries framework-flags))
(library (name deployment) (modules deployment)
 (libraries framework-flags framework-flags.bootstrap framework-flags.postgres))
(executable (name test_memory) (modules test_memory) (modes byte native)
 (libraries feature_page framework-flags framework-flags.bootstrap framework-flags.memory))
(executable (name pg_fixture) (modules pg_fixture) (modes byte native)
 (libraries feature_page framework-flags framework-flags.bootstrap framework-flags.postgres framework-db framework-migrate eio_main caqti-eio))
""")
    run(["dune","build","--root",app,"--profile",profile,"-j","1","@all"])
    for compiler in ["ocamlc","ocamlopt"]:
        flags=["ocamlfind",compiler,"-bin-annot","-w","+8+74","-warn-error","+8+74","-package"]
        run([*flags,"framework-flags","-c","feature_page.ml"])
        # The flags facade is the reviewed root ordinary code names directly.
        run([prefix/"bin/framework-policy","--allow-root","Framework_flags","feature_page.cmt"])
        for body,name,error in [
            ('let bad : Framework_flags.id = "unreviewed"',"framework-flags","Framework_flags.id"),
            ('let bad = Framework_flags.change',"framework-flags","Unbound value"),
            ('let backend = Flag_postgres.operator',"framework-flags","Unbound module"),
            ('let act (r:Framework_flags.reader) = Flag_bootstrap.revision r',
             "framework-flags,framework-flags.bootstrap","operator")]:
            (app/"bad.ml").write_text(body)
            result=subprocess.run([*flags,name,"-c","bad.ml"],env=env,cwd=app,text=True,capture_output=True)
            assert result.returncode and error in result.stderr, result.stderr
        for name,body in [("bootstrap","let write = Flag_bootstrap.change"),
                          ("internal","module Alias = Flag_engine\nlet forge = Alias.reader"),
                          ("memory","let store = Flag_memory.create"),("postgres","let open_pool = Flag_postgres.operator")]:
            (app/"bad.ml").write_text(body)
            run([*flags,"framework-flags."+name,"-c","bad.ml"])
            result=subprocess.run([prefix/"bin/framework-policy","bad.cmt"],env=env,cwd=app,text=True,capture_output=True)
            assert result.returncode and "restricted-module" in result.stderr
    for ext in [".exe",".bc"]:
        build = app/"_build/default"
        run((["ocamlrun"] if ext==".bc" else [])+[build/("test_memory"+ext)])
        run(["python3","-B",root/"test/with_postgres.py","--fsync","--owned-tree",
             "python3","-B",root/"test/flags/test_postgres.py",*(["--bytecode"] if ext==".bc" else []),
             build/("pg_fixture"+ext),share/"grants.sql"])
    print("Installed scoped flags passed in native and bytecode, including public policy and SQL role boundaries.")
