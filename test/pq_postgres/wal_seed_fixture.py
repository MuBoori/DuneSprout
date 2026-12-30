"""Resolve an owned standby's pre-consistency WAL gap without opening a relay."""
from contextlib import contextmanager
import hashlib
import os
import re
import select
import shutil
import stat
import subprocess
from time import monotonic

from wal_floor_authority import floor_authority
from wal_receiver_observer_fixture import startup_fields, write_config
from wal_stream_fixture import until

WAL_SEGMENT = 16 * 1024 * 1024
LSN = re.compile(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}")


def lsn(value):
    if not LSN.fullmatch(value):
        raise RuntimeError("Backup manifest contains an invalid WAL position")
    high, low = value.split("/")
    return (int(high, 16) << 32) | int(low, 16)


class Hot_seed:
    def __init__(self, work, pg, call, sql, env, local, port):
        self.work, self.pg, self.call, self.sql = work, pg, call, sql
        self.env, self.local, self.port = env, local, port
        self.original = work / "verified-hot-seed"
        self.wal = work / "verified-boot-wal"

    def prepare(self, incomplete):
        if self.sql("SHOW wal_segment_size") != "16MB":
            raise RuntimeError("Owned seed qualification needs default WAL segments")
        data = self.work / "db"
        if (any((data / "pg_tblspc").iterdir()) or (data / "pg_wal").is_symlink()
                or any(path.is_symlink() for path in data.rglob("*"))):
            raise RuntimeError("Owned seed source must be a private self-contained cluster")
        self.system, self.timeline = self.sql("""
            SELECT (pg_control_system()).system_identifier, (pg_control_checkpoint()).timeline_id
        """).split("|")
        backup = subprocess.Popen([
            self.pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", self.local,
            "-p", str(self.port), "-U", "fw_admin", "-d", "postgres",
        ], cwd=self.work, env=self.env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)

        def query(statement):
            backup.stdin.write((statement + ";\n").encode("ascii"))
            backup.stdin.flush()
            end = monotonic() + 10
            raw = bytearray()
            while len(raw) <= 4096 and monotonic() < end:
                remaining = max(0, end - monotonic())
                if not select.select((backup.stdout,), (), (), remaining)[0]:
                    break
                chunk = os.read(backup.stdout.fileno(), 4096 - len(raw))
                if not chunk:
                    break
                raw.extend(chunk)
                if raw.endswith(b"\n") and raw.count(b"\n") == 1:
                    return raw[:-1].decode("ascii")
            raise RuntimeError("Owned backup session did not produce one bounded result")

        try:
            start = query("SELECT pg_backup_start('owned seed qualification', true)")
            # The owned cluster has no application traffic or tablespaces.
            # Use PostgreSQL's on-line backup contract and exclude ephemeral
            # state and live WAL from this source copy.
            excluded = {"postmaster.pid", "postmaster.opts", "pg_wal",
                        "pg_stat_tmp", "pg_dynshmem", "pg_notify", "pg_replslot", "pg_serial",
                        "pg_snapshots", "pg_subtrans", "pg_stat", "pg_logical"}

            def omit_root(directory, _):
                return excluded if directory == str(data) else ()

            shutil.copytree(data, self.original, ignore=omit_root)
            for name in excluded - {"postmaster.pid", "postmaster.opts", "pg_logical"}:
                (self.original / name).mkdir(mode=0o700)
            (self.original / "pg_wal/archive_status").mkdir(mode=0o700)
            (self.original / "pg_logical").mkdir(mode=0o700)
            (self.original / "pg_logical/mappings").mkdir(mode=0o700)
            (self.original / "pg_logical/snapshots").mkdir(mode=0o700)
            self.sql("SELECT pg_switch_wal()")
            self.sql("INSERT INTO public.fw_wal_marker VALUES(16, 'during owned hot backup')")
            end, label, mapping = query("""
                SELECT lsn || '|' || encode(convert_to(labelfile,'UTF8'),'hex') || '|' || octet_length(spcmapfile)
                FROM pg_backup_stop(false)
            """.replace("\n", " ")).split("|")
            if mapping != "0":
                raise RuntimeError("Cannot qualify backup of external tablespaces")
            (self.original / "backup_label").write_bytes(bytes.fromhex(label))
            backup.communicate(timeout=5)
            if backup.returncode != 0:
                raise RuntimeError("Owned local backup session did not exit cleanly")
        finally:
            if backup.poll() is None:
                backup.kill()
                backup.communicate(timeout=5)
            backup.stdout.close()
            backup.stderr.close()
        self.sql("SELECT pg_switch_wal()")
        self.wal_start, self.wal_end = start, end
        low = lsn(start) // WAL_SEGMENT
        high = (lsn(end) - 1) // WAL_SEGMENT
        timeline = int(self.timeline)
        if not 1 <= high - low <= 4:
            raise RuntimeError("Fixture did not produce a bounded multi-segment backup")
        self.wal.mkdir(mode=0o700)
        boot_segments = [
            self.wal / f"{timeline:08X}{segment // 256:08X}{segment % 256:08X}"
            for segment in range(low, high + 1)
        ]
        for name in boot_segments:
            source = self.work / "db/pg_wal" / name.name
            info = source.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_size != WAL_SEGMENT:
                raise RuntimeError("Boot WAL segment is missing or incomplete")
            shutil.copyfile(source, name)
            name.chmod(0o600)

        self.assert_incomplete(boot_segments[-1])
        self.boot_segments = boot_segments
        self.inventory = {
            path.relative_to(self.work): self.checksum(path)
            for parent in (self.original, self.wal) for path in parent.rglob("*") if path.is_file()
        }
        self.verify()
        self.assert_changed_seed_refused()
        self.copy(incomplete, complete=False)

    @staticmethod
    def checksum(path):
        with path.open("rb") as source:
            return hashlib.file_digest(source, "sha256").digest()

    def wal_command(self):
        return [self.pg / "pg_waldump", "--quiet", "--path", self.wal,
                "--timeline", self.timeline, "--start", self.wal_start, "--end", self.wal_end]

    def verify(self):
        for name, digest in self.inventory.items():
            source = self.work / name
            if not stat.S_ISREG(source.lstat().st_mode) or self.checksum(source) != digest:
                raise RuntimeError("Owned seed inventory no longer matched the retained snapshot")
        control = self.call([self.pg / "pg_controldata", self.original])
        for label, expected in (
            ("Database system identifier", self.system),
            ("Latest checkpoint's TimeLineID", self.timeline),
        ):
            if re.findall(rf"^{re.escape(label)}:\s*(\d+)$", control, re.MULTILINE) != [expected]:
                raise RuntimeError("Offline control identity differed from the authoritative primary")
        self.call(self.wal_command(), timeout=20)

    def assert_changed_seed_refused(self):
        label = self.original / "backup_label"
        original = label.read_bytes()
        label.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        try:
            try:
                self.verify()
            except RuntimeError as error:
                if str(error) != "Owned seed inventory no longer matched the retained snapshot":
                    raise
            else:
                raise RuntimeError("Fixture accepted a modified backup label")
        finally:
            label.write_bytes(original)

    def assert_incomplete(self, last):
        withheld = self.work / "retained-boot-wal"
        last.rename(withheld)
        try:
            result = subprocess.run(self.wal_command(), cwd=self.work, env=self.env,
                                    capture_output=True, timeout=15)
            if result.returncode == 0 or b"could not find file" not in result.stderr:
                raise RuntimeError("Stock WAL decoder did not diagnose missing boot WAL")
        finally:
            withheld.rename(last)

    def copy(self, target, *, complete):
        shutil.copytree(self.original, target)
        for source in self.boot_segments if complete else self.boot_segments[:-1]:
            shutil.copyfile(source, target / "pg_wal" / source.name)
            (target / "pg_wal" / source.name).chmod(0o600)


def scenario(owner, physical_bundle, digest, sql_bundle, sql_digest, seed):
    def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                 standby, local_relay, standby_sql, active_replication, sent_replayed,
                 committed, replication_empty):
        if (seed.system, seed.timeline) != (system, timeline):
            raise RuntimeError("Verified seed did not match the independently pinned primary")
        other = "2" if system == "1" else "1"
        with floor_authority(work, pg, call, system, other, timeline, "fw_wal_receiver") as authority:
            config = work / "seed-listener.conf"
            endpoint = local_relay / ".s.PGSQL.5432"
            fields = startup_fields(authority, work, local_relay, physical_bundle, digest,
                                    sql_bundle, sql_digest, system, timeline, retries=0)
            write_config(config, fields)

            def check_seed(status, output, changed=None):
                write_config(config, fields | (changed or {}))
                try:
                    with config.open("rb") as source:
                        check = subprocess.run([owner, "--check-seed"], cwd=work, env=env,
                                               stdin=source, capture_output=True, timeout=6)
                    if (check.returncode, check.stdout, check.stderr) != (status, b"", output):
                        raise RuntimeError(f"Unexpected seed readiness decision: {check.returncode}, {check.stderr!r}")
                finally:
                    write_config(config, fields)

            def startup():
                call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)

            def stop_standby():
                if (standby / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "stop"], timeout=20)

            def connections():
                return (work / "server.log").read_bytes().count(b"connection received: host=127.0.0.1")

            @contextmanager
            def listener():
                with config.open("rb") as source:
                    child = subprocess.Popen([owner, "--listen-observed"], cwd=work, env=env,
                                             stdin=source, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                try:
                    until(lambda: endpoint.is_socket() or child.poll() is not None,
                          "Seed listener did not bind its private socket")
                    if child.poll() is not None:
                        raise RuntimeError("Seed listener exited before binding")
                    yield child
                finally:
                    try:
                        if child.poll() is None:
                            child.terminate()
                            child.communicate(timeout=7)
                    finally:
                        if child.poll() is None:
                            child.kill()
                            child.communicate(timeout=4)
                        child.stderr.close()
                        stop_standby()

            before = connections()
            with listener() as child:
                startup()
                _, error = child.communicate(timeout=18)
                if (child.returncode, error) != (1, b"wal_listener observer_unavailable\n"):
                    raise RuntimeError(f"Incomplete seed produced unexpected admission: {child.returncode}, {error!r}")
                check_seed(1, b"wal_seed observer_unavailable\n")
                if standby_sql("SELECT pg_is_in_recovery()") is not None:
                    raise RuntimeError("Incomplete standby accepted SQL before consistency")
                log = (work / "standby.log").read_bytes()
                if b"consistent recovery state reached" in log:
                    raise RuntimeError("Incomplete seed reached consistency without complete boot WAL")
                if connections() != before or not replication_empty():
                    raise RuntimeError("Incomplete seed caused upstream transport")
            print("Owned incomplete backup waited for boot WAL and was refused before upstream TCP.", flush=True)

            # Stage from the retained verified original, leaving the attempted
            # incomplete copy intact for inspection. Only the owned fixture
            # reuses the private listener directories across the handoff.
            seed.verify()
            attempted = standby.with_name("unready-standby")
            standby.rename(attempted)
            seed.copy(standby, complete=True)
            for name in ("postgresql.auto.conf", "pg_hba.conf", "standby.signal"):
                shutil.copyfile(attempted / name, standby / name)
            startup()
            try:
                until(lambda: standby_sql("SELECT pg_is_in_recovery() AND current_setting('transaction_read_only')='on'") == "t",
                      "Verified boot WAL did not reach readable recovery without transport")
                check_seed(0, b"wal_seed ready\n")
                primary_observer = work / "local"
                if port != 5432:
                    (primary_observer / ".s.PGSQL.5432").symlink_to(f".s.PGSQL.{port}")
                call([pg / "pg_ctl", "-D", work / "db", "reload"])

                def primary_view_refuses():
                    try:
                        return call([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1",
                                     "-h", primary_observer, "-p", str(port), "-U", "fw_wal_observer",
                                     "-d", "fw_wal_observer_db", "-c",
                                     "SELECT count(*) FROM public.fw_wal_seed_readiness"], timeout=5) == "0"
                    except RuntimeError:
                        return False

                until(primary_view_refuses, "Primary did not expose the empty readiness view to its permitted observer")
                check_seed(1, b"wal_seed observer_binding_missing\n",
                           {"observer_directory": primary_observer})
                other_fields = {"system_identifier": other}
                check_seed(1, b"wal_seed observer_binding_missing\n", other_fields)
                if connections() != before or not replication_empty():
                    raise RuntimeError("Seed preflight opened upstream transport")
                if standby_sql("""
                    SELECT string_agg(value, ',' ORDER BY id) FROM public.fw_wal_marker WHERE id IN (1,16)
                """) != "physical baseline,during owned hot backup":
                    raise RuntimeError("Qualified seed did not expose the baseline and boot-WAL marker")
                with listener() as child:
                    until(active_replication, "Installed observer did not admit the ready standby")
                    fence = committed(15, "replay after seed readiness")
                    until(lambda: sent_replayed(fence), "New commit did not receive and replay after seed handoff")
                    if (standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=15")
                            != "replay after seed readiness" or connections() != before + 1):
                        raise RuntimeError("Seed handoff did not establish the one authorized WAL session")
                    child.terminate()
                    _, error = child.communicate(timeout=7)
                    if (child.returncode, error) != (0, b"wal_listener stopped\n"):
                        raise RuntimeError("Qualified seed listener did not stop cleanly")
                    until(replication_empty, "Seed handoff left an upstream sender")
                    if endpoint.exists():
                        raise RuntimeError("Seed handoff left the private listener socket")
                print("Verified boot WAL reached read-only recovery offline; the installed observer then admitted and replayed a fresh commit.", flush=True)
            finally:
                stop_standby()
    return exercise
