"""Run installed queue scenarios against separately built, pinned worker binaries."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test"))
from compatibility_sources import PUBLIC_BASELINE, revision_pair, unpack_revision

# Only --historical tests revisions preceding the respective routing features.
UPGRADES = {
    "routes": ("789e0f31d6e964ad587b3800a83c9f23789eb4a0",
               "QUEUE_ROUTE_FROZEN_PROBE", "test/queue_routes/legacy_probe.ml"),
    "routed-chain": ("1659c98b4cbe7569a799b89888c4e461a2d452c4",
                     "QUEUE_ROUTED_CHAIN_FROZEN", "test/queue_routed_chain/legacy_routed_probe.ml"),
    "routed-batch": ("52e463035c2458e73579cb9dc3eab898c6022498",
                     "QUEUE_ROUTED_BATCH_FROZEN", "test/queue_routed_batch/legacy_routed_probe.ml"),
}
PACKAGES = ["framework-core", "framework-db", "framework-queue"]


def install_baseline(baseline, stage, env):
    options = ["--root", ".", "--profile", "release"]
    subprocess.run(["dune", "build", *options, "-j", "1", "--only-packages", ",".join(PACKAGES),
                    *[p + ".install" for p in PACKAGES]], cwd=baseline, env=env, check=True, timeout=300)
    subprocess.run(["dune", "install", *options, "--prefix", stage, *PACKAGES],
                   cwd=baseline, env=env, check=True, timeout=60)


def frozen_worker(app, stage, installed, probe):
    app.mkdir()
    for library in ("framework-core", "framework-db", "framework-queue.declaration",
                    "framework-queue.bootstrap", "framework-queue.worker"):
        resolved = subprocess.check_output(["ocamlfind", "query", library], cwd=app, env=installed,
                                           text=True, timeout=10).strip()
        if not Path(resolved).resolve().is_relative_to(stage / "lib"):
            raise RuntimeError(f"{library} resolved outside the pinned install")

    shutil.copyfile(probe, app / "legacy_probe.ml")
    (app / "dune-project").write_text("(lang dune 3.20)\n(implicit_transitive_deps false)\n")
    (app / "dune").write_text("""(executable
 (name legacy_probe)
 (libraries framework-db framework-queue.declaration framework-queue.bootstrap framework-queue.worker
            caqti-eio eio_main digestif.ocaml))
""")
    subprocess.run(["dune", "build", "--root", ".", "--profile", "release", "-j", "1", "legacy_probe.exe"],
                   cwd=app, env=installed, check=True, timeout=120)
    return app / "_build/default/legacy_probe.exe"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release",
                        help="profile for the new installation; the old worker always uses release")
    parser.add_argument("--historical", action="store_true",
                        help="require the three pre-import worker revisions in their original history")
    modes = parser.add_mutually_exclusive_group()
    for name in UPGRADES:
        modes.add_argument(f"--{name}-only", dest="scenario", action="store_const", const=name,
                           help=f"run only the installed {name} scenario")
    args = parser.parse_args()
    env = os.environ.copy()
    env.pop("DUNE_BUILD_DIR", None)
    env.pop("OCAMLPATH", None)
    for _, variable, _ in UPGRADES.values():
        env.pop(variable, None)
    with tempfile.TemporaryDirectory(prefix="fw-queue-upgrade-") as temp:
        work = Path(temp).resolve()
        candidate = work / "candidate"
        head = None
        for name, (old, variable, probe) in UPGRADES.items():
            if args.scenario and args.scenario != name:
                continue
            pin, revision = revision_pair(ROOT, old if args.historical else PUBLIC_BASELINE)
            if head is None:
                head = revision
                unpack_revision(ROOT, head, candidate)
            elif head != revision:
                raise SystemExit("Candidate changed during worker qualification")
            baseline, stage = work / pin, work / ("stage-" + pin)
            if not baseline.exists():
                unpack_revision(ROOT, pin, baseline)
                install_baseline(baseline, stage, env)
            installed = dict(env, OCAMLPATH=str(stage / "lib"))
            # The pre-import revisions predate their own probe sources.
            source = (candidate if args.historical else baseline) / probe
            env[variable] = str(frozen_worker(work / name, stage, installed, source))
            print(f"Testing {name} against {pin}, candidate {head}", flush=True)
        command = [sys.executable, "-B", candidate / "test/queue/check_installed.py",
                   "--profile", args.profile]
        if args.scenario:
            command.append(f"--{args.scenario}-only")
        subprocess.run(command, cwd=candidate, check=True, env=env)


if __name__ == "__main__":
    main()
