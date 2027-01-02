"""Local PostgreSQL base backup and one sealed WAL segment for the installed starter."""
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time
from unittest.mock import patch

import check_restore
from test_account_catalog import psql, require_owned_environment


def run(tool, *args, check=True):
    bindir = Path(os.environ["FRAMEWORK_TEST_PSQL"]).parent
    return subprocess.run([bindir / tool, *args], env={"LC_ALL": "C"}, check=check,
                          stdin=subprocess.DEVNULL, capture_output=True, timeout=45)


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").digest()


def capture():
    require_owned_environment()
    root = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent
    if (not __debug__ or root != Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"])
            or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077
            or Path(psql("ADMIN", "SHOW data_directory")).resolve() != (root / "data").resolve()
            or psql("ADMIN", "SHOW listen_addresses") or psql("ADMIN", "SHOW fsync") != "on"):
        raise RuntimeError("requires the durable, socket-only PostgreSQL fixture")
    base = root / "base"
    run("pg_basebackup", "-D", base, "-h", root / "socket", "-p", "5432", "-U", "framework_admin",
        "--no-password", "--checkpoint=fast", "-X", "fetch", "--manifest-checksums=SHA256")
    run("pg_verifybackup", base)
    return Backup(base)


class Backup:
    def __init__(self, base):
        self.base = base
        self.segment = psql("ADMIN", "SELECT pg_walfile_name(pg_create_restore_point('before_submission'))")
        assert re.fullmatch("[0-9A-F]{24}", self.segment)
        assert not (base / "pg_wal" / self.segment).exists()
        self.sealed = base.parent / self.segment

    def seal(self):
        # This tiny workload must fit in exactly one subsequent WAL file.
        # Never copy a live tail, skip a segment or assume a successful switch.
        end = psql("ADMIN", "SELECT pg_walfile_name(pg_create_restore_point('after_logout'))")
        assert end == self.segment
        assert psql("ADMIN", "SELECT pg_walfile_name(pg_switch_wal())") == end
        source = self.base.parent / "data" / "pg_wal" / end
        assert source.stat().st_size == int(psql("ADMIN", "SELECT pg_size_bytes(current_setting('wal_segment_size'))"))
        with source.open("rb") as src, self.sealed.open("xb") as dst:
            shutil.copyfileobj(src, dst)
            dst.flush()
            os.fsync(dst.fileno())
        self.checksum = digest(source)
        assert digest(self.sealed) == self.checksum

    @contextmanager
    def restore(self, *, replay):
        with tempfile.TemporaryDirectory(prefix="fwpg-", dir="/tmp") as directory:
            root = Path(directory)
            data = shutil.copytree(self.base, root / "data")
            run("pg_verifybackup", data)
            if replay:
                dest = data / "pg_wal" / self.segment
                shutil.copyfile(self.sealed, dest)
                assert digest(dest) == self.checksum
            socket = root / "socket"
            socket.mkdir(mode=0o700)
            with patch.dict(os.environ, FRAMEWORK_TEST_SOCKET=str(socket), FRAMEWORK_TEST_TREE_ROOT=str(root)):
                for key, role in (("ADMIN", "admin"), ("MIGRATION", "migrator"), ("APP", "app"),
                                  ("ACCOUNT", "account"), ("SETUP", "account_setup")):
                    os.environ[f"FRAMEWORK_TEST_{key}_URI"] = check_restore.login("framework_" + role)
                os.environ["FRAMEWORK_DATABASE_URL"] = os.environ["FRAMEWORK_TEST_APP_URI"]
                os.environ["FRAMEWORK_MIGRATION_DATABASE_URL"] = os.environ["FRAMEWORK_TEST_MIGRATION_URI"]
                require_owned_environment()
                with restored_server(root, socket, data) as copy:
                    yield copy


class Copy:
    maintenance = "local all framework_admin,framework_migrator trust\n"
    runtime = ("framework_account", "framework_owner_notes", "framework_queue_worker")

    def __init__(self, hba):
        self.hba = hba
        hba.write_text(self.maintenance + "local all all reject\n")

    def probe(self, role):
        return run("psql", "-XAtw", "-d", check_restore.login(role), "-c", "SELECT 1", check=False)

    def require_closed(self):
        for role in self.runtime:
            attempt = self.probe(role)
            assert attempt.returncode and b"pg_hba.conf" in attempt.stderr

    def admit(self, exe, acknowledged):
        self.require_closed()
        if check_restore.snapshot(exe) != acknowledged or check_restore.session_counts() != "0|0|0":
            return False
        self.hba.write_text(self.maintenance + "local framework_test " + ",".join(self.runtime)
                            + " trust\nlocal all all reject\n")
        assert psql("ADMIN", "SELECT pg_reload_conf()") == "t"
        deadline = time.monotonic() + 5
        for role in self.runtime:
            while self.probe(role).returncode:
                assert time.monotonic() < deadline, "restored role not available"
                time.sleep(0.05)
        return True


@contextmanager
def restored_server(root, socket, data):
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    copy = Copy(root / "access.conf")
    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        run("pg_ctl", "-D", data, "-l", root / "server.log", "-w", "-t", "30", "start", "-o",
            f"-h '' -k {socket} -p 5432 -c unix_socket_permissions=0700 -c hba_file={copy.hba}")
        assert Path(psql("ADMIN", "SHOW data_directory")).resolve() == data.resolve()
        assert psql("ADMIN", "SELECT NOT pg_is_in_recovery() AND current_setting('listen_addresses')=''") == "t"
        yield copy
    finally:
        try:
            if (data / "postmaster.pid").exists():
                run("pg_ctl", "-D", data, "-m", "immediate", "-w", "-t", "15", "stop")
        finally:
            signal.signal(signal.SIGTERM, previous)
