"""Native verification in the normal classified browser and real owned database."""
import base64
from contextlib import contextmanager
from dataclasses import dataclass
from email import policy
from email.parser import BytesParser
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

catalog.require_owned_environment()
store, executable, setup = [Path(path).resolve() for path in sys.argv[1:4]]
chrome = native.browser_binary(sys.argv[5])
assert chrome, "native registration requires Chrome"
subprocess.run([store, "migrate"], capture_output=True, timeout=25, check=True)
catalog.install_accounts()
catalog.psql("ADMIN", "CREATE ROLE framework_account_registration LOGIN; "
            "GRANT CONNECT ON DATABASE framework_test TO framework_account_registration")
catalog.psql("MIGRATION", Path(sys.argv[4]).read_text())
env = dict(os.environ, FRAMEWORK_TEST_REGISTRATION_URI="postgresql:///?" + urlencode(dict(
    host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_account_registration")))
existing, candidate = "existing@example.test", "new.+tag@example.test"
existing_password, password = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
catalog.SETUP = setup
assert catalog.setup(existing, existing_password.encode())[0] == 0

def read(process):
    assert select.select([process.stdout], [], [], 10)[0], "owned registration fixture response deadline"
    return process.stdout.readline()

@contextmanager
def server():
    with subprocess.Popen([executable, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=env) as process:
        try:
            ready = read(process)
            assert ready.startswith(b"LISTENING 127.0.0.1:"), "registration listener not ready"
            yield int(ready.split(b":")[-1]), process
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=6)

def dispatch(process):
    process.stdin.write(b"dispatch\n")
    process.stdin.flush()
    return read(process)

def code(process):
    capture = dispatch(process)
    assert capture.startswith(b"CAPTURE "), "message absent from owned capture"
    mail = BytesParser(policy=policy.default).parsebytes(base64.b64decode(capture.split()[1], validate=True))
    assert mail["To"] == candidate and mail["Subject"] == "Verify your email"
    body = mail.get_body().get_content()
    token = body.splitlines()[2]
    assert len(token) == 43 and "/verify-email?" not in body
    return token

def statuses(hops):
    return [hop[2]["status"] for hop in hops]

def cookies(browser):
    return {cookie["name"].removeprefix("fw-dev-"): cookie["value"] for cookie in browser.cookies()}


@dataclass(frozen=True)
class Quota:
    floor: int
    width: int
    attempts: int
    expires: int


def quota(phase):
    assert phase in ("request", "verify")
    row = catalog.psql("MIGRATION", f"""
        SELECT gate.floor_ms, gate.width_ms, coalesce(bucket.attempts, 0), coalesce(bucket.expires, 0)
        FROM fw_registration_{phase}_gate AS gate
        LEFT JOIN fw_registration_{phase}_buckets AS bucket ON bucket.key = 'q1/g0:'
        WHERE gate.id = 1
    """)
    return Quota(*map(int, row.split("|")))


@contextmanager
def charged(phase):
    before = quota(phase)
    yield
    after = quota(phase)
    assert after.width == before.width > 0 and after.floor >= before.floor
    assert after.expires == (after.floor // after.width + 1) * after.width
    assert after.expires >= before.expires
    expected = before.attempts + 1 if after.expires == before.expires else 1
    assert after.attempts == expected, f"{phase} quota expected {expected} attempts, observed {after.attempts}"


def wait_for_quota_expiration(expires):
    deadline = time.monotonic() + 65
    while time.monotonic() < deadline:
        now = int(catalog.psql("MIGRATION", "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"))
        if now >= expires:
            return
        time.sleep(min((expires - now) / 1000, 1))
    raise AssertionError("PostgreSQL clock did not cross the verification quota window")


manifest = json.loads(subprocess.check_output([executable, "routes"], env=env, timeout=12))
routes = [route for route in manifest["data"]["routes"] if route["name"].startswith("accounts.registration.")]
assert [(r["method"],r["path"],r["csrf"]) for r in routes] == [
    ("GET","/register","safe_method"), ("POST","/register","required"),
    ("GET","/verify-email","safe_method"), ("POST","/verify-email","required")]
assert all(route["access"] == {"kind":"protected","policy":"accounts.anonymous"} for route in routes)

with server() as (port, process), server() as (replica, _), native.chrome(chrome) as browser:
    base = f"http://127.0.0.1:{port}"
    assert wire.request(port, "GET", "/register")[0] == 403
    browser.navigate(base+"/login")
    anon = cookies(browser)
    browser.navigate(base+"/register")
    request = {"_token":anon["csrf"], "email":existing}
    with charged("request"):
        prior = wire.request(port, "POST", "/register", pair=anon, form=request)
    assert prior[0] == 200 and dispatch(process) == b"EMPTY\n"
    prior_request_quota = quota("request")
    assert wire.request(port, "POST", "/register", pair=anon, form=request, origin=False)[0] == 403
    assert wire.request(port, "POST", "/register", pair=anon, form=dict(request,_token="A"*43))[0] == 403
    assert wire.request(port, "POST", "/register", pair=anon, form=dict(request,password=password))[0] == 422
    assert quota("request") == prior_request_quota
    with charged("request"):
        hops, body = browser.submit({"email":candidate})
    assert statuses(hops) == [200] and body == prior[2]
    assert prior[1].get("Cache-Control") == "no-store" and candidate.encode() not in body and existing.encode() not in body
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_accounts") == "1"
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_verified_emails") == "0"
    old_code = code(process)
    browser.navigate(base+"/register")
    with charged("request"):
        hops, body = browser.submit({"email":candidate})
    assert statuses(hops) == [200] and body == prior[2]
    token = code(process)
    assert token != old_code and token.encode() not in body
    assert token.encode() not in repr(routes).encode()
    last_request_quota = quota("request")
    assert wire.request(port, "GET", "/verify-email?code="+"A"*43, pair=anon)[0] == 400
    assert quota("verify").attempts == 0
    old = {"_token":anon["csrf"], "code":old_code, "password":password, "confirm":password}
    with charged("verify"):
        invalid = wire.request(port, "POST", "/verify-email", pair=anon, form=old)
    assert invalid[0] == 200 and b"invalid" in invalid[2] and old_code.encode() not in invalid[2]
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_accounts") == "1"
    with charged("verify"):
        mismatch = wire.request(port, "POST", "/verify-email", pair=anon,
                                form=dict(old, code=token, confirm="different password"))
    assert mismatch[0] == 200 and mismatch[2] == invalid[2]
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_registration_pending") == "1"
    old_quota = quota("verify")
    wait_for_quota_expiration(old_quota.expires)
    browser.navigate(base+"/verify-email")
    assert quota("verify") == old_quota
    with charged("verify"):
        hops, body = browser.submit({"code":token,"password":password,"confirm":password})
    new_quota = quota("verify")
    assert new_quota.expires > old_quota.expires and new_quota.attempts == 1
    assert statuses(hops) == [200] and b"Email verified" in body
    assert token.encode() not in body and password.encode() not in body
    with charged("verify"):
        reused = wire.request(port, "POST", "/verify-email", pair=anon, form=dict(old,code=token))
    assert reused[0] == 200 and reused[2] == invalid[2]
    last_verify_quota = quota("verify")
    assert dispatch(process) == b"EMPTY\n"
    browser.navigate(base+"/login")
    assert statuses(browser.submit({"email":candidate,"password":password})[0]) == [303,200]
    assert wire.request(replica, "GET", "/account", pair=cookies(browser))[0] == 200
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_accounts") == "2"
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_verified_emails WHERE email_key='new.+tag@example.test'") == "1"
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_registration_pending") == "0"
    assert quota("request") == last_request_quota
    assert quota("verify") == last_verify_quota
    print(f"Registration verification crossed database quota windows "
          f"{old_quota.floor // old_quota.width} to {new_quota.floor // new_quota.width}. "
          "Each request and verification was charged exactly once.")
print("Native registration verified gated enrollment, identical anonymous responses, resend supersession and cross-listener sign-in.")
