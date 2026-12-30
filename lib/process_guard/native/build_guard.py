"""Build the process guard and record the exact build inputs."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess

FLAGS = ["-std=c11", "-Wall", "-Wextra", "-Werror"]


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("compiler", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    target = Path("framework-process-guard")
    input_files = [Path(__file__), args.source]
    inputs = {file.name: sha256(file) for file in input_files}
    subprocess.run([*args.compiler[1:], *FLAGS, args.source, "-o", target], check=True)
    digest = sha256(target)
    if {file.name: sha256(file) for file in input_files} != inputs:
        raise SystemExit("Process guard build input changed")
    Path("process_guard_digest.ml").write_text(f'let sha256 = "{digest}"\n', encoding="ascii")
    provenance = {"schema_version": 1, "profile": "process_guard_v1", "guard_sha256": digest,
                  "inputs_sha256": inputs}
    Path("provenance-v1.json").write_text(json.dumps(provenance, sort_keys=True) + "\n", encoding="ascii")


if __name__ == "__main__":
    main()
