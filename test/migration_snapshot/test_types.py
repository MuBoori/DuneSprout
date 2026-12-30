"""Compile the public snapshot action, identity and role boundaries."""
from pathlib import Path
import subprocess
import sys
import tempfile

flags = [arg for filename in sys.argv[1:] for arg in ("-I", str(Path(filename).resolve().parent))]
api = 'module S = Framework_migrate.Snapshot\n'
cases = [
    ("typed", 'let baseline (actions : Framework_db.Schema.action list) pins = S.create ~name:"fixture" ~prefix:pins ~actions', None),
    ("raw", 'let f pins = S.create ~name:"fixture" ~prefix:pins ~actions:["SELECT 1"]', "Schema.action"),
    ("forged", 'let fabricated : S.t = "fixture"', "S.t"),
    ("wrong_role", 'let f ~stdenv (config : Framework_db.Postgres.runtime Framework_db.Postgres.Config.t) m s = Framework_migrate.Migrator.bootstrap ~stdenv config m s', "migration"),
]
with tempfile.TemporaryDirectory() as directory:
    for name, source, error in cases:
        path = Path(directory, name + ".ml")
        path.write_text(api + source + "\n")
        run = subprocess.run(["ocamlc", *flags, "-c", path], cwd=directory, text=True, capture_output=True)
        assert (run.returncode == 0 if error is None else run.returncode != 0 and error in run.stderr), (name, run.stderr)
print("Verified typed snapshot actions, opaque identity and migration-only bootstrap.")
