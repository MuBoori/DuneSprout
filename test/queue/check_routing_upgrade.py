"""Exercise installed queue upgrades with workers linked against each prior routing interface."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[2]
# Each probe uses the last public worker API before its destination cohort existed.
UPGRADES = {
    "routes": ("789e0f31d6e964ad587b3800a83c9f23789eb4a0",
               "QUEUE_ROUTE_FROZEN_PROBE", "test/queue_routes/legacy_probe.ml"),
    "routed-chain": ("1659c98b4cbe7569a799b89888c4e461a2d452c4",
                     "QUEUE_ROUTED_CHAIN_FROZEN", "test/queue_routed_chain/legacy_routed_probe.ml"),
    "routed-batch": ("52e463035c2458e73579cb9dc3eab898c6022498",
                     "QUEUE_ROUTED_BATCH_FROZEN", "test/queue_routed_batch/legacy_routed_probe.ml"),
}
PACKAGES = ["framework-core", "framework-db", "framework-queue"]


def frozen_worker(root, work, env, revision, probe):
    work.mkdir()
    baseline = work / "baseline"
    stage = work / "stage"
    app = work / "old-worker"
    baseline.mkdir()
    app.mkdir()
    archive = work / "baseline.tar"
    subprocess.run(["git", "archive", "--format=tar", "-o", archive, revision],
                   cwd=root, env=dict(env, GIT_NO_LAZY_FETCH="1"), check=True, timeout=60)
    with tarfile.open(archive) as source:
        source.extractall(baseline, filter="data")
    archive.unlink()

    options = ["--root", ".", "--profile", "release"]
    subprocess.run(["dune", "build", *options, "-j", "1", "--only-packages", ",".join(PACKAGES),
                    *[p + ".install" for p in PACKAGES]], cwd=baseline, env=env, check=True, timeout=300)
    subprocess.run(["dune", "install", *options, "--prefix", stage, *PACKAGES],
                   cwd=baseline, env=env, check=True, timeout=60)
    installed = dict(env, OCAMLPATH=str(stage / "lib"))
    for library in ("framework-core", "framework-db", "framework-queue.declaration",
                    "framework-queue.bootstrap", "framework-queue.worker"):
        resolved = subprocess.check_output(["ocamlfind", "query", library], cwd=app, env=installed,
                                           text=True, timeout=10).strip()
        if not Path(resolved).resolve().is_relative_to(stage / "lib"):
            raise RuntimeError(f"{library} resolved outside the pinned install")

    shutil.copyfile(root / probe, app / "legacy_probe.ml")
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    (app / "dune").write_text("""(executable
 (name legacy_probe)
 (libraries framework-db framework-queue.declaration framework-queue.bootstrap framework-queue.worker
            caqti-eio eio_main digestif.ocaml))
""")
    subprocess.run(["dune", "build", *options, "-j", "1", "legacy_probe.exe"],
                   cwd=app, env=installed, check=True, timeout=120)
    return app / "_build/default/legacy_probe.exe"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release",
                        help="profile for the new installation; the old worker always uses release")
    modes = parser.add_mutually_exclusive_group()
    for name in UPGRADES:
        modes.add_argument(f"--{name}-only", dest="scenario", action="store_const", const=name,
                           help=f"run only the installed {name} scenario")
    args = parser.parse_args()
    env = os.environ.copy()
    env.pop("DUNE_BUILD_DIR", None)
    with tempfile.TemporaryDirectory(prefix="fw-queue-upgrade-") as temp:
        work = Path(temp).resolve()
        command = [sys.executable, "-B", ROOT / "test/queue/check_installed.py", "--profile", args.profile]
        for name, (revision, variable, probe) in UPGRADES.items():
            if args.scenario is None or args.scenario == name:
                env[variable] = str(frozen_worker(ROOT, work / name, env, revision, probe))
                print(f"Testing {name} against {revision}", flush=True)
        if args.scenario:
            command.append(f"--{args.scenario}-only")
        subprocess.run(command, cwd=ROOT, check=True, env=env)


if __name__ == "__main__":
    main()
