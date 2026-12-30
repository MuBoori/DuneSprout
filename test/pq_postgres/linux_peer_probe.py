"""Run the exact IPC admission code on a local Linux kernel using an already cached C toolchain.

The engine comes from test/pq_containers/engine.py: a checked local Unix socket named with
`--host`, a scrubbed environment (no DOCKER_* variables) and the residual line when the
socket's ownership is not enforced. The image must be an exact local `sha256:` ID; it is
never pulled.
"""
import argparse
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pq_containers"))
import engine as engine_module  # noqa: E402

_IMAGE = re.compile(r"sha256:[0-9a-f]{64}")


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--image", required=True, help="exact local image ID (sha256:<64 hex>) containing cc")
    parser.add_argument("--context", help="engine context (default: FRAMEWORK_CONTAINER_CONTEXT, then colima)")
    args = parser.parse_args(argv)
    if not _IMAGE.fullmatch(args.image):
        parser.error("use the exact local image ID, sha256:<64 lowercase hex>")
    src = Path(__file__).resolve().parent
    native = src.parents[1] / "lib/db_pq/native"
    header = (native / "ipc_peer.h").read_text()
    unit = (src / "ipc_peer_probe.c").read_text().replace('#include "ipc_peer.h"', header)
    engine = engine_module.connect(args.context)
    if engine.residuals:
        print(f"Residual {','.join(engine.residuals)}: {engine_module.NOOWNERS_STATEMENT}")
    key, token = engine_module.new_label()
    result = engine.run("run", "--pull", "never", "--rm", "-i", "--network", "none", "--read-only",
                        "--label", f"{key}={token}",
                        "--tmpfs", "/tmp:rw,exec,nosuid,size=32m", "--user", "1000:1000", "--pids-limit", "32",
                        "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--cpus", "1", "--memory", "128m",
                        args.image, "sh", "-ec",
                        "uname -sm; cc -D_GNU_SOURCE -std=c11 -Wall -Wextra -Werror -x c -o /tmp/probe -; /tmp/probe",
                        data=unit, timeout=45)
    sys.stdout.write(result.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
