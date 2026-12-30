"""Prove the staged helper and its authority cannot be imported from installed framework-db."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", choices=["dev", "release"], required=True)
    args = ap.parse_args()
    root = Path(__file__).resolve().parents[2]
    # Dune 3.25 cannot rewrite private-module metadata from an external build directory.
    with (tempfile.TemporaryDirectory(prefix="fw-pq-install-", dir="/tmp") as d,
          tempfile.TemporaryDirectory(prefix=".fw-pq-driver-build-", dir=root) as build):
        work = Path(d).resolve()
        prefix = work / "stage"
        flags = ["--root",".","--build-dir",Path(build).name,"--profile",args.profile]
        for argv in (["dune","build",*flags,"framework-core.install","framework-db.install"],
                     ["dune","install",*flags,"--prefix",str(prefix),"framework-core","framework-db"]):
            subprocess.run(argv, cwd=root, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        package = prefix / "lib/framework-db"
        if not package.is_dir() or any("driver_transport" in p.name.lower() or "driver_helper" in p.name.lower()
                                       for p in prefix.rglob("*")):
            raise RuntimeError("Unexpected installed package inventory")
        env = dict(os.environ, OCAMLPATH=str(prefix / "lib") + (":" + os.environ["OCAMLPATH"] if os.environ.get("OCAMLPATH") else ""))
        def compile(name, source, error=None):
            unit = work / (name + ".ml")
            unit.write_text(source)
            for tool in ("ocamlc","ocamlopt"):
                result = subprocess.run(["ocamlfind",tool,"-package","framework-db","-c",str(unit)],
                                        cwd=work,env=env,capture_output=True,text=True,timeout=15)
                if error is None and result.returncode != 0 or error is not None and (result.returncode == 0 or error not in result.stderr):
                    raise RuntimeError(f"Unexpected installed {tool} result for {name}")
        compile("positive", """let use = Framework_db.Postgres.use
let json = Framework_db.Jsonb.of_string "{}"
let codec = Framework_db.Sql_type.jsonb ()
""")
        for name in ("Driver_transport","Dune__exe__Driver_transport"):
            compile(name.lower()+"_absent","let _ = "+name+".with_pool\n","Unbound module "+name)
        print(f"Installed {args.profile} framework-db exposed the typed pool in bytecode/native and withheld staged transport authority.")

if __name__ == "__main__":
    main()
