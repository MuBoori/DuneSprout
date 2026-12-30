"""Bound the disposable bridge's host-mediated cold-backup transfer."""
import hashlib
import io
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tarfile
import tempfile
from time import monotonic


BACKUP_LIMIT = 96 * 1024 * 1024
ANCHOR_LIMIT = 32768
ROOT = "primary-db"
TOP = {
    "PG_VERSION", "base", "global", "pg_commit_ts", "pg_dynshmem", "pg_logical",
    "pg_multixact", "pg_notify", "pg_replslot", "pg_serial", "pg_snapshots",
    "pg_stat", "pg_stat_tmp", "pg_subtrans", "pg_tblspc", "pg_twophase", "pg_wal",
    "pg_xact", "pg_hba.conf", "pg_hosts.conf", "pg_ident.conf", "postgresql.auto.conf",
    "postgresql.conf", "postmaster.opts",
}
VERSION = f"{ROOT}/PG_VERSION"
CONTROL = f"{ROOT}/global/pg_control"
HOSTS_CONFIG = f"{ROOT}/pg_hosts.conf"
REQUIRED = {ROOT, VERSION, CONTROL}


def read_bounded(command, *, limit, timeout=20, env=None):
    output = bytearray()
    deadline = monotonic() + timeout
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          stdin=subprocess.DEVNULL, env=env) as child:
        try:
            with selectors.DefaultSelector() as wait:
                wait.register(child.stdout, selectors.EVENT_READ)
                while True:
                    remaining = deadline - monotonic()
                    if remaining <= 0 or not wait.select(remaining):
                        raise RuntimeError("owned transfer timed out")
                    block = os.read(child.stdout.fileno(), min(65536, limit + 1 - len(output)))
                    if not block:
                        break
                    output.extend(block)
                    if len(output) > limit:
                        raise RuntimeError("owned transfer exceeds the byte limit")
            if child.wait(timeout=max(0.01, deadline - monotonic())):
                raise RuntimeError("owned transfer sender refused")
        except subprocess.TimeoutExpired as error:
            raise RuntimeError("owned transfer timed out") from error
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
    return bytes(output)


def backup_members(bundle, payload, max_members):
    seen = set()
    directories = set()
    members = []
    for member in bundle:
        name = member.name
        parts = name.split("/")
        if len(members) >= max_members or name in seen or parts[0] != ROOT or any(
            part in ("", ".", "..") for part in parts
        ):
            raise ValueError("unexpected cold-backup path")
        if len(parts) > 1 and (parts[1] not in TOP or any(
            part.startswith("fw-pq-") or part.endswith((".key", ".pem", ".pk8", ".der", ".bundle"))
            for part in parts
        )):
            raise ValueError("unexpected cold-backup content")
        if member.type not in (tarfile.REGTYPE, tarfile.DIRTYPE) or member.pax_headers or member.sparse:
            raise ValueError("expected a regular cold-backup entry")
        if len(parts) > 1 and "/".join(parts[:-1]) not in directories:
            raise ValueError("cold-backup entry is missing its parent directory")
        if name in (VERSION, CONTROL):
            if not member.isreg() or member.size <= 0:
                raise ValueError("missing required cold-backup file data")
            if name == VERSION:
                marker = bundle.extractfile(member)
                if member.size != 3 or marker is None or marker.read(4) != b"19\n":
                    raise ValueError("unexpected PostgreSQL backup version")
        if name == HOSTS_CONFIG:
            if not member.isreg() or member.size > 16384:
                raise ValueError("unexpected prepared SNI configuration file")
            configuration = bundle.extractfile(member)
            content = configuration.read() if configuration is not None else b""
            if any(byte not in (9, 10, 13) and not 32 <= byte <= 126 for byte in content) or any(
                line.strip() and not line.lstrip().startswith(b"#") for line in content.splitlines()
            ):
                raise ValueError("active SNI configuration is outside the cold seed")
        if member.isdir():
            directories.add(name)
        if member.uid != 65534 or member.gid != 65534 or member.mode & 0o7022:
            raise ValueError("unexpected cold-backup ownership or permissions")
        seen.add(name)
        members.append(member)
    if not REQUIRED <= seen or not members[0].isdir() or members[0].name != ROOT:
        raise ValueError("incomplete cold-backup archive")
    end = bundle.offset
    if len(payload) % 512 or len(payload) - end < 1024 or any(memoryview(payload)[end:]):
        raise ValueError("unexpected cold-backup trailer")
    return members


def validate_backup(payload, *, limit=BACKUP_LIMIT, max_members=4096):
    if not payload or len(payload) > limit:
        raise ValueError("unexpected cold-backup size")
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:") as bundle:
        return backup_members(bundle, payload, max_members)


def write_backup(payload, destination):
    if destination.exists() or destination.is_symlink():
        raise ValueError("standby path already occupied")
    if not payload or len(payload) > BACKUP_LIMIT:
        raise ValueError("unexpected cold-backup size")
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:") as bundle:
        members = backup_members(bundle, payload, 4096)
        with tempfile.TemporaryDirectory(prefix="owned-seed-", dir=destination.parent) as temporary:
            permission_mask = os.umask(0o077)
            try:
                bundle.extractall(temporary, members=members, filter="data")
            finally:
                os.umask(permission_mask)
            (Path(temporary) / ROOT).rename(destination)
    return hashlib.sha256(payload).hexdigest()


if __name__ == "__main__":
    snapshot = sys.stdin.buffer.read(BACKUP_LIMIT + 1)
    print(write_backup(snapshot, Path("/qa/standby-db")))
