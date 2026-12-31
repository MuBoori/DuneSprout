"""Rehearse recovery of synthetic starter data in two harness-owned clusters."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import select
import signal
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch
from urllib.parse import urlencode

from test_native import ROOT, execute, register
from test_account_catalog import cli, psql, require_owned_environment
from test_authenticated import generate_auth
from test_generator import installed


def login(user):
    return "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                             dbname="framework_test", user=user))


def worker(app):
    command = [app / "_build/default/bootstrap/main.exe", "queue:work", "ping", "1"]
    settings = {key: value for key, value in os.environ.items() if not key.startswith(("PG", "FRAMEWORK_"))}
    settings.update(FRAMEWORK_ENV="test", FRAMEWORK_QUEUE_WORKER_DATABASE_URL=login("framework_queue_worker"))
    return command, settings


def worker_once(app):
    command, settings = worker(app)
    return subprocess.run(command, env=settings, capture_output=True, text=True,
                          timeout=20, check=True).stdout


def recover_worker(app):
    # The durable lease survives interruption. Retry empty polls only.
    deadline = time.monotonic() + 45
    while True:
        reply = worker_once(app)
        if "done" in reply:
            return
        assert "empty" in reply and time.monotonic() < deadline
        time.sleep(1)


def crash_before_commit(app):
    # Hold the fixture effect table while the worker claims a lease. Kill
    # only the child we started, once PostgreSQL confirms it reached INSERT.
    lock = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with subprocess.Popen(lock, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
        try:
            holder.stdin.write("BEGIN; LOCK TABLE effects IN ACCESS EXCLUSIVE MODE; SELECT 'locked';\n")
            holder.stdin.flush()
            assert select.select([holder.stdout], [], [], 5)[0] and holder.stdout.readline() == "locked\n"
            command, settings = worker(app)
            with subprocess.Popen(command, env=settings, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL) as child:
                try:
                    deadline = time.monotonic() + 8
                    while psql("ADMIN", """SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                            WHERE a.usename='framework_queue_worker' AND l.relation='effects'::regclass
                            AND l.mode='RowExclusiveLock' AND NOT l.granted""") != "1":
                        if child.poll() is not None or time.monotonic() >= deadline:
                            raise RuntimeError("worker never reached the effect transaction")
                        time.sleep(0.02)
                finally:
                    child.kill()
                    child.wait(timeout=5)
                assert child.returncode == -signal.SIGKILL
        finally:
            holder.stdin.close()
            if holder.wait(timeout=5):
                raise RuntimeError("could not release the fixture lock")


def snapshot(executable):
    ledger = cli("migrate:status", executable=executable)
    assert ledger and all(row["state"] == "applied" for row in ledger)
    manifest = [(row["version"], row["checksum"]) for row in ledger]
    rows = {}
    for table in ("fw_accounts", "fw_owner_notes", "fw_jobs", "fw_native_items",
                  "fw_native_receipts", "effects", "framework_internal.framework_migrations"):
        # Fixed fixture tables only. Never print account rows or verifiers.
        values = psql("MIGRATION", f"SELECT row_to_json(t)::text FROM {table} t ORDER BY 1")
        rows[table] = [len(values.splitlines()), hashlib.sha256(values.encode()).hexdigest()]
    return {"manifest": hashlib.sha256(json.dumps(manifest).encode()).hexdigest(), "rows": rows}


def archive(mode, path):
    tools = Path(os.environ["FRAMEWORK_TEST_PSQL"]).parent
    connection = ["-w", "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-p", "5432",
                  "-U", "framework_migrator", "-d", "framework_test"]
    if mode == "backup":
        command = [tools / "pg_dump", *connection, "-Fc", "-Z0", "--file", path]
    else:
        command = [tools / "pg_restore", *connection, "--single-transaction", "--exit-on-error", path]
    subprocess.run(command, env={"LC_ALL": "C"}, check=True, timeout=45)


def dump_digest(path):
    if (path.is_symlink() or not path.is_file() or path.stat().st_uid != os.getuid()
            or path.stat().st_mode & 0o077 or not path.stat().st_size):
        raise RuntimeError("expected a nonempty private dump")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def drill(mode, app, transfer):
    require_owned_environment()
    if not __debug__ or Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) != Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent:
        raise RuntimeError("requires the isolated PostgreSQL process tree and assertions")
    if transfer.is_symlink() or transfer.stat().st_uid != os.getuid() or transfer.stat().st_mode & 0o077:
        raise RuntimeError("expected a private fixture directory")
    dump, state = transfer / "backup.dump", transfer / "snapshot.json"
    executable = app / "_build/default/bootstrap/main.exe"
    producer = app / "_build/default/probe/native_dispatch.exe"
    runtime = dict(FRAMEWORK_OWNER_NOTES_DATABASE_URL=login("framework_owner_notes"))
    assert psql("ADMIN", "SHOW fsync") == "on"
    assert psql("ADMIN", "SELECT count(*) FROM pg_tables WHERE schemaname='public'") == "0"
    psql("ADMIN", """CREATE ROLE framework_owner_notes LOGIN; CREATE ROLE framework_queue_worker LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_owner_notes, framework_queue_worker""")

    if mode == "backup":
        if any(transfer.iterdir()):
            raise RuntimeError("expected an empty fixture directory")
        cli("migrate", executable=executable)
        for grants in ("account-grants.sql", "owner-notes-grants.sql", "native-job-grants.sql"):
            psql("MIGRATION", (app / "config" / grants).read_text())
        psql("MIGRATION", """CREATE TABLE effects(id bigint PRIMARY KEY);
            GRANT INSERT,SELECT ON effects TO framework_queue_worker""")
        for name in ("first", "second"):
            subprocess.run([executable, "account:setup", name + "@example.test"],
                           input=secrets.token_urlsafe(24).encode(), capture_output=True, timeout=20,
                           env=dict(os.environ, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"]),
                           check=True)
        psql("MIGRATION", """INSERT INTO fw_owner_notes(owner_id,revision,body)
            SELECT id,1,'synthetic note ' || id FROM fw_accounts""")
        key = execute(app, producer, "commit", **runtime).strip()
        assert "done" in worker_once(app)
        execute(app, producer, "standalone", **runtime)
        crash_before_commit(app)
        assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active AND state=1 AND attempt=1") == "1"
        before = snapshot(executable)
        assert [before["rows"][name][0] for name in ("fw_accounts", "fw_owner_notes", "fw_jobs",
                "fw_native_items", "fw_native_receipts", "effects")] == [2, 2, 2, 2, 1, 1]
        archive(mode, dump)
        state.write_text(json.dumps([key, before, dump_digest(dump)]))
        return

    key, before, digest = json.loads(state.read_text())
    if dump_digest(dump) != digest:
        raise RuntimeError("fixture dump changed between clusters")
    started = time.monotonic()
    archive(mode, dump)
    assert snapshot(executable) == before, "row or migration mismatch after restore"
    assert psql("ADMIN", """SELECT NOT has_table_privilege('framework_owner_notes','effects','INSERT')
        AND NOT has_table_privilege('framework_queue_worker','fw_jobs','INSERT')
        AND NOT has_column_privilege('framework_owner_notes','fw_native_receipts','work_item_id','INSERT')
        AND NOT has_table_privilege('framework_queue_worker','fw_owner_notes','SELECT')""") == "t"
    execute(app, producer, "status", key, **runtime)
    recover_worker(app)
    recovered = snapshot(executable)
    execute(app, producer, "replay", **runtime)
    assert "empty" in worker_once(app)
    final = snapshot(executable)
    assert recovered == final, "duplicate dispatch changed durable state"
    assert final["manifest"] == before["manifest"]
    for name in ("fw_accounts", "fw_owner_notes", "fw_native_items", "framework_internal.framework_migrations"):
        assert final["rows"][name] == before["rows"][name]
    assert [final["rows"][name][0] for name in ("fw_jobs", "fw_native_receipts", "effects")] == [2, 2, 2]
    assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active") == "0"
    assert psql("MIGRATION", """SELECT count(*),count(DISTINCT r.work_item_id),count(DISTINCT e.id)
        FROM fw_native_receipts r JOIN fw_native_items i ON i.id=r.work_item_id
        JOIN effects e ON e.id=i.original_job_id""") == "2|2|2"
    print(json.dumps(dict(manifest=before["manifest"], restored_counts={k: v[0] for k, v in before["rows"].items()},
                          final_receipts=final["rows"]["fw_native_receipts"][0],
                          final_effects=final["rows"]["effects"][0],
                          restore_and_replay_seconds=round(time.monotonic() - started, 3))))


def qualify(app, env, profile):
    # Register the same typed producer and worker exercised by test_native.
    with patch.dict(os.environ, env, clear=True):
        register(app, profile)
    with tempfile.TemporaryDirectory(prefix="fw-restore-") as transfer:
        for mode in ("backup", "restore"):
            subprocess.run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--fsync", "--owned-tree",
                            sys.executable, "-B", __file__, mode, app, transfer], env=env, check=True, timeout=180)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("requires assertions")
    os.umask(0o077)
    if sys.argv[1:2] in (["backup"], ["restore"]):
        drill(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]))
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--profile", required=True, choices=("dev", "release"))
        installed(parser.parse_args().profile, generate_project=generate_auth, qualify=qualify,
                  extra_packages=("framework-auth", "framework-crypto"))
