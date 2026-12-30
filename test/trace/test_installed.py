"""Compile the trace consumer in a standalone project using staged packages."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PACKAGES = ["framework-core", "framework-view", "framework-http", "framework-db", "framework-queue"]
PROFILE = sys.argv[1]
assert PROFILE in ("dev", "release")
env = dict(os.environ)
env.pop("DUNE_BUILD_DIR", None)
env.pop("OCAMLPATH", None)
with tempfile.TemporaryDirectory(prefix="fw-trace-consumer-") as tmp, \
     tempfile.TemporaryDirectory(prefix=".trace-build-", dir=ROOT) as build:
    app = Path(tmp)
    stage = app / "stage"
    opts = ["--root", ".", "--build-dir", Path(build).name, "--profile", PROFILE]
    demo = "examples/demo/main.exe"
    subprocess.run(["dune", "build", *opts, demo, *[p + ".install" for p in PACKAGES]],
                   check=True, cwd=ROOT, env=env, timeout=180)
    subprocess.run(["dune", "install", *opts, "--prefix", stage, *PACKAGES],
                   check=True, cwd=ROOT, env=env, timeout=120)
    env["OCAMLPATH"] = str(stage / "lib")
    shutil.copyfile(HERE / "consumer.ml", app / "consumer.ml")
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    (app / "dune").write_text((HERE / "dune").read_text().split("\n\n", 1)[0] + "\n")
    subprocess.run(["dune", "build", "--root", ".", "--profile", PROFILE, "consumer.exe"],
                   check=True, cwd=app, env=env, timeout=120)
    subprocess.run([sys.executable, "-B", HERE.parent / "with_postgres.py",
                    sys.executable, "-B", HERE / "test_trace.py",
                    app / "_build/default/consumer.exe", Path(build) / "default" / demo,
                    ROOT / "config/postgresql/queue-grants.sql",
                    ROOT / "config/postgresql/queue-trace-grants.sql"],
                   check=True, cwd=app, env=env, timeout=90)
