"""Stage the opt-in executable and exercise only its installed entry point."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument("--profile", choices=("dev", "release"), required=True)
args = parser.parse_args()
with tempfile.TemporaryDirectory(prefix="fw-scheduler-install-") as temporary:
    stage = Path(temporary).resolve()
    package = "framework-schedule-example"
    options = ["--root",".","--profile",args.profile]
    env = dict(os.environ)
    env.pop("OCAMLPATH", None)
    env.pop("DUNE_BUILD_DIR", None)

    def run(argv, cwd=root):
        subprocess.run(argv,cwd=cwd,env=env,check=True,timeout=180)

    # The operator's grant issuer runs on a separate issuance host; the
    # check uses the build tree's framework-grant to issue its grants, and
    # the build tree's audit fixture to write a store of an earlier binary.
    run(["dune","build",*options,package + ".install","bin/framework_grant.exe","test/audit/audit_fixture.exe"])
    run(["dune","install",*options,"--prefix",stage,package])
    grants = stage / "share" / package / "grants.sql"
    schema = stage / "doc" / package / "schedule-operator-output-v4.schema.json"
    audit = stage / "doc" / package / "audit-output-v4.schema.json"
    capabilities = stage / "doc" / package / "capabilities-output-v1.schema.json"
    issuer = root / "_build" / "default" / "bin" / "framework_grant.exe"
    fixture = root / "_build" / "default" / "test" / "audit" / "audit_fixture.exe"
    run([sys.executable,"-B",root / "test/with_postgres.py","--fsync","--owned-tree",
         sys.executable,"-B",root / "test/schedule/test_operator.py",
         stage / "bin" / "framework-scheduler",grants,schema,audit,issuer,fixture,capabilities], cwd=stage)
