"""Rehearse recovery of synthetic starter data in two harness-owned clusters."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import socket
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
import test_account_wire as wire


PAGE = "/account/notes"
POLICY = ROOT / "config/postgresql"
# One synthetic operator decision made after the dump. Replay only this
# known change against the original identity and generation.
DISABLE = """UPDATE public.fw_accounts SET active=false, generation=generation+1
    WHERE id=2 AND active AND generation=1 AND email_key='second@example.test'"""


def enroll(exe, email):
    password = secrets.token_urlsafe(24)
    settings = wire.environment("test", FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    subprocess.run([exe, "account:setup", email], input=password.encode(), env=settings,
                   capture_output=True, timeout=20, check=True)
    return email, password


def signin(port, email, password, *, pair=None):
    if pair is None:
        pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    credentials = {"email": email, "password": password, "_token": pair["csrf"]}
    active = wire.pair_redirect(wire.request(port, "POST", "/login", form=credentials, pair=pair), "/account")
    assert all(pair[key] != active[key] for key in pair)
    wire.clean(wire.request(port, "GET", PAGE, pair=pair), 403)
    return active


def server(app, *, hold_submission=False):
    exe = app / "_build/default/bootstrap/main.exe"
    env = wire.environment("test", FRAMEWORK_ASSET_ROOT=str(app / "public"),
                           FRAMEWORK_ACCOUNTS_DATABASE_URL=login("framework_account", ack=hold_submission),
                           FRAMEWORK_OWNER_NOTES_DATABASE_URL=login("framework_owner_notes", ack=hold_submission))
    return wire.server("--port=0", env=env, exe=exe, cwd=app)


def login(user, *, ack=False):
    socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    if ack:
        require_owned_environment()
        socket_dir = socket_dir.parent / "ack"
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir),
                                             dbname="framework_test", user=user))


def worker(app, *, ack=False):
    command = [app / "_build/default/bootstrap/main.exe", "queue:work", "ping", "1"]
    settings = {key: value for key, value in os.environ.items() if not key.startswith(("PG", "FRAMEWORK_"))}
    settings.update(FRAMEWORK_ENV="test", FRAMEWORK_QUEUE_WORKER_DATABASE_URL=login("framework_queue_worker", ack=ack))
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


@contextmanager
def blocked_worker(app, *, ack=False):
    # Wait for PostgreSQL to confirm the worker reached INSERT. The caller
    # may release the lock to exercise a later interruption point.
    lock = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with subprocess.Popen(lock, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
        try:
            holder.stdin.write("BEGIN; LOCK TABLE effects IN ACCESS EXCLUSIVE MODE; SELECT 'locked';\n")
            holder.stdin.flush()
            assert select.select([holder.stdout], [], [], 5)[0] and holder.stdout.readline() == "locked\n"
            command, settings = worker(app, ack=ack)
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
                    yield holder, child
                finally:
                    child.kill()
                    child.wait(timeout=5)
                assert child.returncode == -signal.SIGKILL
        finally:
            holder.stdin.close()
            if holder.wait(timeout=5):
                raise RuntimeError("could not release the fixture lock")


def crash_before_commit(app):
    with blocked_worker(app):
        pass  # Kill the child while the effect table is still locked.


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
        command = [tools / "pg_dump", *connection, "-Fc", "-Z0",
                   "--exclude-table-data=public.fw_sessions", "--file", path]
    else:
        command = [tools / "pg_restore", *connection, "--single-transaction", "--exit-on-error", path]
    subprocess.run(command, env={"LC_ALL": "C"}, check=True, timeout=45)


def dump_digest(path):
    if (path.is_symlink() or not path.is_file() or path.stat().st_uid != os.getuid()
            or path.stat().st_mode & 0o077 or not path.stat().st_size):
        raise RuntimeError("expected a nonempty private dump")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def session_counts():
    return psql("MIGRATION", """SELECT count(*), count(account_id),
        (SELECT physical FROM fw_session_gate) FROM fw_sessions""")


def session_metadata():
    return psql("MIGRATION", """SELECT gate_key, version, capacity, floor_ms,
        (SELECT last_value FROM fw_sessions_id_seq),
        (SELECT row_to_json(f) FROM fw_form_gate f),
        (SELECT row_to_json(l) FROM fw_login_gate l)
        FROM fw_session_gate""")


def logout(port, pair):
    wire.pair_redirect(wire.request(port, "POST", "/logout", pair=pair,
                                    form={"_token": pair["csrf"]}), "/login", clear=True)


def capture_accounts():
    projection = (POLICY / "restore-account-checkpoint.sql").read_text()
    return psql("MIGRATION", f"""BEGIN; {projection}
        SELECT id,fingerprint FROM pg_temp.account_checkpoint ORDER BY id; ROLLBACK;""")


def account_review(checkpoint):
    # Bound the private COPY payload before giving it to the psql interpreter.
    rows = checkpoint.split("\n")
    if len(rows) != 2 or not all(re.fullmatch(r"[1-9][0-9]{0,18}\|[a-f0-9]{64}", row) for row in rows):
        raise ValueError("expected two synthetic account records")
    projection = (POLICY / "restore-account-checkpoint.sql").read_text()
    confirm = (POLICY / "verify-restored-accounts.sql").read_text()
    load = f"""{projection}
COPY pg_temp.retained_accounts (id, fingerprint) FROM STDIN WITH (DELIMITER '|');
{checkpoint}
\\.
"""
    # Refuse the uncorrected restore, then vary one fact at a time after
    # the known disable. All probes roll back, including the CONNECT grants.
    corrected = DISABLE + ";"
    cases = (
        ("", "P5103"),
        (corrected + "DELETE FROM pg_temp.retained_accounts WHERE id=2;", "P5103"),
        (corrected + "INSERT INTO pg_temp.retained_accounts VALUES (3,repeat('a',64));", "P5103"),
        (corrected + "INSERT INTO pg_temp.retained_accounts SELECT * FROM pg_temp.retained_accounts;", "23505"),
        (corrected + "UPDATE public.fw_accounts SET active=true WHERE id=2;", "P5103"),
        (corrected + "UPDATE public.fw_accounts SET generation=generation+1 WHERE id=1;", "P5103"),
        (corrected + "UPDATE public.fw_accounts SET credential_revision=credential_revision+1 WHERE id=1;", "P5103"),
        (corrected + "UPDATE public.fw_accounts SET email_key='changed@example.test' WHERE id=1;", "P5103"),
        (corrected + """UPDATE public.fw_accounts SET verifier=(
            SELECT verifier FROM public.fw_accounts WHERE id=2) WHERE id=1;""", "P5103"),
    )
    return load, confirm, cases


def grant_runtime_access(checkpoint):
    # Keep all normal logins out until the complete policy has passed.
    grant = """GRANT CONNECT ON DATABASE framework_test TO framework_account,
        framework_owner_notes, framework_queue_worker;"""
    check = Path(__file__).with_name("restore_access.sql").read_text()
    role_changes = (
        "GRANT framework_account TO framework_queue_worker",
        "GRANT framework_migrator TO framework_app",
        "ALTER ROLE framework_owner_notes CREATEDB",
    )
    access_changes = (
        "GRANT SELECT(body) ON fw_owner_notes TO framework_queue_worker",
        "GRANT INSERT(id) ON effects TO framework_owner_notes",
        "GRANT INSERT(payload) ON fw_jobs TO framework_queue_worker",
        "GRANT SELECT(verifier) ON fw_accounts TO framework_owner_notes",
        "GRANT SELECT(session_digest) ON fw_sessions TO PUBLIC",
        "GRANT CREATE ON SCHEMA public TO framework_queue_worker",
        "GRANT CONNECT ON DATABASE framework_test TO framework_account_setup",
        "GRANT SELECT ON fw_jobs TO framework_queue_worker WITH GRANT OPTION",
        "REVOKE INSERT(work_item_id) ON fw_native_receipts FROM framework_queue_worker",
        "GRANT USAGE ON SEQUENCE fw_accounts_id_seq TO framework_queue_worker",
        "ALTER TABLE effects OWNER TO framework_owner_notes",
        "GRANT SELECT ON framework_internal.framework_migrations TO framework_account",
        "GRANT UPDATE(checksum) ON framework_internal.framework_migrations TO framework_owner_notes",
        "GRANT USAGE ON SEQUENCE framework_internal.framework_migrations_position_seq TO PUBLIC",
        "ALTER TABLE framework_internal.framework_migrations OWNER TO framework_owner_notes",
    )
    # Table-wide grants include future columns. Compare the restored surface
    # separately from its ACLs, even when existing grants have not changed.
    surface_changes = (
        "ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator GRANT SELECT ON TABLES TO PUBLIC",
        "ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public "
        "GRANT USAGE ON SEQUENCES TO framework_queue_worker",
        "SET LOCAL ROLE framework_migrator; CREATE TABLE public.unreviewed (id bigint)",
        "SET LOCAL ROLE framework_migrator; CREATE VIEW framework_internal.extra AS SELECT 1 AS id",
        "ALTER TABLE fw_accounts ADD COLUMN unreviewed text",
        "ALTER TABLE fw_native_items DROP COLUMN pruned_job_id",
        "CREATE FUNCTION public.unreviewed() RETURNS integer LANGUAGE sql AS 'SELECT 1'",
        "ALTER TABLE fw_jobs ENABLE ROW LEVEL SECURITY",
        "CREATE POLICY dormant ON fw_jobs USING (true)",
        "CREATE TRIGGER changed BEFORE UPDATE ON effects FOR EACH ROW "
        "EXECUTE FUNCTION pg_catalog.suppress_redundant_updates_trigger()",
        "CREATE RULE no_insert AS ON INSERT TO effects DO INSTEAD NOTHING",
        "DROP TABLE effects",
    )
    for changes, code in ((role_changes, "P5101"), (access_changes, "P5102"), (surface_changes, "P5104")):
        for drift in changes:
            # Only the disposable admin can inject role and ownership changes.
            probe = f"BEGIN; {grant} {drift}; SET LOCAL ROLE framework_migrator; {check} ROLLBACK;"
            psql("ADMIN", probe, error=code)
    load, confirm, cases = account_review(checkpoint)
    for change, code in cases:
        psql("MIGRATION", f"BEGIN; {load} {grant} {change} {confirm} ROLLBACK;", error=code)
    # A revoked CONNECT privilege cannot evict an existing backend. Simulate
    # another maintenance connection arriving after session reconciliation.
    reopen = f"BEGIN; {load} {grant} {check} {DISABLE}; {confirm} COMMIT;"
    command = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
               os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as peer:
        try:
            peer.stdin.write("SELECT 1;\n")
            peer.stdin.flush()
            assert select.select([peer.stdout], [], [], 5)[0] and peer.stdout.readline() == "1\n"
            psql("MIGRATION", reopen, error="55006")
        finally:
            peer.stdin.close()
            assert peer.wait(timeout=5) == 0
    assert psql("MIGRATION", """SELECT count(*) FROM pg_roles WHERE rolcanlogin
        AND NOT rolsuper AND rolname <> current_user
        AND has_database_privilege(oid,current_database(),'CONNECT')""") == "0"
    psql("MIGRATION", reopen)
    return len(role_changes) + len(access_changes) + len(surface_changes) + 1, len(cases)


def drill(mode, app, transfer):
    require_owned_environment()
    if not __debug__ or Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) != Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent:
        raise RuntimeError("requires the isolated PostgreSQL process tree and assertions")
    if transfer.is_symlink() or transfer.stat().st_uid != os.getuid() or transfer.stat().st_mode & 0o077:
        raise RuntimeError("expected a private fixture directory")
    dump, state = transfer / "backup.dump", transfer / "snapshot.json"
    reset = (POLICY / "restore-empty-sessions.sql").read_text()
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
        first = enroll(executable, "first@example.test")
        second = enroll(executable, "second@example.test")
        psql("MIGRATION", """INSERT INTO fw_owner_notes(owner_id,revision,body)
            SELECT id,1,rpad('synthetic note ' || id,160,'x') FROM fw_accounts""")
        key = execute(app, producer, "commit", **runtime).strip()
        assert "done" in worker_once(app)
        execute(app, producer, "standalone", **runtime)
        crash_before_commit(app)
        assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active AND state=1 AND attempt=1") == "1"
        before = snapshot(executable)
        assert [before["rows"][name][0] for name in ("fw_accounts", "fw_owner_notes", "fw_jobs",
                "fw_native_items", "fw_native_receipts", "effects")] == [2, 2, 2, 2, 1, 1]
        with server(app) as port:
            logout(port, signin(port, *second))
            owner = signin(port, *first)
            page = wire.clean(wire.request(port, "GET", PAGE, pair=owner), 200)
            fields = dict(wire.Form(page).fields)
            assert fields["revision"] == "1" and fields["_token"] == owner["csrf"]
            assert len(fields["body"].encode()) == 160
            form = {"_token": owner["csrf"], "id": fields["id"], "revision": "1", "body": "Stale edit"}
            anonymous = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
            assert session_counts() == "2|1|2"
            metadata = session_metadata()
            psql("MIGRATION", reset, error="23514")
            assert session_counts() == "2|1|2"
            archive(mode, dump)
            logout(port, owner)
            wire.clean(wire.request(port, "GET", PAGE, pair=owner), 403)
        assert psql("MIGRATION", DISABLE + " RETURNING id") == "2"
        checkpoint = capture_accounts()
        current = snapshot(executable)["rows"]["fw_accounts"]
        assert current != before["rows"]["fw_accounts"]
        # FD 0 is a private socket back to the parent, never a log or archive.
        with socket.socket(fileno=0) as channel:
            channel.sendall(json.dumps([first, second, owner, form, anonymous, checkpoint, current]).encode())
        state.write_text(json.dumps([key, before, metadata, dump_digest(dump)]))
        return

    key, before, metadata, digest = json.loads(state.read_text())
    if dump_digest(dump) != digest:
        raise RuntimeError("fixture dump changed between clusters")
    started = time.monotonic()
    psql("ADMIN", """REVOKE CONNECT ON DATABASE framework_test FROM framework_account,
        framework_account_setup, framework_owner_notes, framework_queue_worker""")
    archive(mode, dump)
    assert snapshot(executable) == before, "row or migration mismatch after restore"
    assert session_counts() == "0|0|2"
    # The unused fixture app role still has CONNECT. Refuse even an idle role.
    psql("MIGRATION", reset, error="55006")
    assert session_counts() == "0|0|2"
    psql("ADMIN", "REVOKE CONNECT ON DATABASE framework_test FROM framework_app")
    psql("MIGRATION", reset)
    assert session_counts() == "0|0|0" and session_metadata() == metadata
    psql("MIGRATION", "REVOKE USAGE ON SCHEMA public FROM framework_app")
    first, second, owner, form, anonymous, checkpoint, current = json.load(sys.stdin)
    rejected_grants, rejected_accounts = grant_runtime_access(checkpoint)
    # The one intentional change must match the source after deactivation.
    reconciled = dict(before, rows=dict(before["rows"], fw_accounts=current))
    assert snapshot(executable) == reconciled, "unexpected post-reconciliation data"
    with server(app) as port:
        wire.clean(wire.request(port, "GET", PAGE, pair=owner), 403)
        wire.clean(wire.request(port, "POST", PAGE + "/update", pair=owner, form=form), 403)
        wire.clean(wire.request(port, "GET", "/login", pair=anonymous), 403)
        assert session_counts() == "0|0|0"
        pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
        denied = wire.request(port, "POST", "/login", pair=pair,
                              form={"email": second[0], "password": second[1], "_token": pair["csrf"]})
        assert denied[0] == 403, f"expected disabled login rejection, got HTTP {denied[0]}"
        assert wire.clean(denied, 403) == b"Forbidden" and not denied[1].get_all("Retry-After")
        assert session_counts() == "1|0|1"
        wire.clean(wire.request(port, "GET", PAGE, pair=pair), 403)
        fresh = signin(port, *first, pair=pair)
        assert session_counts() == "1|1|1"
        page = wire.clean(wire.request(port, "GET", PAGE, pair=fresh), 200)
        fields = dict(wire.Form(page).fields)
        assert fields["id"] == form["id"] and len(fields["body"].encode()) == 160
        logout(port, fresh)
        assert session_counts() == "0|0|0"
    assert snapshot(executable) == reconciled, "session replay changed durable data"
    execute(app, producer, "status", key, **runtime)
    recover_worker(app)
    recovered = snapshot(executable)
    execute(app, producer, "replay", **runtime)
    assert "empty" in worker_once(app)
    final = snapshot(executable)
    assert recovered == final, "duplicate dispatch changed durable state"
    assert final["manifest"] == before["manifest"]
    for name in ("fw_accounts", "fw_owner_notes", "fw_native_items", "framework_internal.framework_migrations"):
        assert final["rows"][name] == reconciled["rows"][name]
    assert [final["rows"][name][0] for name in ("fw_jobs", "fw_native_receipts", "effects")] == [2, 2, 2]
    assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active") == "0"
    assert psql("MIGRATION", """SELECT count(*),count(DISTINCT r.work_item_id),count(DISTINCT e.id)
        FROM fw_native_receipts r JOIN fw_native_items i ON i.id=r.work_item_id
        JOIN effects e ON e.id=i.original_job_id""") == "2|2|2"
    print(json.dumps(dict(manifest=before["manifest"], restored_counts={k: v[0] for k, v in before["rows"].items()},
                          denied_session_replays=3, rejected_access_changes=rejected_grants,
                          denied_disabled_logins=1, rejected_account_changes=rejected_accounts,
                          final_receipts=final["rows"]["fw_native_receipts"][0],
                          final_effects=final["rows"]["effects"][0],
                          restore_and_replay_seconds=round(time.monotonic() - started, 3))))


def qualify(app, env, profile):
    # Register the same typed producer and worker exercised by test_native.
    with patch.dict(os.environ, env, clear=True):
        register(app, profile)
    with tempfile.TemporaryDirectory(prefix="fw-restore-") as transfer:
        def cluster(mode, **streams):
            subprocess.run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--fsync", "--owned-tree",
                            sys.executable, "-B", __file__, mode, app, transfer], env=env, check=True, timeout=180,
                           **streams)

        # Keep synthetic credentials and cookie pairs in memory between clusters.
        parent, child = socket.socketpair()
        with parent, parent.makefile("rb") as stream:
            with child:
                cluster("backup", stdin=child)
            proof = stream.read(2049)
        assert 0 < len(proof) <= 2048
        cluster("restore", input=proof)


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
                  extra_packages=("framework-auth", "framework-crypto"), jobs=1)
