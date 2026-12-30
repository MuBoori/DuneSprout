"""Select each real acceptor in the copied demo while using one owned database."""
from contextlib import contextmanager
from pathlib import Path
import secrets
import select
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_catalog as catalog
import test_account_recent as recent
import test_account_rehash as rehash
import test_account_wire as wire


def wait_for(path, event):
    deadline = time.monotonic() + 4
    while event not in path.read_text().splitlines():
        if time.monotonic() > deadline:
            raise AssertionError("event deadline: " + event)
        time.sleep(.005)


def native_shutdown(child, port, events, release):
    def command(line):
        child.stdin.write((line + "\n").encode())
        child.stdin.flush()
    try:
        command("arm")
        command("0")
        wait_for(events, "probe.active")
        for i in (1, 2):
            command(str(i))
            wait_for(events, f"probe.dispatched.{i}")
        command("3")
        wait_for(events, "probe.busy.3")
        # The fourth owner has already been selected for the next accept.
        # A genuine anonymous account response requires its separate token runtime.
        wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
        command("stop")
        wait_for(events, "probe.cancelled.0")
        assert child.poll() is None, "listener exited with native workspace held"
    finally:
        release.touch()
    assert child.wait(timeout=8) == 0
    lines = events.read_text().splitlines()
    assert all(f"probe.cancelled.{i}" in lines for i in range(3))
    assert lines.index("probe.cancelled.0") < lines.index("probe.releasing") < lines.index("unwind.0.passwords.returned")
    print("PASS real held Argon2 workspace, two queued owners, fourth Busy, token progress, join after native release")


@contextmanager
def server(observed, env, *flags, native=False):
    with tempfile.TemporaryDirectory() as root:
        events = Path(root) / "events"
        events.touch()
        release = Path(root) / "release-native"
        if native:
            env = dict(env, FRAMEWORK_TEST_NATIVE_DRAIN=str(release))
        child = subprocess.Popen([observed, "serve", "--accounts", "--http-domains=4", "--port=0", *flags],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env=dict(env, FRAMEWORK_TEST_TURNS="stdin", FRAMEWORK_TEST_START_EVENTS=str(events)))
        try:
            assert select.select([child.stdout], [], [], 12)[0], "readiness deadline"
            line = child.stdout.readline()
            assert line.startswith(b"LISTENING 127.0.0.1:"), "listener failed before readiness"
            port = int(line.split(b":")[1])
            lines = events.read_text().splitlines()
            for key, count in [("budget.created", 2), ("pool.entered", 4), ("shared.runtime", 8),
                               ("pool.budget.1.2", 4), ("tokens.entered", 4), ("passwords.entered", 4), ("listening.callback", 1)]:
                assert lines.count(key) == count, key
            assert [line for line in lines if line.startswith("worker.entered.")] == [
                f"worker.entered.{i}" for i in range(4)]
            accepts = []

            def request(index, method, path, **options):
                child.stdin.write(f"{index}\n".encode())
                child.stdin.flush()
                reply = wire.request(port, method, path, **options)
                accepts.append(f"accepted.{index}")
                observed_accepts = [s for s in events.read_text().splitlines() if s.startswith("accepted.")]
                assert observed_accepts == accepts, "request did not reach the selected acceptor"
                return reply
            yield request
            if native:
                native_shutdown(child, port, events, release)
            else:
                child.stdin.write(b"stop\n")
                child.stdin.flush()
                assert child.wait(timeout=8) == 0, "worker shutdown failed"
            lines = events.read_text().splitlines()
            for i in range(4):
                prefix = f"unwind.{i}."
                assert [line.removeprefix(prefix) for line in lines if line.startswith(prefix)] == [
                    "passwords.leaving", "passwords.returned", "tokens.leaving", "tokens.returned", "pool.returned"]
            for label in ("pool", "tokens", "passwords"):
                assert lines.count(label + ".returned") == 4, "resource still live after join"
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)
            for channel in (child.stdin, child.stdout, child.stderr):
                channel.close()


def authenticate(req, email, password, *, check_guards=False):
    before = wire.pair_redirect(req(0, "GET", "/login"), "/login")
    form = {"email": email, "password": password, "_token": before["csrf"]}
    if check_guards:
        state = wire.authorization_state()
        wire.clean(req(1, "POST", "/login", pair=before, form=form, origin=False), 403)
        wire.clean(req(2, "POST", "/login", pair=before, form=dict(form, _token="invalid")), 403)
        assert wire.authorization_state() == state
    active = wire.pair_redirect(req(1, "POST", "/login", pair=before, form=form), "/account")
    assert all(before[k] != active[k] for k in before)
    wire.clean(req(2, "GET", "/account", pair=active), 200)
    wire.clean(req(3, "GET", "/account", pair=before), 403)
    return active


def logout(req, active):
    wire.pair_redirect(req(3, "POST", "/logout", pair=active, form={"_token": active["csrf"]}),
                       "/login", clear=True)
    wire.clean(req(0, "GET", "/account", pair=active), 403)


def shared_quota(req):
    for _ in range(3):
        catalog.psql("ADMIN", """TRUNCATE fw_sessions, fw_form_buckets;
            UPDATE fw_session_gate SET physical=0, floor_ms=0;
            UPDATE fw_form_gate SET physical=0, floor_ms=0""")
        for i in range(20):
            wire.pair_redirect(req(i % 4, "GET", "/login"), "/login")
            if i == 0:
                first = catalog.psql("ADMIN", "SELECT floor_ms / 60000 FROM fw_form_gate")
        peer_attempts = "SELECT attempts FROM fw_form_buckets WHERE key LIKE 'q1/p%'"
        before = catalog.psql("ADMIN", peer_attempts)
        limited = req(1, "GET", "/login")
        after = catalog.psql("ADMIN", peer_attempts)
        if first == catalog.psql("ADMIN", "SELECT floor_ms / 60000 FROM fw_form_gate"):
            wire.clean(limited, 429)
            assert (before, after) == ("20", "20"), "durable peer quota changed on refusal"
            return
    raise AssertionError("no single-minute quota sample")


def run(cli, setup, observed, grants, recent_grants):
    env, email, password = wire.owned_setup(cli, setup, "rehash@example.test")
    other = "sibling@example.test"
    other_password = secrets.token_urlsafe(32)
    assert catalog.setup(other, other_password.encode())[0] == 0
    with server(observed, env) as req:
        active = authenticate(req, email, password, check_guards=True)
        sibling = authenticate(req, other, other_password)
        logout(req, sibling)
        wire.clean(req(0, "GET", "/account", pair=active), 200)
        catalog.psql("ADMIN", "UPDATE fw_accounts SET generation=generation+1 WHERE email_key='rehash@example.test'")
        wire.clean(req(2, "GET", "/account", pair=active), 403)
        shared_quota(req)
    catalog.psql("ADMIN", """TRUNCATE fw_sessions, fw_form_buckets, fw_login_buckets;
        UPDATE fw_session_gate SET physical=0; UPDATE fw_form_gate SET physical=0; UPDATE fw_login_gate SET physical=0""")
    with server(observed, env, native=True):
        pass
    promote = rehash.install_role(Path(grants), env, cli)
    with server(observed, promote, "--account-passwords=promote") as req:
        logout(req, authenticate(req, email, password))
        assert rehash.profile(email) == "fw-argon2id-v2|2|2"
    with server(observed, env, "--account-passwords=mixed") as req:
        logout(req, authenticate(req, email, password))
        assert rehash.profile(email) == "fw-argon2id-v2|2|2"
    qualified = recent.install(cli, recent_grants, env)
    for mixed in (False, True):
        recent.reset_admission()
        flags = ["--recent-password"] + (["--account-passwords=mixed"] if mixed else [])
        with server(observed, qualified, *flags) as req:
            active = authenticate(req, other, other_password)
            wire.clean(req(2, "POST", recent.EMAIL_FORM, pair=active,
                           form={"_token": active["csrf"], "password": other_password}), 303, recent.EMAIL_VIEW)
            body = req(3, "GET", recent.EMAIL_VIEW, pair=active)[2]
            assert other.encode() in body and email.encode() not in body
            if mixed:
                separate = authenticate(req, email, password)
                wire.clean(req(0, "GET", recent.EMAIL_VIEW, pair=separate), 403)
                wire.clean(req(3, "POST", recent.EMAIL_FORM, pair=separate,
                               form={"_token": separate["csrf"], "password": password}), 303, recent.EMAIL_VIEW)
                own = req(0, "GET", recent.EMAIL_VIEW, pair=separate)
                assert own[0] == 200 and email.encode() in own[2] and other.encode() not in own[2]
                logout(req, separate)
            logout(req, active)
            assert not recent.receipt(active)
    print("PASS selected four-domain account crossover, global quota, promotion, mixed and recent profiles")


if __name__ == "__main__":
    run(*(str(Path(path).resolve()) for path in sys.argv[1:]))
