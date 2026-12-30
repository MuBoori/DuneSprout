"""The staged router requires its two distinct endpoint witnesses at compile time."""
import argparse
from pathlib import Path
import subprocess
import tempfile

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--build-dir", type=Path, required=True)
    args = ap.parse_args()
    build = args.build_dir.resolve()/"default"
    objects = build/"test/pq_postgres/.driver_probe.eobjs/byte"
    db = build/"lib/db/.framework_db.objs/byte"
    with tempfile.TemporaryDirectory(prefix="fw-pq-types-",dir="/tmp") as tmp:
        work = Path(tmp)
        def compile(label, p, s, good):
            source = work/(label+".ml")
            source.write_text("module T = Dune__exe__Driver_transport\nlet run env p s = T.with_read_router env ~primary:(T."
                              +p+"_reader p) ~standby:(T."+s+"_reader s)\n")
            for cc in ("ocamlc","ocamlopt"):
                result = subprocess.run(["ocamlfind",cc,"-package","eio.unix,caqti-eio","-I",str(objects),"-I",str(db),
                          "-c",source],cwd=work,capture_output=True,text=True,timeout=12)
                if good and result.returncode or not good and (not result.returncode or any(token not in result.stderr for token in ("reader","primary","standby"))):
                    raise RuntimeError(f"Unexpected endpoint type check {cc}/{label}")
        compile("valid","primary","standby",True)
        compile("swapped","standby","primary",False)
        compile("duplicated","primary","primary",False)
    print("Both native and bytecode accepted ordered reader witnesses and rejected swapped or repeated endpoint roles.")
if __name__ == "__main__":
    main()
