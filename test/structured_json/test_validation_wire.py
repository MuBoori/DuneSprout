"""Exercise typed input through the linked account listener and an owned mutation."""
from contextlib import closing
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog
import test_account_wire as wire


def login(port, email, password):
    anonymous = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    return wire.pair_redirect(wire.request(port, "POST", "/login", pair=anonymous,
        form={"_token": anonymous["csrf"], "email": email, "password": password}), "/account")


def envelope(token, value):
    return '{"_token":' + json.dumps(token) + ',"input":' + value + "}"


def post(port, body, pair, *, origin=True, media="application/json", duplicate_media=False):
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as connection:
        connection.putrequest("POST", "/validate/json")
        if pair:
            connection.putheader("Cookie", "; ".join("fw-dev-" + key + "=" + val for key, val in pair.items()))
        if origin:
            connection.putheader("Origin", f"http://127.0.0.1:{port}")
        connection.putheader("Content-Type", media)
        if duplicate_media:
            connection.putheader("Content-Type", media)
        data = body.encode("utf-8")
        connection.putheader("Content-Length", str(len(data)))
        connection.endheaders(data)
        response = connection.getresponse()
        return response.status, response.headers, response.read()


def expect(response, code, location="/account"):
    status, headers, body = response
    assert status == code, (status, code)
    assert headers.get("Cache-Control") == "no-store" and not headers.get_all("Set-Cookie")
    if code == 303:
        assert body == b"" and headers.get_all("Location") == [location]
    else:
        assert body == {422: b"Invalid input", 403: b"Forbidden", 413: b"Request body too large"}[code]


def state():
    return catalog.psql("MIGRATION", """SELECT v.total
        FROM public.validation_writes v JOIN public.fw_accounts a ON v.owner = a.id
        ORDER BY a.email_key""")


def writes_since(offset):
    with server_log.open("rb") as log:
        log.seek(offset)
        return log.read().count(b'UPDATE "public"."validation_writes"')


def previews_since(offset):
    with server_log.open("rb") as log:
        log.seek(offset)
        return log.read().count(b'FROM "public"."validation_writes"')


demo, setup, fixture = map(lambda name: str(Path(name).resolve()), sys.argv[1:])
env, alice, password = wire.owned_setup(demo, setup, "validation-a@example.test")
bob, bob_password = "validation-b@example.test", secrets.token_urlsafe(32)
assert catalog.setup(bob, bob_password.encode())[0] == 0
catalog.psql("ADMIN", """CREATE ROLE framework_validation LOGIN;
    GRANT CONNECT ON DATABASE framework_test TO framework_validation;
    ALTER ROLE framework_validation SET log_statement='all';
    ALTER ROLE framework_validation SET log_parameter_max_length=0;
    ALTER ROLE framework_validation SET log_parameter_max_length_on_error=0""")
catalog.psql("MIGRATION", """
    CREATE TABLE public.validation_writes (owner bigint PRIMARY KEY, total bigint NOT NULL);
    INSERT INTO public.validation_writes SELECT id, 0 FROM public.fw_accounts;
    GRANT USAGE ON SCHEMA public TO framework_validation;
    GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot)
        ON public.fw_accounts TO framework_validation;
    GRANT SELECT (gate_key,version,capacity,physical,floor_ms), UPDATE (floor_ms)
        ON public.fw_session_gate TO framework_validation;
    GRANT SELECT (id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,
        observed_ms,idle_end_ms,absolute_end_ms), UPDATE (recipient_lock)
        ON public.fw_sessions TO framework_validation;
    GRANT SELECT (owner,total), UPDATE (total) ON public.validation_writes TO framework_validation
""")
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
env["FRAMEWORK_TEST_VALIDATION_URI"] = "postgresql:///?" + urlencode(
    {"host": socket, "dbname": "framework_test", "user": "framework_validation"})
server_log = Path(socket).parent / "server.log"
with wire.server(env=env, exe=fixture) as port:
    first, second = login(port, alice, password), login(port, bob, bob_password)
    offset = server_log.stat().st_size
    valid = '{"items":[{"id":9007199254740993,"count":2},{"id":9007199254740992,"count":3}], "operation":{"factor":3,"kind":"weighted"}}'
    good = envelope(first["csrf"], valid)
    at_body_limit = good.ljust(4096)
    assert len(at_body_limit.encode("utf-8")) == 4096

    invalid = [
        good + " unexpected",
        envelope(first["csrf"], '{"operation":{"kind":"direct"}}'),
        envelope(first["csrf"], '{"items":[],"operation":{"kind":"direct"}}'),
        envelope(first["csrf"], '{"items":null,"operation":{"kind":"direct"}}'),
        envelope(first["csrf"], valid.replace('"count":3', '"count":"3"')),
        envelope(first["csrf"], valid.replace('"count":3', '"count":1e0')),
        envelope(first["csrf"], valid.replace('"count":3', '"count":null')),
        envelope(first["csrf"], valid.replace('"count":3', '"unknown-private-field":3')),
        envelope(first["csrf"], valid.replace('"count":3', '"count":3,"c\\u006funt":3')),
        envelope(first["csrf"], valid.replace('"id":9007199254740992', '"id":9007199254740993')),
        envelope(first["csrf"], valid.replace('"weighted"', '"unknown-private-kind"')),
        envelope(first["csrf"], valid.replace('"weighted"', '"direct"')),
        envelope(first["csrf"], valid.replace('"factor":3,', '')),
        envelope(first["csrf"], valid.replace('"count":3', '"count":' + "[" * 10 + "3" + "]" * 10)),
        envelope(first["csrf"], valid.replace('"count":3', '"count":' + json.dumps("x" * 257))),
        envelope(first["csrf"], valid.replace('"count":3', '"count":' + json.dumps({f"key{i}": i for i in range(13)}))),
    ]
    for value in invalid:
        expect(post(port, value, first), 422)
    expect(post(port, at_body_limit + " ", first), 413)
    expect(post(port, good, first, media="text/plain"), 422)
    expect(post(port, good, first, duplicate_media=True), 422)
    expect(post(port, good, None), 403)
    expect(post(port, good, first, origin=False), 403)
    expect(post(port, good, second), 403)
    expect(post(port, good, dict(first, csrf=second["csrf"])), 403)
    expect(post(port, '{"input":' + valid + "}", first), 403)
    duplicate_token = '{"_t\\u006fken":' + json.dumps(first["csrf"]) + "," + good[1:]
    expect(post(port, duplicate_token, first), 403)

    form = "/validate/form"
    preview = "/validate/form/preview"
    token = ("_token", second["csrf"])
    for fields in ([token], [token, ("count", "")], [token, ("count", "+2")],
                   [token, ("count", "1.0")], [token, ("count", "7")],
                   [token, ("count", "1"), ("label", "")],
                   [token, ("count", "1"), ("label", "x" * 65)],
                   [token, ("count", "1"), ("count", "2")],
                   [token, ("count", "1"), ("private-unknown-form", "1")]):
        for route in (form, preview):
            expect(wire.request(port, "POST", route, pair=second, form=fields), 422)
    for route in (form, preview):
        expect(wire.request(port, "POST", route, pair=second,
            form=[("_token", first["csrf"]), ("count", "2")]), 403)
        expect(wire.request(port, "POST", route, pair=second,
            form=[("_token", first["csrf"]), ("count", "not-an-integer")]), 403)
        expect(wire.request(port, "POST", route, pair=second,
            form=[token, ("count", "2"), ("label", "x" * 4096)]), 413)
    expect(wire.request(port, "POST", preview, pair=second, origin=False, form=[token, ("count", "2")]), 403)
    expect(wire.request(port, "POST", preview, form=[token, ("count", "2")]), 403)
    assert previews_since(offset) == 0
    # Optional absence and a value exactly at the decoded field byte cap both validate.
    for fields in ([token, ("count", "2")], [token, ("count", "2"), ("label", "λ" * 32)]):
        expect(wire.request(port, "POST", preview, pair=second, form=fields), 303)
    assert previews_since(offset) == 2

    assert state() == "0\n0"
    assert writes_since(offset) == 0

    expect(post(port, at_body_limit, first, media="application/json; charset=utf-8"), 303)
    assert state() == "15\n0"
    expect(wire.request(port, "POST", form, pair=second, form=[token, ("count", "6")]), 303)
    assert state() == "15\n6"
    assert writes_since(offset) == 2

    # All eight declared UTF-8 values can reach their byte limit together.
    desk = "/account/desk/save"
    values = [(name, "λ" * 128) for name in
              ("subject", "detail", "team", "project", "contact", "status", "tag", "reply")]
    assert 4096 < len(urlencode([token, *values])) < 8192
    status, _, body = wire.request(port, "GET", "/account/desk", pair=second)
    assert status == 200, status
    assert b'action="/account/desk/save"' in body
    for name, _ in [token, *values]:
        assert body.count(f'name="{name}"'.encode()) == 1
    for bad in ([*values[:-1]], [*values, ("owner", "1")], [*values[:-1], values[0]],
                [*values[:-1], ("owner", "1")], [*values[:-1], ("reply", "λ" * 128 + " ")],
                [*values[:-1], ("reply", b"\xff")]):
        expect(wire.request(port, "POST", desk, pair=second, form=[token, *bad]), 422)
    for length, code in ((8192, 422), (8193, 413)):
        single = [token, ("subject", "")]
        padded = [token, ("subject", "x" * (length - len(urlencode(single))))]
        expect(wire.request(port, "POST", desk, pair=second, form=padded), code)
    expect(wire.request(port, "POST", desk, pair=second, form=values), 403)
    expect(wire.request(port, "POST", desk, pair=second, form=[token, token, *values[:-1]]), 403)
    expect(wire.request(port, "POST", desk, pair=first, form=[token, *values]), 403)
    expect(wire.request(port, "POST", desk, pair=second, form=[token, *values], origin=False), 403)
    assert state() == "15\n6" and writes_since(offset) == 2
    expect(wire.request(port, "POST", desk, pair=second, form=[token, *reversed(values)]), 303, "/account/desk")
    assert state() == "15\n2048" and writes_since(offset) == 3
    small = "/validate/limited"
    for fields in ([("count", "11")], [("count", "6")], [("count", "2"), ("label", "λx")],
                   [("count", "2"), ("label", "xx ")], [("count", "2"), ("label", b"\xff")]):
        expect(wire.request(port, "POST", small, pair=second, form=[token, *fields]), 422)
    assert state() == "15\n2048" and writes_since(offset) == 3
    expect(wire.request(port, "POST", small, pair=second, form=[token, ("count", "3"), ("label", "λ")]), 303)
    assert state() == "15\n3" and writes_since(offset) == 4

    assert wire.request(port, "POST", "/logout", pair=first, form={"_token": first["csrf"]})[0] == 303
    expect(post(port, good, first), 403)
    assert state() == "15\n3" and writes_since(offset) == 4

print("Protected JSON and form admission rejected invalid input and committed only the four scoped valid writes.")
