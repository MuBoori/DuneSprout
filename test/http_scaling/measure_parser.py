"""Paired parser CPU/allocation samples; run only in the agreed quiet window."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("binary", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("--quiet-window-confirmed", action="store_true")
    args = cli.parse_args()
    if not args.quiet_window_confirmed:
        cli.error("coordinate the quiet window before final timing")
    binary = args.binary.resolve()
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    with args.output.open("x") as stream:
        for round_id in range(3):
            variants = ["baseline", "candidate"] if round_id % 2 == 0 else ["candidate", "baseline"]
            for case in ("get", "headers", "post", "reject"):
                for variant in variants:
                    row = json.loads(subprocess.check_output(
                        [str(binary), variant, case, "1000000"], text=True))
                    row.update(round=round_id + 1, binary_sha256=digest)
                    stream.write(json.dumps(row) + "\n")
                    stream.flush()
    if hashlib.sha256(binary.read_bytes()).hexdigest() != digest:
        raise RuntimeError("parser binary changed")


if __name__ == "__main__":
    main()
