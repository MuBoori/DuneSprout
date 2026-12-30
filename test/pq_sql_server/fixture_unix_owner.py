"""Give one owned Unix receiver socket to the staged (Linux bridge) consumer."""
import socket
import subprocess
import sys
from pathlib import Path

directory, config, *owner = sys.argv[1:]
endpoint = Path(directory) / ".s.PGSQL.5432"
ready = Path(directory) / "owner-ready"
if endpoint.exists() or ready.exists():
    raise RuntimeError("Owned listener path already occupied")
try:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(str(endpoint))
        endpoint.chmod(0o600)
        listener.listen(1)
        listener.settimeout(15)
        ready.touch()
        accepted, _ = listener.accept()
        with accepted, open(config, "rb") as inputs:
            result = subprocess.run(owner, stdin=inputs, stdout=accepted, stderr=subprocess.PIPE, timeout=57)
            sys.stderr.buffer.write(result.stderr)
            raise SystemExit(result.returncode)
finally:
    ready.unlink(missing_ok=True)
    endpoint.unlink(missing_ok=True)
