"""A socket-only, read-only copy of the owned authority at one backup point."""
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import subprocess

from test_account_catalog import require_owned_environment


@contextmanager
def authority_standby(label="authority-copy"):
    require_owned_environment()
    primary = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    bindir = Path(os.environ["FRAMEWORK_TEST_PSQL"]).parent
    data = primary.parent / label
    socket = primary.parent / (label + "-socket")
    socket.mkdir(mode=0o700)

    def run(*args, timeout=60):
        return subprocess.run(args, check=True, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=timeout).stdout.strip()

    run(bindir / "pg_basebackup", "-D", data, "-h", primary, "-p", "5432",
        "-U", "framework_admin", "--no-password", "-X", "stream", "--checkpoint=fast")
    (data / "standby.signal").touch()
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        run(bindir / "pg_ctl", "-D", data, "-w", "-t", "40", "-l", primary.parent / (label + ".log"),
            "start", "-o", f"-h '' -k {socket} -p 5432 -c unix_socket_permissions=0700")
        assert run(bindir / "psql", "-XAtw", "-h", socket, "-p", "5432", "-U", "framework_admin",
                   "-d", "postgres", "-c", "SELECT pg_is_in_recovery() AND current_setting('listen_addresses')=''") == "t"
        yield socket
    finally:
        try:
            if (data / "postmaster.pid").exists():
                run(bindir / "pg_ctl", "-D", data, "-w", "-t", "15", "-m", "immediate", "stop", timeout=20)
        finally:
            signal.signal(signal.SIGTERM, previous)
