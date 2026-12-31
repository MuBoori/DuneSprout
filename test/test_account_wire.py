"""Run the actual local composition with an owned fixture and no credential logging."""
import base64
from contextlib import contextmanager, nullcontext
from email.message import Message
import hashlib
from http.client import HTTPConnection
from html.parser import HTMLParser
import os
from pathlib import Path
import secrets
import select
import socket
import subprocess
import sys
from urllib.parse import urlencode
import tempfile

import test_account_catalog as catalog
from test_browser_wire import fixed_reply, parse_response, receive_to_eof

CLI = None
BASE = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_")}


def environment(mode, **extra):
    return dict(BASE, **({"FRAMEWORK_ENV": mode} if mode is not None else {}), **extra)


def refused(args, env, code, message, exe=CLI):
    res = subprocess.run([exe or CLI, "serve", *args], env=env, capture_output=True, timeout=8)
    assert (res.returncode, res.stdout, res.stderr) == (code, b"", (message + "\n").encode()), (
        res.returncode, message)


STARTUP_STATUS_CATEGORIES = {
    (2, b"Invalid account configuration"): "account configuration invalid",
    (2, b"Invalid account configuration."): "account configuration invalid",
    (2, b"Invalid environment"): "listener environment invalid",
    (2, b"Invalid limits"): "listener limits invalid",
    (2, b"Invalid listener configuration."): "listener configuration",
    (2, b"Invalid route registry"): "route registry invalid",
    (2, b"Invalid route registry."): "route registry invalid",
    (3, b"Production listener disabled"): "production listener disabled",
    (3, b"Production listener disabled."): "production listener disabled",
    (5, b"Account services unavailable"): "account services unavailable",
    (5, b"Account services unavailable."): "account services unavailable",
    (5, b"Listener unavailable"): "listener unavailable",
    (5, b"Listener unavailable."): "listener unavailable",
}

STARTUP_RUNTIME_CATEGORIES = (
    (b"Fatal error: cannot load shared library ", "bytecode shared-library loading"),
    (b"Fatal error: unknown C primitive ", "bytecode native primitive"),
    (b'Fatal error: exception Failure("installed Auth listener configuration failed")', "listener configuration"),
    (b'Fatal error: exception Failure("installed Auth database configuration failed")', "database configuration"),
    (b'Fatal error: exception Failure("installed Auth service bootstrap failed")', "service bootstrap"),
    (b'Fatal error: exception Failure("installed Auth listener start failed")', "listener start"),
    (b'Fatal error: exception Failure("expected owned fixture invocation")', "unexpected fixture argument"),
)

# Highest completed or attempted startup boundary, independent of unwind order.
STARTUP_MILESTONES = (
    (b"accept.loop", "accept loop entered"),
    (b"listening.callback", "readiness callback reached"),
    (b"listener.bind.ready", "loopback bind completed"),
    (b"listener.bind.called", "loopback bind attempted"),
    (b"listener.scope.called", "account services acquired"),
    (b"service.create.refused", "account validation refused"),
    (b"service.create.called", "account validation attempted"),
    (b"admission.create.refused", "admission refused"),
    (b"admission.create.called", "admission attempted"),
    (b"dummy.hash.refused", "password dummy refused"),
    (b"dummy.hash.called", "password dummy attempted"),
    (b"passwords.entered", "password worker entered"),
    (b"passwords.called", "password worker attempted"),
    (b"tokens.entered", "token worker entered"),
    (b"tokens.called", "token worker attempted"),
    (b"pool.entered", "pool scope entered"),
    (b"pool.called", "pool scope attempted"),
    (b"config.read", "account configuration read"),
)


def startup_category(status, stderr):
    lines = stderr.splitlines()
    known = {STARTUP_STATUS_CATEGORIES[status, line] for line in lines
             if (status, line) in STARTUP_STATUS_CATEGORIES}
    if len(known) == 1:
        return known.pop()
    if len(known) > 1:
        return "unclassified"
    for marker, category in STARTUP_RUNTIME_CATEGORIES:
        if any(line.startswith(marker) for line in lines):
            return category
    return "unclassified"


def startup_observation(event_log):
    if event_log is None:
        return ""
    events = set(event_log.read(4096).splitlines())
    for marker, label in STARTUP_MILESTONES:
        if marker in events:
            return f", observed={label}"
    return ", observed=no startup milestone"


@contextmanager
def server(*args, env, exe=CLI, cwd=None, startup_events=None):
    # The caller supplies only an owned fixture log. Keep the pre-launch
    # offset and ignore earlier records from another launch on the same path.
    event_source = nullcontext(None) if startup_events is None else startup_events.open("rb")
    with event_source as event_log:
        if event_log is not None:
            event_log.seek(0, os.SEEK_END)
        p = subprocess.Popen([exe or CLI, "serve", *args], env=env, cwd=cwd,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            assert select.select([p.stdout], [], [], 10)[0], (
                "listening deadline" + startup_observation(event_log))
            line = p.stdout.readline()
            if not line:
                code = p.wait(timeout=4)
                category = startup_category(code, p.stderr.read(4096))
                observed = startup_observation(event_log)
                raise AssertionError(f"listener exited before readiness: status={code}, category={category}{observed}")
            assert line.startswith(b"LISTENING 127.0.0.1:"), "unexpected listener startup record"
            yield int(line.split(b":")[1])
        finally:
            p.terminate()
            p.wait(timeout=5)
            p.stdout.close()
            p.stderr.close()


def capture(port, method, path, *, pair=None, form=None, origin=True, accept=None):
    c = HTTPConnection("127.0.0.1", port, timeout=8)
    headers = {}
    if accept is not None:
        headers["Accept"] = accept
    if pair:
        headers["Cookie"] = "; ".join("fw-dev-" + k + "=" + v for k, v in pair.items())
    if origin and method == "POST":
        headers["Origin"] = f"http://127.0.0.1:{port}"
    if form is not None:
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    try:
        c.request(method, path, urlencode(form) if form is not None else None, headers)
        return receive_to_eof(c.sock)
    finally:
        c.close()


def response(raw):
    status, fields, body = parse_response(raw)
    headers = Message()
    for name, value in fields:
        headers[name.decode("ascii")] = value.decode("latin-1")
    return status, headers, body


def request(port, method, path, **options):
    return response(capture(port, method, path, **options))


def legacy():
    for mode in (None, "production", "other"):
        refused(["--port=-1"], environment(mode), 2 if mode == "other" else 3,
                "Invalid environment" if mode == "other" else "Production listener disabled")
    for mode in ("development", "test"):
        for option, value in [("port", "65536"), ("request-timeout", "0"),
                              ("request-timeout", "1e30"), ("request-timeout", "nan"),
                              ("max-body-bytes", "-1"), ("max-header-bytes", "127")]:
            refused(["--" + option + "=" + value], environment(mode), 2, "Invalid limits")
    # Check the CLI default without competing for a developer's listener.
    # Cmdliner derives this help entry from the same option used by serve.
    help_text = subprocess.check_output([CLI, "serve", "--help=plain"],
                                        env=environment("test"), timeout=8)
    assert b"--port=INT (absent=8080)" in help_text
    for args in ([], ["--max-body-bytes", "0"]):
        with server("--port", "0", *args, env=environment("test")) as port:
            assert port > 0 and request(port, "GET", "/health")[0] == 200
    print("legacy environment, declared default port and ephemeral listener limits passed", flush=True)


def plain():
    with tempfile.TemporaryDirectory() as owned:
        cwd = Path(owned)
        cwd.chmod(0o555)
        try:
            env = environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL="unused",
                              FRAMEWORK_DATABASE_URL="invalid", FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
            with server("--port", "0", env=env, cwd=cwd) as port:
                assert request(port, "GET", "/health")[0] == 200
                assert request(port, "GET", "/private")[0] == 403
                assert request(port, "GET", "/login")[0] == 503, "declared account route missing or wrong no-service response"
                assert request(port, "POST", "/login", origin=False)[0] == 403
                assert request(port, "POST", "/login")[0] == 503
            assert not list(cwd.iterdir())
        finally:
            cwd.chmod(0o700)


def pair_redirect(response, location, *, clear=False):
    status, headers, body = response
    assert body == b"" and headers.get_all("Cache-Control") == ["no-store"]
    assert headers.get_all("Referrer-Policy") == ["no-referrer"]
    assert status == 303 and headers.get_all("Location") == [location]
    values = headers.get_all("Set-Cookie", [])
    assert len(values) == 2
    pair = {}
    for value in values:
        field, *attrs = value.split("; ")
        name, token = field.split("=", 1)
        assert name in ("fw-dev-session", "fw-dev-csrf") and name[7:] not in pair
        assert attrs == ["HttpOnly", "Path=/", "SameSite=Lax"] + (["Max-Age=0"] if clear else [])
        assert (token == "") if clear else len(token) == 43
        pair[name[7:]] = token
    return pair


def clean(response, status, target=None):
    code, headers, body = response
    assert code == status and not headers.get_all("Set-Cookie")
    assert headers.get_all("Location", []) == ([target] if target else [])
    if status == 200:
        assert headers.get_all("Referrer-Policy") == ["same-origin"]
        assert "form-action 'self'" in headers["Content-Security-Policy"]
    return body


class Form(HTMLParser):
    def __init__(self, body):
        super().__init__()
        self.forms = []
        self.fields = []
        self.current_form = None
        self.token_controls = []
        self.feed(body.decode())
        self.close()
        assert self.current_form is None, "unclosed fixture form"

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "form":
            assert self.current_form is None, "nested fixture form"
            self.current_form = tuple(attrs)
            self.forms.append((values["method"].lower(), values["action"]))
        if tag == "input" and "name" in values:
            self.fields.append((values["name"], values.get("value", "")))
        if ("name", "_token") in attrs:
            self.token_controls.append((self.current_form, tag, values.get("type"),
                                        values.get("value"), self.get_starttag_text()))

    def handle_endtag(self, tag):
        if tag == "form":
            assert self.current_form is not None, "unmatched fixture form end"
            self.current_form = None


def check_account_page(raw, csrf, forbidden):
    if any(value.encode("ascii") in raw for value in forbidden):
        raise AssertionError("sensitive value in complete account response")
    body = clean(response(raw), 200)
    form = Form(body)
    field = f'<input type="hidden" name="_token" value="{csrf}">'
    owner = (("method", "post"), ("action", "/logout"))
    expected = (owner, "input", "hidden", csrf, field)
    assert raw.count(csrf.encode("ascii")) == 1 and form.token_controls == [expected], "unexpected account CSRF placement"
    assert form.forms == [("post", "/logout")] and form.fields == [("_token", csrf)]


def account_oracle_controls():
    def rejects(check, expected):
        try:
            check()
        except AssertionError as error:
            assert error.args == (expected,), "unexpected account fixture diagnostic"
        else:
            raise AssertionError("invalid account observation accepted")

    frame = fixed_reply(b"403 Forbidden", b"Forbidden")
    assert clean(response(frame), 403) == b"Forbidden"
    rejects(lambda: response(frame + frame), "incorrect complete response length")

    csrf, private = "inert-csrf-marker", "inert-private-marker"
    body = (b'<form method="post" action="/logout"><input type="hidden" name="_token" '
            b'value="inert-csrf-marker"></form>')
    def page(body, extra=b""):
        raw = fixed_reply(b"200 OK", body, extra).replace(
            b"referrer-policy: no-referrer", b"referrer-policy: same-origin", 1)
        check_account_page(raw, csrf, (private,))
    page(body)
    rejects(lambda: page(body + b"<!--inert-private-marker-->"), "sensitive value in complete account response")
    rejects(lambda: page(body, b"x-extra: inert-private-marker\r\n"), "sensitive value in complete account response")
    rejects(lambda: page(body + b"inert-csrf-marker"), "unexpected account CSRF placement")
    rejects(lambda: page(body.replace(b'type="hidden"', b'type="text"')), "unexpected account CSRF placement")
    # Preserve the lexical identity and owner of the actual parsed control.
    field = b'<input type="hidden" name="_token" value="inert-csrf-marker">'
    rejects(lambda: page(body.replace(field, field.replace(b'"', b"'"))), "unexpected account CSRF placement")
    rejects(lambda: page(body.replace(field, b"") + field), "unexpected account CSRF placement")
    rejects(lambda: page(body.replace(b"</form>", b'<button name="_token"></button></form>')),
            "unexpected account CSRF placement")


def digests(pair):
    def digest(brand):
        purpose = f"framework.accounts.{brand}.v1".encode()
        raw = base64.urlsafe_b64decode(pair[brand] + "=")
        data = b"framework/token/v1/" + bytes([len(purpose)]) + purpose + raw
        return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).decode().rstrip("=")
    return digest("session"), digest("csrf")


def stored(pair, active):
    actual = catalog.psql("ADMIN", "SELECT session_digest, csrf_digest, account_id IS NOT NULL FROM fw_sessions")
    expected = digests(pair)
    assert actual == "|".join((*expected, "t" if active else "f")), "stored candidate mismatch"
    return expected


def occupancy():
    return catalog.psql("ADMIN", "SELECT physical, (SELECT count(*) FROM fw_sessions) FROM fw_session_gate")


def revision():
    return catalog.psql("ADMIN", "SELECT revision FROM fw_sessions")


def login_attempts():
    return catalog.psql("ADMIN", "SELECT coalesce(sum(attempts),0) FROM fw_login_buckets")


def authorization_state(*, include_session_floor=True):
    gate = "row_to_json(g)" if include_session_floor else "to_jsonb(g) - 'floor_ms'"
    return catalog.psql("ADMIN", f"""
        SELECT json_build_array((SELECT json_agg(a ORDER BY id) FROM fw_accounts a),
          (SELECT json_agg(s ORDER BY id) FROM fw_sessions s),
          (SELECT {gate} FROM fw_session_gate g),
          (SELECT row_to_json(g) FROM fw_form_gate g),
          (SELECT row_to_json(g) FROM fw_login_gate g),
          (SELECT json_agg(b ORDER BY key) FROM fw_form_buckets b),
          (SELECT json_agg(b ORDER BY key) FROM fw_login_buckets b))
    """)


def owned_setup(cli, setup, email):
    catalog.require_owned_environment()
    catalog.CLI, catalog.SETUP = cli, setup
    catalog.cli("migrate")
    catalog.install_accounts()
    password = secrets.token_urlsafe(32)
    assert catalog.setup(email, password.encode())[0] == 0, "owned account setup failed"
    return environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"]), email, password


def wire_denials(port, pair, email, password):
    valid = {"_token": pair["csrf"], "email": email, "password": password}
    cookies = [f"fw-dev-{key}={value}" for key, value in pair.items()]
    one, two = cookies
    cookie = "; ".join(cookies)
    protected = "; ".join(f"__Host-fw-{key}={value}" for key, value in pair.items())
    own = f"http://127.0.0.1:{port}"
    distinct = f"http://127.0.0.1:{port + 1 if port < 65535 else port - 1}"
    cases = [
        ("duplicate pair field", [cookie, cookie], [own], valid),
        ("protected pair on loopback", [protected], [own], valid),
        ("both cookie profiles", [f"{cookie}; {protected}"], [own], valid),
        ("protected companion with valid pair", [f"{cookie}; __Host-fw-csrf={pair['csrf']}"], [own], valid),
        ("protected session with valid pair", [f"__Host-fw-session={pair['session']}; {cookie}"], [own], valid),
        ("duplicate member", ["; ".join([one, two, one])], [own], valid),
        ("missing pair", [], [own], valid),
        ("missing companion", [one], [own], valid),
        ("wrong companion", [f"{one}; fw-dev-csrf={secrets.token_urlsafe(32)}"], [own], valid),
        ("wrong submitted token", [cookie], [own], dict(valid, _token=secrets.token_urlsafe(32))),
        ("missing Origin", [cookie], [], valid),
        ("duplicate equal Origin", [cookie], [own, own], valid),
        ("duplicate mixed Origin", [cookie], [own, distinct], valid),
        ("wrong Origin", [cookie], [distinct], valid),
    ]
    before = authorization_state()
    for label, cookie_fields, origin_fields, form in cases:
        body = urlencode(form).encode("ascii")
        head = [f"POST /login HTTP/1.1", f"Host: 127.0.0.1:{port}", "Connection: close",
                "Content-Type: application/x-www-form-urlencoded", f"Content-Length: {len(body)}",
                *(f"Cookie: {value}" for value in cookie_fields), *(f"Origin: {value}" for value in origin_fields)]
        with socket.create_connection(("127.0.0.1", port), timeout=4) as client:
            client.sendall("\r\n".join([*head, "", ""]).encode("ascii") + body)
            reply = receive_to_eof(client)
        assert reply == fixed_reply(b"403 Forbidden", b"Forbidden"), label
        assert authorization_state() == before, label
    print(f"owned wire rejected {len(cases)} cookie profile, pair, CSRF and Origin controls; fixed 403 and DB unchanged")


def quota_window():
    return int(catalog.psql("ADMIN", "SELECT floor(extract(epoch FROM clock_timestamp()) / 60)::bigint"))


def flow(port, email, pw):
    pair = pair_redirect(request(port, "GET", "/login"), "/login")
    anonymous_digests = stored(pair, False)
    form = Form(clean(request(port, "GET", "/login", pair=pair), 200))
    assert len(form.fields) == 3 and form.forms == [("post", "/login")] and dict(form.fields) == {
        "_token": pair["csrf"], "email": "", "password": ""}
    wire_denials(port, pair, email, pw)
    data = {"_token": pair["csrf"], "password": pw, "email": email}
    denied = request(port, "POST", "/login", pair=pair, form=dict(data, email="absent@example.org"))
    assert clean(denied, 403) == b"Forbidden" and denied[1].get_all("Retry-After") is None

    def login_window_charges():
        row = catalog.psql("ADMIN", """
            SELECT expires, sum(attempts) FROM fw_login_buckets
            WHERE expires=(SELECT expires FROM fw_login_buckets WHERE key='q1/g0:') GROUP BY expires
        """)
        return tuple(map(int, row.split("|")))

    denied_window, denied_charges = login_window_charges()
    assert denied_charges == 3, "denied login must reserve all three admission dimensions"
    active = pair_redirect(request(port, "POST", "/login", pair=pair, form=data), "/account")
    successful_window, successful_charges = login_window_charges()
    assert successful_window >= denied_window
    assert successful_charges == (6 if successful_window == denied_window else 3)
    reserved = login_attempts()
    assert all(pair[key] != active[key] for key in pair)
    active_digests = stored(active, True)
    clean(request(port, "GET", "/login", pair=active), 303, "/account")
    clean(request(port, "GET", "/account", pair=pair), 403)
    verifier = catalog.psql("ADMIN", "SELECT verifier FROM fw_accounts")
    forbidden = (email, pw, verifier, *pair.values(), active["session"], *anonymous_digests, *active_digests)
    for _ in range(2):
        check_account_page(capture(port, "GET", "/account", pair=active), active["csrf"], forbidden)
    pair_redirect(request(port, "POST", "/logout", pair=active, form={"_token": active["csrf"]}), "/login", clear=True)
    assert catalog.psql("ADMIN", "SELECT count(*) FROM fw_sessions") == "0"
    clean(request(port, "GET", "/account", pair=active), 403)
    assert login_attempts() == reserved, "reads and logout must preserve login admission"


def terminal_controls(port):
    # Each sample starts with an empty private allocation fixture. Rebuild
    # only when the database clock actually crossed its fixed-minute window.
    for sample in range(1, 4):
        catalog.psql("ADMIN", """
            TRUNCATE fw_sessions, fw_form_buckets;
            UPDATE fw_session_gate SET physical=0, floor_ms=0;
            UPDATE fw_form_gate SET physical=0, floor_ms=0;
        """)
        before = quota_window()
        pair_redirect(request(port, "GET", "/login"), "/login")
        first = int(catalog.psql("ADMIN", "SELECT floor_ms / 60000 FROM fw_form_gate"))
        for _ in range(19):
            pair_redirect(request(port, "GET", "/login"), "/login")
        limited = request(port, "GET", "/login")
        last = int(catalog.psql("ADMIN", "SELECT floor_ms / 60000 FROM fw_form_gate"))
        after = quota_window()
        assert before <= first <= last <= after, "allocation samples outside the database clock bracket"
        # The gate records the charged or denied decision's database timestamp.
        # The outside clock can roll over after the last request has completed.
        if first == last:
            assert clean(limited, 429) == b"Too many requests"
            hint = limited[1].get_all("Retry-After")
            assert len(hint) == 1 and hint[0].isdigit() and 1 <= int(hint[0]) <= 60
            print(f"qualified allocation sample {sample}: database clock {before}/{after}, "
                  f"decision windows {first}/{last}; 20 issues then 429")
            break
        # At least one of the first twenty charges belonged to an earlier
        # window, so this request can still allocate in the new window.
        pair_redirect(limited, "/login")
        print(f"discarded allocation sample {sample}: database clock {before}/{after}, "
              f"decision windows crossed {first}/{last}")
    else:
        raise AssertionError("no single-window allocation sample in three fresh owned fixtures")
    catalog.psql("ADMIN", "TRUNCATE fw_form_buckets; UPDATE fw_form_gate SET physical=0; "
                         "UPDATE fw_form_gate SET generation=2")
    unavailable = request(port, "GET", "/login")
    assert clean(unavailable, 503) == b"Service unavailable" and not unavailable[1].get_all("Retry-After")
    catalog.psql("ADMIN", "UPDATE fw_form_gate SET generation=1")
    assert request(port, "GET", "/login")[0] == 303
    catalog.psql("ADMIN", """
        TRUNCATE fw_sessions;
        INSERT INTO fw_sessions(session_digest,csrf_digest,generation,revision,opened_ms,
            observed_ms,idle_end_ms,absolute_end_ms)
        SELECT lpad(to_hex(n),42,'A') || 'A', repeat('B',42) || 'A',
            0,1,t,t,t+600000,t+1800000 FROM generate_series(1,256) n,
            (SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS t) clock;
        UPDATE fw_session_gate SET physical=256;
    """)
    capacity = request(port, "GET", "/login")
    assert clean(capacity, 503) == b"Service unavailable" and not capacity[1].get_all("Retry-After")
    assert catalog.psql("ADMIN", "SELECT count(*) FROM fw_sessions") == "256"


def live():
    env, email, pw = owned_setup(CLI, str(Path(sys.argv[2]).resolve()), "wire@example.test")
    refused(["--accounts"], environment("test", FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"]),
            2, "Invalid account configuration")
    refused(["--accounts"], environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL="invalid"),
            2, "Invalid account configuration")
    for mode, code, msg in [(None, 3, "Production listener disabled"), ("production", 3, "Production listener disabled"),
                            ("other", 2, "Invalid environment")]:
        refused(["--accounts", "--port=-1"], environment(mode, FRAMEWORK_ACCOUNTS_DATABASE_URL=env["FRAMEWORK_ACCOUNTS_DATABASE_URL"]), code, msg)
    for option, value in [("port", "-1"), ("request-timeout", "16"), ("max-header-bytes", "16385"),
                          ("max-body-bytes", "0"), ("max-body-bytes", "65537")]:
        refused(["--accounts", "--" + option + "=" + value], env, 2, "Invalid limits")
    with server("--accounts", "--port", "0", env=env) as port:
        flow(port, email, pw)
        terminal_controls(port)
        refused(["--accounts", "--port", str(port)], env, 5, "Listener unavailable")
        assert request(port, "GET", "/health")[0] == 200
    print("account wire, committed pair, clean form, exact redirects, clear and bind-failure controls passed")


def installed(exe, setup, listener):
    env, email, password = owned_setup(exe, setup, "installed@example.test")
    env["CAML_LD_LIBRARY_PATH"] = os.environ.get("CAML_LD_LIBRARY_PATH", "")
    with server("--accounts", "--port=0", env=env, exe=listener) as port:
        flow(port, email, password)
        assert occupancy() == "0|0", "installed composition effects"
    print("installed composition: issue, provider-backed rotation, protected projection, paired clear, "
          "old pair denied; physical=0 retained=0 and two independent login reservations")


if __name__ == "__main__":
    CLI = str(Path(sys.argv[1]).resolve())
    if sys.argv[-1] == "legacy":
        legacy()
    elif sys.argv[-1] == "plain":
        plain()
    elif sys.argv[3:4] == ["installed"]:
        installed(CLI, str(Path(sys.argv[2]).resolve()), str(Path(sys.argv[4]).resolve()))
    else:
        account_oracle_controls()
        legacy()
        plain()
        live()
