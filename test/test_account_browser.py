"""Native Chrome forms and host-only cookies against two owned account listeners."""
import argparse
from contextlib import ExitStack, contextmanager
from email.message import Message
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qsl, urlsplit
from urllib.request import ProxyHandler, build_opener

import test_account_catalog as catalog
import test_account_startup
import test_account_wire as wire

TIMEOUT = 9
COOKIE_NAMES = {"fw-dev-session", "fw-dev-csrf"}
MAC_CHROME = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")


def require(condition, label):
    if not condition:
        raise AssertionError(label)


def browser_binary(chosen):
    if not chosen:
        chosen = str(MAC_CHROME) if MAC_CHROME.is_file() else (
            shutil.which("google-chrome") or shutil.which("chromium") or "")
    if not chosen or not Path(chosen).is_file() or not os.access(chosen, os.X_OK):
        return None
    return str(Path(chosen).resolve())


class Browser:
    """Keep CDP traffic in memory. Failures report a fixed operation label."""

    def __init__(self, ws):
        self.ws = ws
        self.sequence = 0
        self.events = []

    def receive(self):
        try:
            message = json.loads(self.ws.recv())
        except Exception:
            raise AssertionError("Chrome devtools did not supply an observation") from None
        if "method" in message:
            self.events.append((message["method"], message["params"]))
        return message

    def command(self, method, **params):
        self.sequence += 1
        self.ws.send(json.dumps({"id": self.sequence, "method": method, "params": params}))
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            msg = self.receive()
            if msg.get("id") == self.sequence:
                require("error" not in msg, "Chrome devtools failed: " + method)
                return msg["result"]
        raise AssertionError("Chrome command deadline: " + method)

    def script(self, expression, *, await_promise=False):
        result = self.command("Runtime.evaluate", expression=expression, returnByValue=True,
                              awaitPromise=await_promise)
        require("exceptionDetails" not in result, "native form DOM operation failed")
        return result["result"].get("value")

    def events_since(self, start, name):
        return [event for method, event in self.events[start:] if method == name]

    def document(self, action, *, follow=None):
        # One navigation at a time. Redirect hops keep the same request ID.
        start = len(self.events)
        action()
        deadline = time.monotonic() + TIMEOUT
        handled = set()
        while time.monotonic() < deadline:
            for paused in self.events_since(start, "Fetch.requestPaused"):
                request_id = paused["requestId"]
                if request_id not in handled:
                    require(follow is not None, "unexpected native request pause")
                    overrides = follow(paused["request"], len(handled)) or {}
                    self.command("Fetch.continueRequest", requestId=request_id, **overrides)
                    handled.add(request_id)
            requests = [event for event in self.events_since(start, "Network.requestWillBeSent")
                        if event.get("type") == "Document" and event.get("frameId") == self.frame]
            if requests:
                found = {event["requestId"] for event in requests}
                require(len(found) == 1, "unexpected concurrent native navigation")
                request_id = requests[0]["requestId"]

                def matching(name):
                    return [event for event in self.events_since(start, "Network." + name)
                            if event["requestId"] == request_id]

                header_requests = matching("requestWillBeSentExtraInfo")
                header_responses = matching("responseReceivedExtraInfo")
                if failed := matching("loadingFailed"):
                    code = failed[0]["errorText"]
                    if re.fullmatch(r"net::ERR_[A-Z0-9_]+", code):
                        raise AssertionError("native document request failed: " + code)
                    raise AssertionError("native document request failed")
                responses = matching("responseReceived")
                if (matching("loadingFinished") and responses and
                        len(header_requests) == len(header_responses) == len(requests)):
                    raw = self.command("Network.getResponseBody", requestId=request_id)
                    require(not raw["base64Encoded"], "unexpected native document encoding")
                    hops = []
                    for index, request in enumerate(requests):
                        extra = header_requests[index]
                        meta = header_responses[index]
                        response = (requests[index + 1]["redirectResponse"]
                                    if index + 1 < len(requests) else responses[0]["response"])
                        head = meta.get("headersText")
                        require(bool(head), "missing actual HTTP response fields")
                        require(response["status"] == meta["statusCode"], "native status disagrees")
                        hops.append((request["request"], extra["headers"], response, head))
                    return hops, raw["body"].encode()
            self.receive()
        raise AssertionError("native document observation deadline")

    def navigate(self, url):
        return self.document(lambda: self.command("Page.navigate", url=url))

    def submit(self, fields=None, *, follow=None):
        # Fill controls only. requestSubmit invokes Chrome's native form algorithm.
        data = json.dumps(fields or {})
        return self.document(lambda: self.script(
            f"""(() => {{
              const form = document.forms[0];
              for (const [name, value] of Object.entries({data})) form.elements.namedItem(name).value = value;
              setTimeout(() => form.requestSubmit(), 0);
            }})()"""), follow=follow)

    def cookies(self):
        return self.command("Network.getAllCookies")["cookies"]


@contextmanager
def chrome_directory(owner):
    root = tempfile.mkdtemp(prefix="fw-account-chrome-", dir=owner)
    try:
        yield root
    finally:
        # A late helper can race rmtree or recreate the profile just after
        # it succeeds. Recheck only this private root before unwinding.
        for attempt in range(6):
            try:
                shutil.rmtree(root)
                time.sleep(0.05)
                try:
                    os.lstat(root)
                except FileNotFoundError:
                    break
                raise OSError(errno.ENOTEMPTY, "Chrome recreated its fixture directory", root)
            except OSError as error:
                if error.errno != errno.ENOTEMPTY or attempt == 5:
                    raise
                time.sleep(0.02 * 2**attempt)


@contextmanager
def chrome(binary):
    import websocket

    owner = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"])
    require(owner == Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent and os.getpgrp() == os.getpid(),
            "Chrome requires the owned fixture process group")
    with chrome_directory(owner) as root:
        profile = Path(root) / "profile"
        profile.mkdir(mode=0o700)
        require(not any(profile.iterdir()), "Chrome profile must start empty")
        arguments = [binary, "--headless", "--no-first-run", "--no-default-browser-check",
                     "--disable-background-networking", "--disable-component-update", "--disable-sync",
                     "--no-proxy-server", "--remote-debugging-port=0", "--remote-debugging-address=127.0.0.1",
                     "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1",
                     f"--user-data-dir={profile}", "about:blank"]
        process = subprocess.Popen(arguments, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ws = None
        try:
            port_file = profile / "DevToolsActivePort"
            deadline = time.monotonic() + TIMEOUT
            port = None
            while process.poll() is None and time.monotonic() < deadline:
                try:
                    line, ended, _ = port_file.read_text().partition("\n")
                except FileNotFoundError:
                    pass
                else:
                    if ended and line.isascii() and line.isdigit() and 1 <= int(line) <= 65535:
                        port = int(line)
                        break
                time.sleep(0.01)
            require(port is not None, "disposable Chrome did not publish a debugger port")
            opener = build_opener(ProxyHandler({}))
            with opener.open(f"http://127.0.0.1:{port}/json/list", timeout=TIMEOUT) as response:
                pages = [item for item in json.load(response) if item["type"] == "page"]
            require(len(pages) == 1 and pages[0]["url"] == "about:blank", "unexpected disposable browser tab")
            debugger = urlsplit(pages[0]["webSocketDebuggerUrl"])
            require(debugger.scheme == "ws" and debugger.hostname == "127.0.0.1" and
                    debugger.port == port, "Chrome debugger must be owned loopback")
            ws = websocket.create_connection(debugger.geturl(), timeout=TIMEOUT, suppress_origin=True,
                                             http_no_proxy=["127.0.0.1"])
            browser = Browser(ws)
            product = browser.command("Browser.getVersion")["product"]
            print(f"native browser={product} binary={binary} websocket-client={websocket.__version__} "
                  f"profile={profile} fresh=yes", flush=True)
            browser.command("Page.enable")
            browser.command("Network.enable", maxPostDataSize=4096)
            browser.frame = browser.command("Page.getFrameTree")["frameTree"]["frame"]["id"]
            yield browser
        finally:
            try:
                if ws is not None:
                    ws.close(timeout=1)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
    require(not profile.exists(), "Chrome profile remains after stop")
    print("native browser child reaped and disposable profile removed", flush=True)


@contextmanager
def capture_host(target):
    """Own the different host header/redirect endpoints; retain only in-memory input."""
    visits = []

    class Capture(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def reply(self, status, body=b"", **headers):
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.send_header("Cache-Control", "no-store")
            for name, value in headers.items():
                self.send_header(name.replace("_", "-"), value)
            self.end_headers()
            self.wfile.write(body)

        def record(self):
            visits.append((self.command, self.path, self.headers))

        def do_GET(self):
            if self.path == "/cookie":
                self.record()
                self.reply(200, b"capture", Content_Type="text/plain", Referrer_Policy="no-referrer")
            elif self.path in ("/suppressed", "/redirect", "/blocked"):
                action = "/forward" if self.path == "/redirect" else target + "/login"
                # The test uses an otherwise ordinary native form and a synthetic field.
                body = (f'<form method="post" action="{action}"><input name="_token">'
                        '<button type="submit">Submit</button></form>').encode()
                self.reply(200, body, Content_Type="text/html",
                           Referrer_Policy="no-referrer" if self.path == "/suppressed" else "same-origin",
                           Content_Security_Policy=("form-action 'self'" if self.path == "/blocked"
                                                    else f"form-action 'self' {target}"))
            else:
                self.reply(404)

        def do_POST(self):
            if self.path != "/forward":
                self.reply(404)
                return
            require(int(self.headers["Content-Length"]) <= 256, "owned redirect form too large")
            self.rfile.read(int(self.headers["Content-Length"]))
            self.record()
            self.reply(307, Location=target + "/login")

    with ThreadingHTTPServer(("127.0.0.1", 0), Capture) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            yield server.server_port, visits
        finally:
            server.shutdown()
            worker.join(timeout=5)
            require(not worker.is_alive(), "owned host capture thread remains")


def header_value(headers, name):
    match = [value for field, value in headers.items() if field.lower() == name.lower()]
    require(len(match) <= 1, "ambiguous native header " + name)
    return match[0] if match else None


def cookies_equal(value, pair):
    expected = {"fw-dev-" + name: token for name, token in pair.items()}
    return value is not None and dict(field.split("=", 1) for field in value.split("; ")) == expected


def check_hop(hop, method, url, status, *, origin=None, referer=None, pair=None):
    req, sent, response, head = hop
    require((req["method"], req["url"], response["url"], response["status"]) ==
            (method, url, url, status), "unexpected native method/target/status")
    require(header_value(sent, "Host") == urlsplit(url).netloc, "wrong native Host")
    require(header_value(sent, "Origin") == origin, "wrong native Origin")
    require(header_value(sent, "Referer") == referer, "wrong native Referer")
    cookie = header_value(sent, "Cookie")
    require(cookie is None if pair is None else cookies_equal(cookie, pair), "wrong native request cookie scope")
    headers = Message()
    status_line, *lines = head.split("\r\n")
    require(status_line.startswith(f"HTTP/1.1 {status} "), "wrong native HTTP response status line")
    for line in lines:
        if line:
            name, value = line.split(":", 1)
            headers[name] = value.strip()
    return headers


def cookie_redirect(headers, location, clear=False):
    require(headers.get_all("Content-Length") == ["0"], "unexpected redirect body length")
    return wire.pair_redirect((303, headers, b""), location, clear=clear)


def redact(head, body, private, *, paired=None):
    raw = head.encode() + body
    require(not any(value.encode() in raw for value in private), "sensitive material outside native release")
    if paired:
        require(all(raw.count(value.encode()) == 1 for value in paired.values()),
                "native issue cookie value escaped its single field")


def panel(browser, result, origin, path, action, pair, forbidden, *, referer=None):
    hop, body = result
    headers = check_hop(hop, "GET", origin + path, 200, referer=referer, pair=pair)
    clean = wire.clean((200, headers, body), 200)
    require(headers.get_all("Cache-Control") == ["no-store"], "missing native form no-store")
    fields = ["_token", "email", "password"] if action == "/login" else ["_token"]
    expected = {"action": action, "method": "post", "forms": 1, "owner": True, "type": "hidden",
                "tokens": 1, "value": pair["csrf"], "names": fields}
    actual = browser.script("""(() => {
      const form = document.forms[0], tokens = document.querySelectorAll('[name="_token"]');
      return {action: form.getAttribute('action'), method: form.method, forms: document.forms.length,
              owner: tokens[0].form === form, type: tokens[0].type, tokens: tokens.length,
              value: tokens[0].value, names: [...form.elements].map(e => e.name).filter(Boolean)};
    })()""")
    require(actual == expected, "incorrect native form DOM or token placement")
    raw = hop[3].encode() + clean
    require(raw.count(pair["csrf"].encode()) == 1 and
            not any(value.encode() in raw for value in forbidden), "native form response redaction")


def browser_pair(browser, pair):
    values = browser.cookies()
    require({item["name"] for item in values} == COOKIE_NAMES and len(values) == 2,
            "browser did not retain exactly the two account cookies")
    for item in values:
        require(item["value"] == pair[item["name"][7:]] and item["domain"] == "127.0.0.1"
                and item["path"] == "/" and item["httpOnly"] and not item["secure"]
                and item["sameSite"] == "Lax" and item["session"], "wrong browser cookie attributes")


def native_cases(browser, a, b, port, visits, restart, email, password):
    first, body = browser.navigate(a + "/login")
    require(len(first) == 2, "initial GET did not redirect to clean form")
    new = cookie_redirect(check_hop(first[0], "GET", a + "/login", 303), "/login")
    browser_pair(browser, new)
    old_digests = wire.stored(new, False)
    require(wire.occupancy() == "1|1", "native initial issue occupancy")
    before = wire.authorization_state()
    verifier = catalog.psql("ADMIN", "SELECT verifier FROM fw_accounts")
    private = (email, password, verifier, new["session"], *old_digests)
    redact(first[0][3], b"", (email, password, verifier, *old_digests), paired=new)
    panel(browser, (first[1], body), a, "/login", "/login", new, private)

    capture = f"http://127.0.0.1:{port}"
    for host, expected in (("127.0.0.1", new), ("localhost", None)):
        browser.navigate(f"http://{host}:{port}/cookie")
        method, path, headers = visits[-1]
        require((method, path, headers.get_all("Host")) == ("GET", "/cookie", [f"{host}:{port}"]),
                "owned capture listener did not receive the expected host")
        require(cookies_equal(headers.get("Cookie"), expected) if expected else headers.get("Cookie") is None,
                "owned capture listener received wrong host-scoped credentials")

    browser.navigate(capture + "/suppressed")
    denied, body = browser.submit({"_token": new["csrf"]})
    require(len(denied) == 1, "privacy-suppressed form followed a redirect")
    headers = check_hop(denied[0], "POST", b + "/login", 403, origin="null", pair=new)
    require(wire.clean((403, headers, body), 403) == b"Forbidden", "privacy-suppressed denial")
    require(headers.get_all("Referrer-Policy") == ["no-referrer"], "privacy-suppressed response policy")
    redact(denied[0][3], body, (*private, new["csrf"]))
    require(wire.authorization_state() == before, "privacy-suppressed form changed authorization")
    print("native privacy-suppressed form transmitted: Origin=null Referer=absent, server 403 Forbidden", flush=True)

    browser.navigate(capture + "/redirect")
    redirected, body = browser.submit({"_token": new["csrf"]})
    require(len(redirected) == 2, "cross-origin redirect missing its native POST hop")
    headers = check_hop(redirected[0], "POST", capture + "/forward", 307, origin=capture,
                        referer=capture + "/redirect", pair=new)
    require(headers.get_all("Location") == [b + "/login"], "uncorrelated redirect target")
    method, path, incoming = visits[-1]
    require((method, path, incoming.get_all("Origin"), incoming.get_all("Referer")) ==
            ("POST", "/forward", [capture], [capture + "/redirect"]), "owned redirect listener ingress mismatch")
    headers = check_hop(redirected[1], "POST", b + "/login", 403, origin="null", pair=new)
    require(wire.clean((403, headers, body), 403) == b"Forbidden", "cross-origin redirected form denial")
    require(headers.get_all("Referrer-Policy") == ["no-referrer"], "cross-origin response policy")
    redact(redirected[1][3], body, (*private, new["csrf"]))
    require(wire.authorization_state() == before, "cross-origin redirected form changed authorization")
    print("native 307 redirect preserved POST: target Origin=null Referer=absent, server 403 Forbidden", flush=True)
    print("matched IP host different port sent both cookies, distinct localhost capture received neither", flush=True)

    browser.navigate(capture + "/blocked")
    start = len(browser.events)
    violation = browser.script("""new Promise(resolve => {
       document.addEventListener('securitypolicyviolation', event => resolve(event.effectiveDirective), {once: true});
       document.forms[0].requestSubmit();
    })""", await_promise=True)
    require(violation == "form-action", "owned CSP did not block the native form")
    require(not any(event["request"]["method"] == "POST" for event in
                    browser.events_since(start, "Network.requestWillBeSent")), "CSP-blocked form reached network")
    require(wire.authorization_state() == before, "CSP-blocked form changed authorization")
    print("separate form-action CSP violation blocked native POST before transmission", flush=True)

    form, body = browser.navigate(a + "/login")
    require(len(form) == 1, "existing anonymous pair did not redisplay a clean form")
    panel(browser, (form[0], body), a, "/login", "/login", new, private)
    require(wire.stored(new, False) == old_digests and wire.revision() == "1" and
            wire.occupancy() == "1|1" and wire.login_attempts() == "0",
            "anonymous redisplay changed row, occupancy or login admission")

    logged_in, body = browser.submit({"email": email, "password": password})
    require(len(logged_in) == 2, "native login did not reach account via 303")
    headers = check_hop(logged_in[0], "POST", a + "/login", 303, origin=a, referer=a + "/login", pair=new)
    posted = dict(parse_qsl(logged_in[0][0].get("postData", ""), keep_blank_values=True))
    require(posted == {"_token": new["csrf"], "email": email, "password": password}, "wrong native login fields")
    active = cookie_redirect(headers, "/account")
    require(all(active[key] != new[key] for key in new), "native login failed to rotate both credentials")
    browser_pair(browser, active)
    active_digests = wire.stored(active, True)
    redact(logged_in[0][3], b"", (*private, new["csrf"], *active_digests), paired=active)
    require(wire.occupancy() == "1|1" and wire.login_attempts() == "3", "native login counter transition")
    private = (*private, new["csrf"], active["session"], *active_digests)
    panel(browser, (logged_in[1], body), a, "/account", "/logout", active, private)
    require(wire.revision() == "2", "rotation followed by account read must touch once")
    home, body = browser.navigate(b + "/account")
    require(len(home) == 1, "replica B protected read unexpectedly redirected")
    panel(browser, (home[0], body), b, "/account", "/logout", active, private)
    require(wire.revision() == "3", "replica B did not touch persisted authenticated row")

    # Restart a separate CLI process and use only browser cookies and the same owned database.
    restart()
    home, body = browser.navigate(b + "/account")
    require(len(home) == 1, "restart protected read unexpectedly redirected")
    panel(browser, (home[0], body), b, "/account", "/logout", active, private)
    require(wire.revision() == "4", "restarted replica did not touch persisted authenticated row")
    print(f"native A POST Origin={a} Referer={a}/login, 303 /account; B GET={b} 200 before/after process restart",
          flush=True)

    home, body = browser.navigate(a + "/account")
    panel(browser, (home[0], body), a, "/account", "/logout", active, private)
    require(wire.revision() == "5", "return to A did not touch exact row")
    observed_follow = []

    def inspect_follow(request, index):
        require(request["url"] == a + "/login" and request["method"] == "GET",
                "unexpected native follow-up pause")
        state = wire.occupancy()
        if index == 0:
            require(state == "0|0" and browser.cookies() == [],
                    "confirmed logout did not delete the prior row and clear browser cookies before the next GET")
        else:
            require(index == 1 and state == "1|1", "following anonymous issue was not persisted")
        observed_follow.append(state)

    # Hold only Chrome's clean GET briefly before the browser sends it, so
    # independent SQL can see the zero-row state between the two 303 replies.
    browser.command("Fetch.enable", patterns=[{"urlPattern": a + "/login", "requestStage": "Request"}])
    try:
        logged_out, body = browser.submit(follow=inspect_follow)
    finally:
        browser.command("Fetch.disable")
    require(observed_follow == ["0|0", "1|1"], "missing both native logout follow-up barriers")
    require(len(logged_out) == 3, "native logout did not issue a fresh anonymous redirect")
    headers = check_hop(logged_out[0], "POST", a + "/logout", 303, origin=a,
                        referer=a + "/account", pair=active)
    posted = parse_qsl(logged_out[0][0].get("postData", ""), keep_blank_values=True)
    require(posted == [("_token", active["csrf"])], "wrong native logout fields")
    cookie_redirect(headers, "/login", clear=True)
    redact(logged_out[0][3], b"", (*private, active["csrf"]))
    fresh = cookie_redirect(check_hop(logged_out[1], "GET", a + "/login", 303), "/login")
    require(all(fresh[key] not in (active[key], new[key]) for key in fresh), "logout follow-up reused credentials")
    fresh_digests = wire.stored(fresh, False)
    panel(browser, (logged_out[2], body), a, "/login", "/login", fresh,
          (*private, active["csrf"], fresh["session"], *fresh_digests))
    browser_pair(browser, fresh)
    redact(logged_out[1][3], b"", (*private, active["csrf"], *fresh_digests), paired=fresh)
    require(wire.occupancy() == "1|1" and wire.login_attempts() == "3", "native logout and fresh issue counters")
    before = wire.authorization_state()
    old = wire.request(int(urlsplit(b).port), "GET", "/account", pair=active)
    require(wire.clean(old, 403) == b"Forbidden", "revoked old replica credentials were accepted")
    require(wire.authorization_state() == before, "revoked old credentials changed authorization")
    print(f"native A logout Origin={a} Referer={a}/account, clear 303 /login; "
          "cookie-free 303 then clean 200; old B pair wire denial 403", flush=True)
    print("native DB retained/physical 0/0 -> anonymous 1/1 -> authenticated 1/1 -> logout 0/0 -> fresh anonymous 1/1; "
          "prior rows absent, authenticated revisions 2,3,4,5; login dimension charges=3; no negative changes", flush=True)


def qualify(binary, executable, env_a, env_b, email, password, label, startup_events=(None, None), flags=()):
    require(wire.occupancy() == "0|0", "owned browser cluster started with retained sessions")
    print(f"native phase={label} executable={Path(executable).name}", flush=True)
    events_a, events_b = startup_events
    with wire.server("--accounts", "--port=0", *flags, env=env_a, exe=executable, startup_events=events_a) as ap:
        with ExitStack() as replica:
            bp = replica.enter_context(wire.server("--accounts", "--port=0", *flags, env=env_b, exe=executable,
                                                  startup_events=events_b))
            require(ap != bp, "independent native listeners must have distinct bound ports")
            a, b = f"http://127.0.0.1:{ap}", f"http://127.0.0.1:{bp}"

            def restart():
                replica.close()
                again = replica.enter_context(wire.server("--accounts", "--port", str(bp), *flags, env=env_b,
                                                          exe=executable, startup_events=events_b))
                require(again == bp, "replica B did not restart on the same address")

            with capture_host(b) as (port, visits), chrome(binary) as browser:
                print(f"native owned listeners: A={ap} B={bp} host-capture={port}", flush=True)
                native_cases(browser, a, b, port, visits, restart, email, password)
    for port in (ap, bp, port):
        with socket.socket() as probe:
            require(probe.connect_ex(("127.0.0.1", port)) != 0, "owned native listener remains after stop")
    print("owned A/B and host capture endpoints closed", flush=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("setup", type=Path)
    parser.add_argument("observed", type=Path)
    parser.add_argument("--chrome", default="")
    parser.add_argument("--if-installed", action="store_true")
    args = parser.parse_args(argv)
    binary = browser_binary(args.chrome)
    if args.chrome and binary is None:
        raise SystemExit("Selected Chrome executable is unavailable")
    if binary is None or importlib.util.find_spec("websocket") is None:
        message = "Native account gate needs Chrome/Chromium and Python websocket-client"
        if args.if_installed:
            print(message + "; runtest browser check omitted (run @test/account_browser explicitly)", flush=True)
            return
        raise SystemExit(message)
    cli, setup, observed = (str(path.resolve()) for path in (args.cli, args.setup, args.observed))
    test_account_startup.source_fidelity()
    env, email, password = wire.owned_setup(cli, setup, "browser@example.test")
    print("native DB socket=" + os.environ["FRAMEWORK_TEST_SOCKET"], flush=True)
    qualify(binary, cli, env, env, email, password, "unmodified CLI")
    for flags in ((), ("--http-domains=2",)):
        catalog.psql("ADMIN", """
            TRUNCATE fw_sessions, fw_login_buckets, fw_form_buckets;
            UPDATE fw_session_gate SET physical=0;
            UPDATE fw_login_gate SET physical=0;
            UPDATE fw_form_gate SET physical=0;
        """)
        with tempfile.TemporaryDirectory(prefix="fw-native-ingress-") as root:
            events_a, events_b = (Path(root) / name for name in ("a", "b"))
            for path in (events_a, events_b):
                path.touch(mode=0o600)
            observer = dict(env, FRAMEWORK_TEST_NATIVE_INGRESS="1")
            if flags:
                observer["FRAMEWORK_TEST_TURNS"] = "cycle"
            qualify(binary, observed, dict(observer, FRAMEWORK_TEST_START_EVENTS=str(events_a)),
                    dict(observer, FRAMEWORK_TEST_START_EVENTS=str(events_b)), email, password,
                    "two-domain ingress" if flags else "same-source ingress", startup_events=(events_a, events_b), flags=flags)
            actual = [[line for line in path.read_text().splitlines() if line.startswith("native.")]
                      for path in (events_a, events_b)]
            require(actual == [["native.POST.login.own", "native.POST.logout.own"],
                               ["native.POST.login.null", "native.POST.login.null"]],
                    "server-side received Origin/route observations did not match the browser cases")
            print("same-source parsed ingress: A login own=1, logout own=1; B login null=2; "
                  "CSP-blocked POST absent; original ingress delegated once per request", flush=True)
            if flags:
                for path in (events_a, events_b):
                    lines = path.read_text().splitlines()
                    require("accepted.0" in lines and "accepted.1" in lines,
                            "both selected native browser acceptors must handle a real connection")


def unwind_on_termination(_signum, _frame):
    raise SystemExit(128 + signal.SIGTERM)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, unwind_on_termination)
    main()
