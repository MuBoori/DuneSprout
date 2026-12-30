"""Rotate and revoke real account credentials on one owned loopback socket."""

from contextlib import closing
from http.client import HTTPConnection
from pathlib import Path
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_wire as wire


cli, setup = (str(Path(entry).resolve()) for entry in sys.argv[1:])
env, email, password = wire.owned_setup(cli, setup, "reuse@example.test")

with wire.server("--accounts", "--keep-alive", "--port=0", env=env, exe=cli) as port, \
        closing(HTTPConnection("127.0.0.1", port, timeout=8)) as conn:
    conn.connect()
    socket = conn.sock
    assert socket is not None

    def exchange(method, path, pair=None, form=None, close=False):
        headers = {}
        if pair is not None:
            headers["Cookie"] = "; ".join(f"fw-dev-{name}={value}" for name, value in pair.items())
        if form is not None:
            headers["Origin"] = f"http://127.0.0.1:{port}"
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        if close:
            headers["Connection"] = "close"
        conn.request(method, path, urlencode(form) if form is not None else None, headers)
        assert conn.sock is socket, "account request opened a second socket"
        with conn.getresponse() as reply:
            assert reply.will_close == close
            assert reply.headers.get_all("Connection", []) == (["close"] if close else [])
            return reply.status, reply.headers, reply.read()

    anonymous = wire.pair_redirect(exchange("GET", "/login"), "/login")
    wire.stored(anonymous, False)
    form = wire.Form(wire.clean(exchange("GET", "/login", anonymous), 200))
    assert dict(form.fields)["_token"] == anonymous["csrf"], "unexpected anonymous form scope"

    active = wire.pair_redirect(exchange("POST", "/login", anonymous, {
        "_token": anonymous["csrf"], "email": email, "password": password,
    }), "/account")
    assert all(active[name] != anonymous[name] for name in active), "session rotation did not issue a fresh pair"
    wire.stored(active, True)
    before_denial = wire.authorization_state()
    assert wire.clean(exchange("GET", "/account", anonymous), 403) == b"Forbidden"
    assert wire.clean(exchange("GET", "/account"), 403) == b"Forbidden"
    assert wire.authorization_state() == before_denial, "denial changed durable account authority"
    account = wire.Form(wire.clean(exchange("GET", "/account", active), 200))
    assert account.fields == [("_token", active["csrf"])], "unexpected authenticated form scope"

    wire.pair_redirect(exchange("POST", "/logout", active, {"_token": active["csrf"]}), "/login", clear=True)
    assert wire.occupancy() == "0|0", "logout retained account authority"
    assert wire.clean(exchange("GET", "/account", active, close=True), 403) == b"Forbidden"
    assert conn.sock is None, "terminal account response did not close"

print("One loopback socket verified anonymous issuance, paired rotation, independent denial and durable logout.")
