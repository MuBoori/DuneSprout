"""Probe one-shot account flash through two real owned listener processes."""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import secrets
import select
import signal
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import account_commit_gate
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

VERSION = "20261205030000"
BANNER = b"Sign-in confirmed."


def successful_login(port, email, password, anonymous=None):
    anonymous = anonymous or wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    response = wire.request(port, "POST", "/login", pair=anonymous,
                            form={"email": email, "password": password, "_token": anonymous["csrf"]})
    return wire.pair_redirect(response, "/account")


def stored_count():
    return catalog.psql("ADMIN", "SELECT count(*) FROM public.fw_session_flash")


def home(port, pair):
    return wire.clean(wire.request(port, "GET", "/account", pair=pair), 200)


def logout(port, pair):
    wire.pair_redirect(wire.request(port, "POST", "/logout", pair=pair, form={"_token": pair["csrf"]}),
                       "/login", clear=True)


def optional_migration(app, command):
    run = subprocess.run([app, command, "--json"], capture_output=True, text=True, timeout=15)
    assert run.returncode == 0 and not run.stderr, "flash migration stage failed"
    report = json.loads(run.stdout)
    assert report["schema_version"] == 1 and report["ok"]
    assert [step["version"] for step in report["data"]] == [VERSION], "incorrect pinned migration selection"


def browser_flow(binary, app, env, email, password):
    with wire.server(env=env, exe=app) as first, wire.server(env=env, exe=app) as second:
        a, b = f"http://127.0.0.1:{first}", f"http://127.0.0.1:{second}"
        with native.chrome(binary) as browser:
            hops, _ = browser.navigate(a + "/login")
            native.require(len(hops) == 2, "flash anonymous form did not load")
            old = native.cookie_redirect(native.check_hop(hops[0], "GET", a + "/login", 303), "/login")
            hops, body = browser.submit({"email": email, "password": password})
            native.require(len(hops) == 2 and body.count(BANNER) == 1, "confirmed login flash absent")
            active = native.cookie_redirect(
                native.check_hop(hops[0], "POST", a + "/login", 303, origin=a, referer=a+"/login", pair=old),
                "/account")
            native.browser_pair(browser, active)
            private = (email, password, active["session"], *old.values())
            native.panel(browser, (hops[1], body), a, "/account", "/logout", active, private)
            hops, body = browser.navigate(b + "/account")
            native.require(len(hops) == 1 and BANNER not in body, "replica repeated a consumed flash")
            native.panel(browser, (hops[0], body), b, "/account", "/logout", active, private)
            native.require(stored_count() == "0", "browser consumption was not durable")
            hops, body = browser.submit()
            native.require(len(hops) == 3 and BANNER not in body, "logout retained an authentication flash")


def lock_command():
    return [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                 "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-U", "framework_admin", "-d", "framework_test"]


def concurrent_homes(ports, active):
    with subprocess.Popen(lock_command(), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as lock:
        try:
            lock.stdin.write("BEGIN; SELECT 1 FROM fw_session_gate FOR UPDATE;\n")
            lock.stdin.flush()
            assert select.select([lock.stdout], [], [], 5)[0] and lock.stdout.readline().strip() == "1"
            with ThreadPoolExecutor(max_workers=2) as workers:
                requests = [workers.submit(home, port, active) for port in ports]
                try:
                    deadline = time.monotonic() + 5
                    while catalog.psql("ADMIN", """SELECT count(*) FROM pg_stat_activity
                            WHERE usename='framework_account' AND wait_event_type='Lock'""") != "2":
                        assert time.monotonic() < deadline, "both flash consumers did not reach the held session gate"
                        time.sleep(0.02)
                    assert stored_count() == "1"
                finally:
                    lock.communicate("ROLLBACK;\n", timeout=5)
                return [request.result(timeout=8) for request in requests]
        finally:
            if lock.poll() is None:
                lock.terminate()
                lock.wait(timeout=5)


def expire_while_waiting(port, pair):
    with subprocess.Popen(lock_command(), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as locker:
        try:
            locker.stdin.write("BEGIN; LOCK TABLE fw_session_flash IN ACCESS EXCLUSIVE MODE; SELECT 1;\n")
            locker.stdin.flush()
            assert select.select([locker.stdout], [], [], 5)[0] and locker.stdout.readline().strip() == "1"
            with ThreadPoolExecutor(max_workers=1) as worker:
                pending = worker.submit(home, port, pair)
                try:
                    deadline = time.monotonic() + 5
                    while catalog.psql("ADMIN", """SELECT count(*) FROM pg_stat_activity
                            WHERE usename='framework_account' AND wait_event_type='Lock'
                            AND query LIKE '%fw_session_flash%'""") != "1":
                        assert time.monotonic() < deadline, "flash reader did not reach the held relation"
                        time.sleep(0.01)
                finally:
                    locker.communicate("""UPDATE fw_session_flash
                      SET expires_ms=floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint;
                      SELECT pg_sleep(0.08); COMMIT;\n""", timeout=5)
                    assert locker.returncode == 0
                return pending.result(timeout=8)
        finally:
            if locker.poll() is None:
                locker.terminate()
                locker.wait(timeout=5)


def expire_predecessor_during_rotation(port, email, password):
    anonymous = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    digest, _ = wire.digests(anonymous)
    with subprocess.Popen(lock_command(), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as locker:
        try:
            locker.stdin.write("BEGIN; LOCK TABLE fw_session_flash IN ACCESS EXCLUSIVE MODE; SELECT 1;\n")
            locker.stdin.flush()
            assert select.select([locker.stdout], [], [], 5)[0] and locker.stdout.readline().strip() == "1"
            expires = int(catalog.psql("ADMIN", f"""UPDATE fw_sessions
                SET idle_end_ms=floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint+850
                WHERE session_digest='{digest}' RETURNING idle_end_ms"""))
            with ThreadPoolExecutor(max_workers=1) as worker:
                call = worker.submit(wire.request, port, "POST", "/login", pair=anonymous,
                    form={"email": email, "password": password, "_token": anonymous["csrf"]})
                try:
                    deadline = time.monotonic() + 2
                    while catalog.psql("ADMIN", """SELECT count(*) FROM pg_stat_activity
                            WHERE usename='framework_account' AND wait_event_type='Lock'
                            AND query LIKE 'INSERT INTO %fw_session_flash%'""") != "1":
                        assert time.monotonic() < deadline and not call.done(), "rotation did not reach the held flash insert"
                        time.sleep(0.01)
                    assert int(catalog.psql("ADMIN", "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")) < expires
                    catalog.psql("ADMIN", f"""SELECT pg_sleep(greatest(0.0,
                       ({expires} - extract(epoch FROM clock_timestamp()) * 1000) / 1000 + 0.02))""")
                finally:
                    locker.communicate("ROLLBACK;\n", timeout=5)
                wire.clean(call.result(timeout=8), 503)
        finally:
            if locker.poll() is None:
                locker.terminate()
                locker.wait(timeout=5)
    assert stored_count() == "0"
    assert catalog.psql("ADMIN", f"""SELECT count(*) FROM fw_sessions
                         WHERE session_digest='{digest}' AND account_id IS NULL""") == "1"


def wire_flow(app, cli, env, email, password, server_args=()):
    foreign_email, foreign_password = "flash-other@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(foreign_email, foreign_password.encode())[0] == 0, "owned second account setup failed"
    with wire.server(*server_args, env=env, exe=app) as first, wire.server(*server_args, env=env, exe=app) as second, \
            wire.server("--accounts", "--port=0", env=env, exe=cli) as legacy:
        other = successful_login(legacy, foreign_email, foreign_password)
        assert stored_count() == "0"
        active = successful_login(first, email, password)
        assert stored_count() == "1"
        assert BANNER not in home(second, other)
        assert BANNER not in home(legacy, active)
        assert stored_count() == "1", "another account or legacy route consumed flash"
        assert catalog.psql("ADMIN", """SELECT f.expires_ms-s.opened_ms FROM fw_session_flash f
            JOIN fw_sessions s ON s.id=f.session_id""") == "30000"
        notices = sum(page.count(BANNER) for page in concurrent_homes((first, second), active))
        assert notices == 1 and stored_count() == "0", "concurrent replicas repeated or lost confirmed flash"
        logout(first, active)
        logout(second, other)
        expire_predecessor_during_rotation(first, foreign_email, foreign_password)

        expiring = successful_login(first, email, password)
        assert stored_count() == "1"
        delayed = expire_while_waiting(second, expiring)
        assert BANNER not in delayed and stored_count() == "0", "expired flash escaped after a blocked consume"
        logout(second, expiring)

        revoked = successful_login(first, email, password)
        assert stored_count() == "1"
        logout(second, revoked)
        assert stored_count() == "0" and wire.request(first, "GET", "/account", pair=revoked)[0] == 403

        anonymous = wire.pair_redirect(wire.request(first, "GET", "/login"), "/login")
        before = catalog.psql("ADMIN", "SELECT id, session_digest, account_id IS NULL FROM fw_sessions ORDER BY id")
        catalog.psql("MIGRATION", "REVOKE INSERT ON fw_session_flash FROM framework_account")
        try:
            denied = wire.request(first, "POST", "/login", pair=anonymous,
                                  form={"email": email, "password": password, "_token": anonymous["csrf"]})
            wire.clean(denied, 503)
            assert before == catalog.psql("ADMIN", "SELECT id, session_digest, account_id IS NULL FROM fw_sessions ORDER BY id")
            assert stored_count() == "0"
        finally:
            catalog.psql("MIGRATION", "GRANT INSERT ON fw_session_flash TO framework_account")

        unknown = successful_login(first, email, password, anonymous=anonymous)
        assert stored_count() == "1"
        directory = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
        uri = "postgresql:///?"+urlencode(dict(host=str(directory), dbname="framework_test", user="framework_account"))
        with account_commit_gate.owned_gate() as gate, wire.server(
                *server_args, env=dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri), exe=app) as interrupted:
            gate.armed.set()
            with ThreadPoolExecutor(max_workers=1) as workers:
                request = workers.submit(wire.request, interrupted, "GET", "/account", pair=unknown)
                try:
                    assert gate.confirmed.wait(timeout=5) and stored_count() == "0"
                finally:
                    gate.release.set()
                body = wire.clean(request.result(timeout=8), 503)
                assert BANNER not in body and gate.selected == 1 and not gate.errors
        assert BANNER not in home(second, unknown) and stored_count() == "0", "unknown commit caused replay"
        logout(second, unknown)


def main():
    mode, app, cli, setup, grants = sys.argv[1:6]
    app, cli, setup = (Path(path).resolve() for path in (app, cli, setup))
    env, email, password = wire.owned_setup(cli, setup, "flash-owner@example.test")
    help_result = subprocess.run([app, "migrate", "--help=plain"], capture_output=True, timeout=5)
    assert help_result.returncode == 0 and b"--json" in help_result.stdout and not help_result.stderr
    optional_migration(app, "preview")
    assert catalog.psql("ADMIN", "SELECT to_regclass('public.fw_session_flash') IS NULL") == "t"
    optional_migration(app, "migrate")
    status = catalog.cli("status", executable=app)
    assert status[-1]["version"] == VERSION and status[-1]["state"] == "applied"
    catalog.psql("MIGRATION", Path(grants).read_text())
    assert catalog.psql("ADMIN", """SELECT NOT has_table_privilege('framework_account','public.fw_session_flash','UPDATE')
                          AND NOT has_table_privilege('framework_account','public.fw_session_flash','TRUNCATE')""") == "t"
    if mode in ("wire", "installed"):
        server = Path(sys.argv[6]).resolve() if mode == "installed" else app
        args = ("--accounts", "--login-flash", "--port=0") if mode == "installed" else ()
        wire_flow(server, cli, env, email, password, args)
        optional_migration(app, "rollback")
        assert catalog.psql("ADMIN", "SELECT to_regclass('public.fw_session_flash') IS NULL") == "t"
        versions = catalog.cli("migrate:status")
        assert [row["version"] for row in versions if row["state"] == "applied"] == list(catalog.VERSIONS)
        print("Flash replicas verified exact owner, expiry, cascade, rollback and lost acknowledgment.")
    elif mode == "browser":
        binary = native.browser_binary(sys.argv[6])
        native.require(binary and importlib.util.find_spec("websocket"), "flash browser gate needs Chrome and websocket-client")
        browser_flow(binary, app, env, email, password)
        print("Native login rendered one confirmed flash and a second listener did not repeat it.")
    else:
        raise AssertionError("unexpected flash fixture mode")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, native.unwind_on_termination)
    main()
