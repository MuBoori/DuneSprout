"""Owned PostgreSQL and loopback checks for paired account boot."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import time
from urllib.parse import urlencode
from session_wait import wait_for_pair

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_catalog as catalog
import test_account_wire as wire

fixture, cli, setup, profile = (Path(path).resolve() for path in sys.argv[1:])
catalog.require_owned_environment()
per_worker = re.search(r"\bMEMORY_KIB\s*=\s*(\d+)\s*,", profile.read_text())
assert per_worker and 2 * int(per_worker[1]) == 131072, "aggregate budget must track the current native profile"
base, email, password = wire.owned_setup(cli, setup, "paired@example.test")
base.update(EIO_BACKEND="posix", FRAMEWORK_TEST_PAIRED_URI=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", socket, "-U", "framework_admin", "-d", "framework_test"]


def sql(query):
    return catalog.psql("ADMIN", query)


def until(probe, expected):
    deadline = time.monotonic() + 5
    while probe() != expected:
        assert time.monotonic() < deadline, "database condition not reached"
        time.sleep(0.02)


def backends():
    return sql("SELECT count(*) FROM pg_stat_activity WHERE usename='framework_account'")


def line(process):
    assert select.select([process.stdout], [], [], 12)[0], "listener control deadline"
    return process.stdout.readline().strip()


def run_refusal(mode, uri, expected):
    run = subprocess.run([fixture, mode], env=dict(base, FRAMEWORK_TEST_PAIRED_URI=uri),
                         capture_output=True, text=True, timeout=15)
    assert run.returncode == 0 and not run.stderr and run.stdout.splitlines() == expected, "unexpected refusal"


def no_resource_left():
    until(backends, "0")


run_refusal("budget", base["FRAMEWORK_TEST_PAIRED_URI"], ["BUDGET"])
for role in ("framework_account_rehash", "framework_account_recent"):
    reserved = "postgresql:///?"+urlencode(dict(host=socket, dbname="framework_test", user=role))
    run_refusal("fail_startup", reserved, ["REFUSED configuration"])
run_refusal("fail_startup", os.environ["FRAMEWORK_TEST_ADMIN_URI"], ["REFUSED unavailable"])
run_refusal("fail_startup", os.environ["FRAMEWORK_TEST_SETUP_URI"], ["REFUSED factory"])
run_refusal("fail_second", base["FRAMEWORK_TEST_PAIRED_URI"], ["FIRST_READY", "REFUSED factory"])
no_resource_left()

assert sql("SELECT NOT has_table_privilege('framework_account','fw_accounts','INSERT')") == "t"
with subprocess.Popen([fixture, "serve"], env=base, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as server:
    try:
        ready = line(server).split()
        assert len(ready) == 2 and ready[0] == "READY", "paired startup failed"
        port = int(ready[1])
        until(backends, "2")

        def entry():
            return wire.request(port, "GET", "/login")

        with subprocess.Popen(psql, env=base, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as locker:
            try:
                locker.stdin.write("BEGIN; SELECT 1 FROM fw_session_gate FOR UPDATE; SELECT 'locked';\n")
                locker.stdin.flush()
                assert line(locker) == "1" and locker.stdout.readline().strip() == "locked"
                with ThreadPoolExecutor(max_workers=8) as threads:
                    futures = [threads.submit(entry) for _ in range(8)]
                    try:
                        wait_for_pair(futures, lambda: threads.submit(entry),
                                      lambda: sql("""SELECT count(*) FROM pg_stat_activity
                                          WHERE usename='framework_account' AND wait_event_type='Lock'"""))
                        assert backends() == "2"
                    finally:
                        locker.communicate("ROLLBACK;\n", timeout=5)
                    responses = [future.result(timeout=10) for future in futures]
            finally:
                if locker.poll() is None:
                    locker.terminate()
                    locker.wait(timeout=5)
        pairs = [wire.pair_redirect(response, "/login") for response in responses if response[0] == 303]
        assert len(pairs) >= 2 and all(response[0] in (303, 503) for response in responses)
        pair, other = pairs[:2]
        data = {"_token": pair["csrf"], "email": email, "password": password}
        initial = wire.login_attempts()
        wire.clean(wire.request(port, "POST", "/login", pair=pair, form=dict(data, _token=other["csrf"])), 403)
        assert wire.login_attempts() == initial
        remaining_ms = int(sql("SELECT 60000 - (floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint % 60000)"))
        if remaining_ms < 8000:
            time.sleep((remaining_ms + 100) / 1000)

        def sign_in(anonymous):
            return wire.request(port, "POST", "/login", pair=anonymous,
                                form=dict(data, _token=anonymous["csrf"]))

        with subprocess.Popen(psql, env=base, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True) as locker:
            try:
                locker.stdin.write("BEGIN; SELECT 1 FROM fw_login_gate FOR UPDATE; SELECT 'locked';\n")
                locker.stdin.flush()
                assert line(locker) == "1" and locker.stdout.readline().strip() == "locked"
                with ThreadPoolExecutor(max_workers=2) as threads:
                    released = False

                    def pending_login(anonymous):
                        # While the shared login gate is held, overload may
                        # refuse a request before admission. Stop retries as
                        # soon as both workers reach the held gate.
                        until_time = time.monotonic() + 6
                        while True:
                            response = sign_in(anonymous)
                            if response[0] != 503 or released:
                                return response
                            assert time.monotonic() < until_time, "account admissions did not reach both workers"
                            time.sleep(0.02)

                    first = threads.submit(pending_login, pair)
                    second = threads.submit(pending_login, other)
                    try:
                        until(lambda: sql("""SELECT count(*) FROM pg_stat_activity
                            WHERE usename='framework_account' AND wait_event_type='Lock'"""), "2")
                        assert backends() == "2" and wire.login_attempts() == initial
                    finally:
                        released = True
                        locker.communicate("ROLLBACK;\n", timeout=5)
                    active = wire.pair_redirect(first.result(timeout=10), "/account")
                    active_other = wire.pair_redirect(second.result(timeout=10), "/account")
            finally:
                if locker.poll() is None:
                    locker.terminate()
                    locker.wait(timeout=5)
        assert all(pair[key] != active[key] for key in pair)
        assert all(other[key] != active_other[key] and active[key] != active_other[key] for key in other)
        wire.clean(wire.request(port, "GET", "/account", pair=pair), 403)
        forbidden = (email, password, active["session"], *pair.values())
        wire.check_account_page(wire.capture(port, "GET", "/account", pair=active), active["csrf"], forbidden)
        wire.clean(wire.request(port, "POST", "/logout", pair=active, form={"_token": other["csrf"]}), 403)
        wire.pair_redirect(wire.request(port, "POST", "/logout", pair=active,
                          form={"_token": active["csrf"]}), "/login", clear=True)
        wire.clean(wire.request(port, "GET", "/account", pair=active), 403)
        wire.clean(wire.request(port, "GET", "/account", pair=active_other), 200)
        wire.pair_redirect(wire.request(port, "POST", "/logout", pair=active_other,
                          form={"_token": active_other["csrf"]}), "/login", clear=True)

        # Exercise the same identifier allowance through the paired listener.
        # Sum only one bucket per dimension so a write to another key cannot
        # make an undercharged bucket look correct.
        def shared_charges():
            return sql("""SELECT string_agg(attempts::text,',' ORDER BY key)
                FROM fw_login_buckets WHERE expires =
                  (SELECT expires FROM fw_login_buckets WHERE key='q1/g0:')""")

        assert shared_charges() == "2,2,2"
        server.stdin.write("stop\n")
        server.stdin.flush()
        assert server.wait(timeout=10) == 0 and not server.stderr.read()
    finally:
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=3)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait(timeout=3)
no_resource_left()
print("Two workers admitted real account HTTP traffic on two bounded backends and drained after refusal and stop.")
