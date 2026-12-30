"""Native recovery through the real account listener and owned PostgreSQL."""
import base64
from contextlib import contextmanager
from email import policy
from email.parser import BytesParser
import json
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

catalog.require_owned_environment()
store, executable, setup = [Path(path).resolve() for path in sys.argv[1:4]]
grants = Path(sys.argv[4]).read_text()
binary = native.browser_binary(sys.argv[5])
assert binary, "native recovery requires Chrome"
subprocess.run([store, "migrate"], capture_output=True, timeout=20, check=True)
catalog.install_accounts()
catalog.psql("ADMIN", "CREATE ROLE framework_account_recovery LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_account_recovery")
catalog.psql("MIGRATION", grants)
env = dict(os.environ, FRAMEWORK_TEST_RECOVERY_URI="postgresql:///?" + urlencode(dict(
    host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_account_recovery")))
email = "owner.+tag@example.test"
original, replacement = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
catalog.SETUP = setup
assert catalog.setup(email, original.encode())[0] == 0

def read(process):
    assert select.select([process.stdout], [], [], 10)[0], "owned recovery fixture response deadline"
    return process.stdout.readline()

@contextmanager
def server():
    with subprocess.Popen([executable, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=env) as process:
        try:
            line = read(process)
            assert line.startswith(b"LISTENING 127.0.0.1:"), "recovery listener not ready"
            yield int(line.split(b":")[-1]), process
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=6)

def dispatch(process):
    process.stdin.write(b"dispatch\n")
    process.stdin.flush()
    return read(process)

def cookies(browser):
    return {cookie["name"].removeprefix("fw-dev-"): cookie["value"] for cookie in browser.cookies()}

def statuses(hops):
    return [hop[2]["status"] for hop in hops]

manifest = json.loads(subprocess.check_output([executable, "routes"], env=env, timeout=12))
recovery = [route for route in manifest["data"]["routes"] if route["name"].startswith("accounts.recovery.")]
assert [(row["method"], row["path"], row["csrf"]) for row in recovery] == [
    ("GET", "/forgot-password", "safe_method"), ("POST", "/forgot-password", "required"),
    ("GET", "/reset-password", "safe_method"), ("POST", "/reset-password", "required")]
assert all(route["access"] == {"kind": "protected", "policy": "accounts.anonymous"} for route in recovery)
with server() as (port, process), server() as (replica, _):
    base = f"http://127.0.0.1:{port}"
    assert wire.request(port, "GET", "/forgot-password")[0] == 403
    with native.chrome(binary) as signed_in, native.chrome(binary) as reset:
        signed_in.navigate(base+"/login")
        assert statuses(signed_in.submit({"email": email, "password": original})[0]) == [303, 200]
        previous = cookies(signed_in)
        assert wire.request(replica, "GET", "/account", pair=previous)[0] == 200
        reset.navigate(base+"/login")
        anonymous = cookies(reset)
        reset.navigate(base+"/forgot-password")
        login_charges = catalog.psql("MIGRATION", "SELECT sum(attempts) FROM fw_login_buckets")
        unknown = {"email": "absent@example.test", "_token": anonymous["csrf"]}
        first = wire.request(port, "POST", "/forgot-password", pair=anonymous, form=unknown)
        assert first[0] == 200 and dispatch(process) == b"EMPTY\n"
        assert wire.request(port, "POST", "/forgot-password", pair=anonymous, form=unknown, origin=False)[0] == 403
        assert wire.request(port, "POST", "/forgot-password", pair=anonymous, form=dict(unknown, _token="A"*43))[0] == 403
        hops, body = reset.submit({"email": email})
        assert statuses(hops) == [200] and body == first[2], "reset request response can distinguish account existence"
        assert first[1].get("Cache-Control") == "no-store" and email.encode() not in body
        assert catalog.psql("MIGRATION", "SELECT sum(attempts) FROM fw_login_buckets") == login_charges
        assert catalog.psql("MIGRATION", "SELECT sum(attempts) FROM fw_recovery_request_buckets WHERE key LIKE 'q1/g%'") == "2"
        capture = dispatch(process)
        assert capture.startswith(b"CAPTURE "), "reset mail not captured"
        message = BytesParser(policy=policy.default).parsebytes(base64.b64decode(capture.split()[1], validate=True))
        assert message["To"] == email and message["Subject"] == "Local password reset"
        token = message.get_body().get_content().splitlines()[2]
        assert len(token) == 43 and token.encode() not in body
        assert "/reset-password?code" not in message.get_body().get_content()
        assert wire.request(port, "GET", "/reset-password?code=" + "A"*43, pair=anonymous)[0] == 400
        reset.navigate(base+"/reset-password")
        hops, body = reset.submit({"code":token, "password":replacement, "confirm":replacement})
        assert statuses(hops) == [200] and b"Password updated" in body
        assert token.encode() not in body and replacement.encode() not in body
        assert wire.request(port, "GET", "/account", pair=previous)[0] == 403
        assert wire.request(replica, "GET", "/account", pair=previous)[0] == 403
        assert dispatch(process) == b"EMPTY\n"
        repeated = wire.request(port, "POST", "/reset-password", pair=anonymous,
            form={"_token":anonymous["csrf"], "code":token, "password":original, "confirm":original})
        assert repeated[0] == 200 and b"invalid" in repeated[2] and token.encode() not in repeated[2]
        assert wire.request(port, "POST", "/login", pair=anonymous,
            form={"email":email, "password":original, "_token":anonymous["csrf"]})[0] == 403
        reset.navigate(base+"/login")
        assert statuses(reset.submit({"email":email, "password":replacement})[0]) == [303, 200]
assert catalog.psql("MIGRATION", "SELECT generation,credential_revision FROM fw_accounts") == "2|2"
assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_recovery_tokens") == "0"
print("Native private recovery preserved non-enumeration, one-use delivery and cross-listener session revocation.")
