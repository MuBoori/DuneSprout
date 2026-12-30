"""Build Queue against installed dependencies, then run an independent consumer."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

here = Path(__file__).resolve().parent
root = here.parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--profile", choices=["dev", "release"], required=True)
args = parser.parse_args()
profile = ["--profile", args.profile]
with tempfile.TemporaryDirectory(prefix="fw-job-provider-installed-") as directory, \
     tempfile.TemporaryDirectory(prefix=".job-provider-source-", dir=root) as build:
    work = Path(directory).resolve()
    stage, queue, app = (work / name for name in ("stage", "queue", "app"))
    source_build = Path(build)
    env = dict(os.environ)
    env.pop("DUNE_BUILD_DIR", None)
    env.pop("OCAMLPATH", None)

    def run(args, cwd, *, timeout=180):
        subprocess.run(args, cwd=cwd, env=env, check=True, timeout=timeout)

    source_options = ["--root", ".", "--build-dir", source_build.name, *profile]
    run(["dune", "build", *source_options, "-j", "2", "framework-core.install",
         "framework-db.install", "examples/demo/main.exe"], root)
    run(["dune", "install", *source_options, "--prefix", stage, "framework-core", "framework-db"], root)

    (queue / "lib/scaffold_io").mkdir(parents=True)
    shutil.copytree(root / "lib/queue", queue / "lib/queue")
    shutil.copyfile(root / "lib/scaffold_io/workspace_file.ml", queue / "lib/scaffold_io/workspace_file.ml")
    for name in ("dune", "dune-project", "framework-queue.opam"):
        shutil.copyfile(root / name, queue / name)
    env["OCAMLPATH"] = str(stage / "lib")
    run(["dune", "build", *profile, "-j", "2", "--only-packages", "framework-queue", "framework-queue.install"], queue)
    run(["dune", "install", *profile, "--prefix", stage, "framework-queue"], queue)
    stubs = [str(stage / "lib/stublibs")]
    if switch := env.get("OPAM_SWITCH_PREFIX"):
        stubs.append(str(Path(switch) / "lib/stublibs"))
    if inherited := env.get("CAML_LD_LIBRARY_PATH"):
        stubs.append(inherited)
    env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)

    app.mkdir()
    shutil.copyfile(here / "consumer.ml", app / "consumer.ml")
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    stanza = (here / "dune").read_text().split("\n\n", 1)[0]
    (app / "dune").write_text(stanza.replace("(name consumer)", "(name consumer)\n (modes exe byte)") + "\n")
    run(["dune", "build", *profile, "-j", "2", "consumer.exe", "consumer.bc"], app)
    for name in ("consumer.exe", "consumer.bc"):
        run([sys.executable, "-B", here.parent / "with_postgres.py",
             sys.executable, "-B", here / "test_job_provider.py", app / "_build/default" / name,
             source_build / "default/examples/demo/main.exe",
             root / "config/postgresql/queue-grants.sql"], app, timeout=120)
    (app / "forged.ml").write_text(
        "let forged : (unit,unit) Queue_bootstrap.Lifecycle.service = ()\n")
    with (app / "dune").open("a") as dune:
        dune.write("(library (name forged) (modules forged) (libraries framework-queue.bootstrap))\n")
    refusal = subprocess.run(["dune", "build", *profile, "forged.cma"], cwd=app, env=env,
                             text=True, capture_output=True, timeout=30)
    assert refusal.returncode != 0 and "Queue_bootstrap.Lifecycle.service" in refusal.stderr
    (app / "wrong_type.ml").write_text(
        "module G = Queue_bootstrap.Lifecycle.Graph\n"
        "let key : int G.key = G.key \"typed\"\n"
        "let wrong = G.binding key ~needs:(G.constant ()) ~acquire:(fun () ~sw:_ -> Ok \"wrong\") "
        "~release:ignore\n")
    with (app / "dune").open("a") as dune:
        dune.write("(library (name wrong_type) (modules wrong_type) (libraries framework-queue.bootstrap))\n")
    refusal = subprocess.run(["dune", "build", *profile, "wrong_type.cma"], cwd=app, env=env,
                             text=True, capture_output=True, timeout=30)
    diagnostic = " ".join(refusal.stderr.split())
    assert refusal.returncode != 0 and "wrong_type.ml" in diagnostic, refusal.stderr
    assert "type string but an expression was expected of type int" in diagnostic, refusal.stderr
print(f"Installed {args.profile} Queue lifecycle passed native, bytecode, opaque service and typed binding checks.")
