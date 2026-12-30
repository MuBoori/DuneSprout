"""Native Chrome account forms through the paired POSIX listener."""
import importlib.util
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

require = native.require


def wait_for_backends(expected):
    deadline = time.monotonic() + 5
    while catalog.psql("ADMIN", """SELECT count(*) FROM pg_catalog.pg_stat_activity
                                   WHERE usename='framework_account'""") != str(expected):
        require(time.monotonic() < deadline, "paired account backend deadline")
        time.sleep(0.02)


def wrong_token(browser, origin, route, page, pair, credentials, forbidden):
    before = wire.authorization_state()
    hops, body = browser.submit(dict(credentials, _token="A" * 43))
    require(len(hops) == 1, "forged native form followed a redirect")
    headers = native.check_hop(hops[0], "POST", origin + route, 403, origin=origin,
                               referer=origin + page, pair=pair)
    require(wire.clean((403, headers, body), 403) == b"Forbidden", "forged native form result")
    native.redact(hops[0][3], body, (*forbidden, pair["csrf"]))
    require(wire.authorization_state() == before, "denied native form changed authorization")
    native.browser_pair(browser, pair)


def exercise(browser, port, email, password):
    origin = f"http://127.0.0.1:{port}"
    hops, body = browser.navigate(origin + "/login")
    require(len(hops) == 2, "paired native login did not issue a clean form")
    anonymous = native.cookie_redirect(native.check_hop(hops[0], "GET", origin + "/login", 303), "/login")
    native.browser_pair(browser, anonymous)
    digests = wire.stored(anonymous, False)
    require(wire.occupancy() == "1|1", "paired anonymous session is not durable")
    verifier = catalog.psql("ADMIN", "SELECT verifier FROM fw_accounts")
    private = (email, password, verifier, *digests)
    native.redact(hops[0][3], b"", private, paired=anonymous)
    native.panel(browser, (hops[1], body), origin, "/login", "/login", anonymous,
                 (*private, anonymous["session"]))

    credentials = dict(email=email, password=password)
    wrong_token(browser, origin, "/login", "/login", anonymous, credentials, (*private, anonymous["session"]))
    hops, body = browser.navigate(origin + "/login")
    require(len(hops) == 1, "denial replaced the anonymous pair")
    native.panel(browser, (hops[0], body), origin, "/login", "/login", anonymous,
                 (*private, anonymous["session"]))

    hops, body = browser.submit(credentials)
    require(len(hops) == 2, "paired native login did not reach the account")
    headers = native.check_hop(hops[0], "POST", origin + "/login", 303, origin=origin,
                               referer=origin + "/login", pair=anonymous)
    active = native.cookie_redirect(headers, "/account")
    require(all(active[key] != anonymous[key] for key in active), "paired rotation preserved an old token")
    active_digests = wire.stored(active, True)
    private = (*private, *anonymous.values(), *active_digests)
    native.redact(hops[0][3], b"", private, paired=active)
    native.browser_pair(browser, active)
    native.panel(browser, (hops[1], body), origin, "/account", "/logout", active,
                 (*private, active["session"]))
    require(wire.occupancy() == "1|1" and wire.login_attempts() == "3", "paired login changes")

    wrong_token(browser, origin, "/logout", "/account", active, {}, (*private, active["session"]))
    hops, body = browser.navigate(origin + "/account")
    require(len(hops) == 1, "denied logout revoked the active pair")
    native.panel(browser, (hops[0], body), origin, "/account", "/logout", active,
                 (*private, active["session"]))

    hops, body = browser.submit()
    require(len(hops) == 3, "paired native logout did not reach a new anonymous form")
    headers = native.check_hop(hops[0], "POST", origin + "/logout", 303, origin=origin,
                               referer=origin + "/account", pair=active)
    native.cookie_redirect(headers, "/login", clear=True)
    private = (*private, *active.values())
    native.redact(hops[0][3], b"", private)
    fresh = native.cookie_redirect(native.check_hop(hops[1], "GET", origin + "/login", 303), "/login")
    require(all(fresh[key] not in (anonymous[key], active[key]) for key in fresh), "logout reused a token")
    fresh_digests = wire.stored(fresh, False)
    native.browser_pair(browser, fresh)
    native.redact(hops[1][3], b"", (*private, *fresh_digests), paired=fresh)
    native.panel(browser, (hops[2], body), origin, "/login", "/login", fresh,
                 (*private, fresh["session"], *fresh_digests))
    require(wire.occupancy() == "1|1" and wire.login_attempts() == "3", "paired logout changed admission")
    before = wire.authorization_state()
    for stale in (anonymous, active):
        response = wire.request(port, "GET", "/account", pair=stale)
        require(wire.clean(response, 403) == b"Forbidden", "paired listener accepted a revoked pair")
    require(wire.authorization_state() == before, "revoked pair changed authorization")


def main():
    fixture, cli, setup = (Path(arg).resolve() for arg in sys.argv[1:4])
    binary = native.browser_binary(sys.argv[4])
    require(binary and importlib.util.find_spec("websocket"), "paired browser gate needs Chrome and websocket-client")
    env, email, password = wire.owned_setup(cli, setup, "paired-browser@example.test")
    env.update(EIO_BACKEND="posix", FRAMEWORK_TEST_PAIRED_URI=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
    with subprocess.Popen([fixture, "serve"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as listener:
        try:
            require(select.select([listener.stdout], [], [], 12)[0], "paired listener readiness deadline")
            ready = listener.stdout.readline().split()
            require(len(ready) == 2 and ready[0] == "READY" and ready[1].isdecimal(), "paired listener startup failed")
            wait_for_backends(2)
            with native.chrome(binary) as browser:
                exercise(browser, int(ready[1]), email, password)
            listener.stdin.write("stop\n")
            listener.stdin.flush()
            require(listener.wait(timeout=10) == 0 and not listener.stderr.read(), "paired listener drain failed")
        finally:
            if listener.poll() is None:
                listener.terminate()
                try:
                    listener.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    listener.kill()
                    listener.wait(timeout=3)
    wait_for_backends(0)
    print("Native paired account forms verified rotation, CSRF denial, logout, stale pair refusal and pool drain.")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, native.unwind_on_termination)
    main()
