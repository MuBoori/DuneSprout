"""Offline validation of the isolated bridge's authorized backup transfer."""
import hashlib
import io
from pathlib import Path
import stat
import sys
import tempfile
import tarfile
import unittest

from private_bridge_transfer import read_bounded, validate_backup, write_backup


def archive(extra=(), *, version=b"19\n", control=b"control"):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:", format=tarfile.USTAR_FORMAT) as bundle:
        for path, data in (("primary-db", None), ("primary-db/PG_VERSION", version),
                           ("primary-db/global", None), ("primary-db/global/pg_control", control), *extra):
            member = tarfile.TarInfo(path)
            member.mode = 0o700 if data is None else 0o600
            member.uid = member.gid = 65534
            if isinstance(data, bytes):
                member.size = len(data)
            elif data is None:
                member.type = tarfile.DIRTYPE
            else:
                member.type, member.linkname = data
            bundle.addfile(member, io.BytesIO(data) if isinstance(data, bytes) else None)
    return output.getvalue()


class Transfer(unittest.TestCase):
    def test_closed_archive(self):
        self.assertEqual(len(validate_backup(archive())), 4)
        self.assertEqual(len(validate_backup(archive((("primary-db/pg_hosts.conf", b"# fixture defaults"),)))), 5)

    def test_reject_unsafe_members(self):
        for path, data in [
            ("/primary-db/global/unowned", b"absolute"),
            ("primary-db/global/../../unowned", b"traversal"),
            ("standby-db/global/unowned", b"other"),
            ("primary-db/global/server.key", b"credential"),
            ("primary-db/fw-pq-private-pair.conf", b"guard"),
            ("primary-db/global/pg_control", b"duplicate"),
            ("primary-db/global/linked", (tarfile.SYMTYPE, "/private/key")),
            ("primary-db/global/linked", (tarfile.LNKTYPE, "primary-db/global/pg_control")),
            ("primary-db/global/pipe", (tarfile.FIFOTYPE, "")),
            ("primary-db/global/skipped/leaf", b"missing directory"),
            ("primary-db/pg_hosts.conf", b"private.example server.key server.pem\n"),
            ("primary-db/pg_hosts.conf", b"# comment with binary control \0\n"),
            ("primary-db/pg_hosts.conf", None),
        ]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                validate_backup(archive(((path, data),)))

    def test_required_backup_files_are_not_directories_or_empty(self):
        for malformed in (archive(version=None), archive(control=None), archive(control=b""),
                          archive(version=b"18\n"), archive(version=b"19 without newline")):
            with self.assertRaises(ValueError):
                validate_backup(malformed)

    def test_backup_bound_and_trailing_bytes(self):
        base = archive()
        with self.assertRaises(ValueError):
            validate_backup(base, limit=len(base) - 1)
        with self.assertRaises(ValueError):
            validate_backup(base + b"non-archive tail")
        with self.assertRaises(ValueError):
            validate_backup(base, max_members=3)

    def test_private_extraction_requires_a_new_destination(self):
        payload = archive()
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "standby"
            self.assertEqual(write_backup(payload, path), hashlib.sha256(payload).hexdigest())
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o700)
            self.assertEqual((path / "global/pg_control").read_bytes(), b"control")
            with self.assertRaises(ValueError):
                write_backup(payload, path)

    def test_bounded_process_pipe(self):
        def run(code, *, limit=32, timeout=2):
            return read_bounded([sys.executable, "-c", code], limit=limit, timeout=timeout)

        self.assertEqual(run("import os; os.write(1, b'a' * 32)"), b"a" * 32)
        with self.assertRaises(RuntimeError):
            run("import os; os.write(1, b'a' * 33)")
        with self.assertRaises(RuntimeError):
            run("raise SystemExit(1)")
        with self.assertRaises(RuntimeError):
            run("import time; time.sleep(3)", timeout=0.1)


if __name__ == "__main__":
    unittest.main()
