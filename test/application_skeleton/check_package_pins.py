"""Resolve generated opam manifests with local framework metadata and no installation."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--generator", type=Path, required=True)
    parser.add_argument("--opam-root", type=Path)
    parser.add_argument("--switch")
    parser.add_argument("--locked", action="store_true", help="also check the pinned Darwin lock")
    args = parser.parse_args()
    generator = args.generator.resolve(strict=True)
    root = Path(__file__).resolve().parents[2]
    common = ["opam", "install", "--dry-run", "--yes", "--assume-depexts"]
    if args.opam_root is not None:
        common += ["--root", str(args.opam_root.resolve())]
    if args.switch:
        common += ["--switch", args.switch]

    profiles = [
        ("plain", []),
        ("indexes", ["--online-indexes"]),
        ("flags", ["--feature-flags"]),
        ("accounts", ["--authenticated"]),
        ("recovery", ["--authenticated", "--recovery"]),
        ("combined", ["--templates", "--online-indexes", "--authenticated", "--registration", "--recovery", "--frontend", "--feature-flags"]),
    ]
    with tempfile.TemporaryDirectory(prefix="framework-opam-pins-") as temp:
        work = Path(temp)
        packages = []
        for manifest in sorted(root.glob("framework-*.opam")):
            # Keep each local package in its own directory so opam sees exactly its metadata.
            local = work / manifest.stem
            local.mkdir()
            shutil.copyfile(manifest, local / manifest.name)
            packages.append(local)
        for name, flags in profiles:
            app = work / ("app-" + name)
            app.mkdir()
            preview = subprocess.check_output([generator, name, *flags, "--preview", "--json"], cwd=work)
            files = {entry["path"]: entry["content"] for entry in json.loads(preview)["data"]["files"]}
            for suffix in (".opam", ".opam.locked"):
                filename = app.name + suffix
                (app / filename).write_text(files[filename])
            packages.append(app)
        for mode in ([[], ["--locked"]] if args.locked else [[]]):
            result = subprocess.run([*common, *mode, *packages], capture_output=True, text=True, timeout=100)
            if result.returncode:
                raise SystemExit("opam dry-run failed:\n" + (result.stdout + result.stderr)[-2000:])
            kind = "locked" if mode else "direct"
            print(f"opam resolved all {len(profiles)} generated {kind} manifests.")


if __name__ == "__main__":
    main()
