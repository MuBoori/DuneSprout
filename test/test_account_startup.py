"""Observe real local startup calls through uninstalled delegating wrappers."""
from concurrent.futures import ThreadPoolExecutor
import os
import secrets
import select
import socket
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import test_account_catalog as catalog
import test_account_wire as wire



def await_event(path, event, count=1):
    deadline = time.monotonic() + 6
    while path.read_text().splitlines().count(event) < count:
        if time.monotonic() > deadline:
            raise AssertionError("event deadline " + event)
        time.sleep(0.01)


def teardown(lines):
    suffix = ["listener.scope.returned", "passwords.leaving", "passwords.returned",
              "tokens.leaving", "tokens.returned", "pool.returned"]
    assert lines[-len(suffix):] == suffix, "resource unwind order"


def startup_categories(cli, observed, env, events):
    def check_failure(executable, args, category, milestone):
        track = executable == observed
        observation = f", observed={milestone}" if track else ""
        try:
            with wire.server("--accounts", *args, env=env, exe=executable,
                             startup_events=events if track else None):
                raise AssertionError("refused fixture reached readiness")
        except AssertionError as error:
            assert str(error) == (
                f"listener exited before readiness: status=5, category={category}{observation}"
            ), str(error)

    # Only exact public diagnostic lines classify an exit status 5.
    assert wire.startup_category(5, b"context=Account services unavailable\n") == "unclassified"
    assert wire.startup_category(5, b"Listener unavailable\nAccount services unavailable\n") == "unclassified"
    assert wire.startup_category(2, b"Listener unavailable\n") == "unclassified"
    assert wire.startup_category(5, b"Account services unavailable.\n") == "account services unavailable"
    assert wire.startup_category(5, b"Listener unavailable.\n") == "listener unavailable"

    # A preceding run's milestone cannot override a fresh startup report.
    events.write_text("accept.loop\n")
    catalog.psql("ADMIN", "ALTER ROLE framework_account NOLOGIN")
    try:
        for executable in (cli, observed):
            check_failure(executable, ["--port=0"], "account services unavailable", "admission refused")
    finally:
        catalog.psql("ADMIN", "ALTER ROLE framework_account LOGIN")
    records = events.read_text().splitlines()
    assert records.count("accept.loop") == 1 and "listening.callback" not in records
    assert "admission.create.refused" in records and "listener.bind.called" not in records

    events.write_text("")
    catalog.psql("MIGRATION", "REVOKE SELECT ON public.fw_session_gate FROM framework_account")
    try:
        check_failure(observed, ["--port=0"], "account services unavailable", "account validation refused")
    finally:
        catalog.psql("MIGRATION", "GRANT SELECT ON public.fw_session_gate TO framework_account")
    records = events.read_text().splitlines()
    assert "admission.create.ready" in records and "service.create.refused" in records
    assert "listener.bind.called" not in records and "listening.callback" not in records

    events.write_text("")
    with wire.server("--accounts", "--port=0", env=env, exe=cli) as owner:
        for executable in (cli, observed):
            check_failure(executable, ["--port", str(owner)], "listener unavailable", "loopback bind attempted")
        assert wire.request(owner, "GET", "/health")[0] == 200
    records = events.read_text().splitlines()
    assert "service.create.ready" in records and "listener.bind.called" in records
    assert "listener.bind.ready" not in records and "listening.callback" not in records
    print("Fixed startup categories distinguished database admission, account validation and occupied port refusals.", flush=True)


def lifetimes(observed, env, events):
    events.write_text("")
    with wire.server("--accounts", "--port=0", env=env, exe=wire.CLI) as owner:
        wire.refused(["--accounts", "--port", str(owner)], env, 5, "Listener unavailable", observed)
        lines = events.read_text().splitlines()
        teardown(lines)
        assert "listening.callback" not in lines and "handler.called" not in lines
        assert wire.request(owner, "GET", "/health")[0] == 200

    events.write_text("")
    with subprocess.Popen([observed, "serve", "--accounts", "--port=0"],
                          env=dict(env, FRAMEWORK_TEST_CANCEL_STDIN="1"),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            assert select.select([process.stdout], [], [], 7)[0]
            port = int(process.stdout.readline().split(b":")[1])
            assert wire.request(port, "GET", "/login")[0] == 303
            with socket.create_connection(("127.0.0.1", port), timeout=3) as partial:
                partial.sendall(b"GET /health HTTP/1.1\r\n")
                await_event(events, "handler.called", 2)
                process.stdin.write(b"cancel\n")
                process.stdin.flush()
                # Cancellation can close the socket before the partial header is read.
                # TCP may then reset the peer. A timeout or any response bytes still fail.
                try:
                    assert partial.recv(16) == b""
                except ConnectionResetError:
                    pass
            assert process.wait(timeout=5) == 0 and process.stderr.read() == b""
        finally:
            if process.poll() is None:
                process.kill()
    lines = events.read_text().splitlines()
    teardown(lines)
    assert lines.count("handler.returned") == 2
    assert lines.index("listener.scope.returned") > max(i for i, x in enumerate(lines) if x == "handler.returned")
    with wire.server("--accounts", "--port", str(port), env=env, exe=observed) as fresh:
        assert wire.request(fresh, "GET", "/health")[0] == 200
    print("occupied bind drained both workers and pool; cancellation closed active handler, "
          "released listener, drained password/token workers then closed pool; exact port rebound", flush=True)


def delivery_controls(observed, env, events):
    def count():
        return int(catalog.psql("ADMIN", "SELECT count(*) FROM fw_sessions"))
    for mode, status, succeeded in [("first-unavailable", 503, 0), ("second-unavailable", 503, 1),
                                    ("deadline", 408, 1)]:
        events.write_text("")
        before = count()
        with wire.server("--accounts", "--port=0", "--request-timeout=1",
                         env=dict(env, FRAMEWORK_TEST_DELIVERY=mode), exe=observed) as port:
            resp = wire.request(port, "GET", "/login")
            assert wire.clean(resp, status) == (b"Request timeout" if status == 408 else b"Service unavailable")
            assert count() == before + 1
            lines = events.read_text().splitlines()
            assert lines.count("export.returned") == succeeded
            assert lines.count("export.unavailable") == int(mode != "deadline")
            assert lines.count("status.enqueued") == 1
            assert wire.request(port, "GET", "/health")[0] == 200
        assert count() == before + 1
    events.write_text("")
    release = events.with_name("release")
    before = count()
    with wire.server("--accounts", "--port=0", env=dict(env, FRAMEWORK_TEST_DROP_RELEASE=str(release)),
                     exe=observed) as port:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=3) as client:
                client.sendall(f"GET /login HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
                await_event(events, "status.enqueued")
                assert count() == before + 1
                client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        finally:
            release.touch()
        await_event(events, "handler.returned")
        lines = events.read_text().splitlines()
        assert lines.count("status.enqueued") == 1 and lines.count("output.disconnected") == 1, lines
        assert count() == before + 1
        assert wire.request(port, "GET", "/health")[0] == 200
    print("one durable issue each after unavailable export, partial export, deadline, and real client reset; "
          "zero retry and one status enqueue per request", flush=True)


def release_order(observed, env, events):
    email, password = "delivery@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(email, password.encode())[0] == 0, "writer fixture setup failed"
    release = events.with_name("delayed-release")
    delayed = dict(env, FRAMEWORK_TEST_DELAY_RELEASE=str(release))
    args = ("--accounts", "--port=0")

    def revoke():
        catalog.psql("ADMIN", "UPDATE fw_accounts SET generation=generation+1")

    def fresh_pair(port):
        return wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")

    def login_form(pair):
        return {"email": email, "password": password, "_token": pair["csrf"]}

    def reset():
        catalog.psql("ADMIN", "TRUNCATE fw_sessions,fw_login_buckets,fw_form_buckets; "
            "UPDATE fw_session_gate SET physical=0; UPDATE fw_login_gate SET physical=0; "
            "UPDATE fw_form_gate SET physical=0")
        release.unlink(missing_ok=True)
        events.write_text("")

    def held(future):
        await_event(events, "export.held")
        assert not future.done() and "status.enqueued" not in events.read_text().splitlines(), (
            "writer transmitted before release")

    reset()
    with wire.server(*args, env=env, exe=wire.CLI) as a, wire.server(*args, env=delayed, exe=observed) as b:
        preceding = fresh_pair(a)
        with ThreadPoolExecutor(max_workers=1) as executor:
            future = executor.submit(wire.capture, b, "POST", "/login", pair=preceding, form=login_form(preceding))
            try:
                held(future)
                assert wire.occupancy() == "1|1" and wire.revision() == "1" and wire.login_attempts() == "3"
                assert catalog.psql("ADMIN", "SELECT account_id IS NOT NULL FROM fw_sessions") == "t"
                assert wire.clean(wire.request(a, "GET", "/login", pair=preceding), 403) == b"Forbidden"
                revoke()
            finally:
                release.touch()
            issued = wire.pair_redirect(wire.response(future.result(timeout=6)), "/account")
        wire.stored(issued, True)
        state = wire.authorization_state(include_session_floor=False)
        assert wire.clean(wire.request(a, "GET", "/account", pair=issued), 403) == b"Forbidden"
        assert wire.authorization_state(include_session_floor=False) == state
        lines = events.read_text().splitlines()
        assert lines.count("status.enqueued") == 1 and lines.count("export.returned") == 2
    print("delayed committed rotation: predecessor gone, new retained row revoked before bytes; "
          "received two cookies after release, later use 403; one status and two exports", flush=True)

    reset()
    with wire.server(*args, env=env, exe=wire.CLI) as a, wire.server(*args, env=delayed, exe=observed) as b:
        preceding = fresh_pair(a)
        issued = wire.pair_redirect(wire.request(a, "POST", "/login", pair=preceding, form=login_form(preceding)),
                                    "/account")
        with ThreadPoolExecutor(max_workers=1) as executor:
            future = executor.submit(wire.capture, b, "GET", "/account", pair=issued)
            try:
                held(future)
                assert wire.revision() == "2" and wire.occupancy() == "1|1", "projection touch not committed"
                revoke()
            finally:
                release.touch()
            verifier = catalog.psql("ADMIN", "SELECT verifier FROM fw_accounts")
            wire.check_account_page(future.result(timeout=6), issued["csrf"], (
                email, password, verifier, issued["session"], *wire.digests(issued)))
        after = wire.authorization_state(include_session_floor=False)
        assert wire.clean(wire.request(b, "GET", "/account", pair=issued), 403) == b"Forbidden"
        assert wire.authorization_state(include_session_floor=False) == after and wire.revision() == "2"
        lines = events.read_text().splitlines()
        assert lines.count("status.enqueued") == 2 and lines.count("export.returned") == 1
    print("real projection writer: touch before revocation delivered one original 200 with fixed logout form; "
          "revocation before next projection returned 403, zero extra touch/export", flush=True)


def source_fidelity():
    test = Path(__file__).resolve().parent
    root = test.parent
    fixture = test / "startup_observed"
    for generated, prefix, source in [
            ("observed_main.ml", "main_prefix.inc", "examples/demo/main.ml"),
            ("account_bootstrap.ml", "bootstrap_prefix.inc", "lib/auth/bootstrap/account_bootstrap.ml"),
            ("framework_http_bootstrap.ml", "http_prefix.inc", "lib/http/framework_http_bootstrap.ml")]:
        assert (fixture / generated).read_bytes() == (fixture / prefix).read_bytes() + (root / source).read_bytes()
        if generated != "observed_main.ml":
            assert (fixture / generated).with_suffix(".mli").read_bytes() == (root / source).with_suffix(".mli").read_bytes()


def check(cli, setup, observed):
    source_fidelity()
    wire.CLI = cli
    catalog.require_owned_environment()
    catalog.CLI, catalog.SETUP = cli, setup
    catalog.cli("migrate")
    catalog.install_accounts()
    # Only the owned cluster is touched. Count successful socket authorizations
    # for the listener's dedicated role in the server's own log.
    catalog.psql("ADMIN", "ALTER SYSTEM SET log_connections TO 'on'")
    catalog.psql("ADMIN", "SELECT pg_reload_conf()")
    socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    pg_log = socket_dir.parent / "server.log"
    def authorized():
        return sum("connection authorized" in line and "user=framework_account " in line
                   for line in pg_log.read_text().splitlines())
    with tempfile.TemporaryDirectory() as tmp:
        events = Path(tmp) / "events"
        events.touch()
        env = wire.environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"],
                               FRAMEWORK_TEST_START_EVENTS=str(events))
        start = authorized()
        for mode, args, code, msg in [
                (None, ["--max-body-bytes=0"], 3, "Production listener disabled"),
                ("production", ["--port=-1"], 3, "Production listener disabled"),
                ("other", ["--request-timeout=0"], 2, "Invalid environment"),
                ("test", ["--port=65536"], 2, "Invalid limits"),
                ("test", ["--request-timeout=nan"], 2, "Invalid limits"),
                ("test", ["--request-timeout=16"], 2, "Invalid limits"),
                ("test", ["--max-body-bytes=0"], 2, "Invalid limits"),
                ("test", ["--max-body-bytes=65537"], 2, "Invalid limits"),
                ("test", ["--max-header-bytes=16385"], 2, "Invalid limits")]:
            cfg = dict(env)
            cfg.pop("FRAMEWORK_ENV")
            if mode is not None:
                cfg["FRAMEWORK_ENV"] = mode
            wire.refused(["--accounts", *args], cfg, code, msg, observed)
            assert not events.read_bytes() and authorized() == start
        with wire.server("--accounts", "--port=0", env=env, exe=observed) as port:
            assert wire.request(port, "GET", "/login")[0] == 303
            assert authorized() > start
            lines = events.read_text().splitlines()
            for item in ("config.read", "pool.called", "pool.entered", "tokens.called", "tokens.entered",
                         "passwords.called", "passwords.entered", "listening.callback", "accept.loop"):
                assert lines.count(item) == 1, item
            print("nine refused starts: config=workers=pool=callbacks=socket authorizations=0; "
                  f"positive config=1 workers=2 pool=1 callback=1 socket authorizations={authorized()-start}", flush=True)
        startup_categories(cli, observed, env, events)
        lifetimes(observed, env, events)
        delivery_controls(observed, env, events)
        release_order(observed, env, events)


if __name__ == "__main__":
    check(*(str(Path(arg).resolve()) for arg in sys.argv[1:4]))
