"""A fixture server ignoring SIGTERM must fail and be reaped within a bound."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


with tempfile.TemporaryDirectory() as directory:
    fake = Path(directory) / "ignores-termination"
    fake.write_text(f"#!{sys.executable}\n" +
        "import signal, time\n"
        "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "print('READY 0', flush=True)\n"
        "while True: time.sleep(1)\n")
    fake.chmod(0o700)
    child = subprocess.Popen([sys.executable, "-B", sys.argv[1], str(fake)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
    try:
        _, errors = child.communicate(timeout=11)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.communicate(timeout=3)
        raise AssertionError("shutdown fixture hung after its child ignored SIGTERM")
    assert child.returncode != 0 and "TimeoutExpired" in errors, (child.returncode, errors)
print("Ignoring SIGTERM fails within the shutdown bound and the child is reaped")
