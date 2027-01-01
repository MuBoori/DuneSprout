"""The independently installed client runs through Chrome and live owner guards."""
from contextlib import closing, contextmanager
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from threading import Thread
import time
from urllib.parse import urlencode
import websocket


@contextmanager
def second_origin():
    attempts = []

    class Probe(BaseHTTPRequestHandler):
        def do_GET(self):
            attempts.append(self.path)
            self.send_response(200)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Probe) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", attempts
        finally:
            server.shutdown()
            thread.join(timeout=5)


@contextmanager
def same_profile_tab(browser):
    target = browser.command("Target.createTarget", url="about:blank", background=True)["targetId"]
    address, port = browser.ws.sock.getpeername()[:2]
    assert address == "127.0.0.1" and target.isalnum()
    ws = websocket.create_connection(f"ws://127.0.0.1:{port}/devtools/page/{target}",
                                     timeout=8, suppress_origin=True, http_no_proxy=["127.0.0.1"])
    try:
        tab = type(browser)(ws)
        tab.command("Page.enable")
        tab.command("Network.enable", maxPostDataSize=4096)
        tab.frame = tab.command("Page.getFrameTree")["frameTree"]["frame"]["id"]
        yield tab
    finally:
        ws.close(timeout=1)
        browser.command("Target.closeTarget", targetId=target)


def await_status(browser, expected):
    result = browser.script(f"""new Promise(resolve => {{
      const expected = {json.dumps(expected)};
      const check = () => document.querySelector('[role="status"]')?.textContent === expected;
      if (check()) return resolve(true);
      const observer = new MutationObserver(() => {{
        if (check()) {{ observer.disconnect(); clearTimeout(timer); resolve(true); }}
      }});
      observer.observe(document.querySelector('main') ?? document.body, {{childList: true, subtree: true}});
      const timer = setTimeout(() => {{ observer.disconnect(); resolve(false); }}, 6000);
    }})""", await_promise=True)
    assert result is True, (expected, browser.script("document.querySelector('[role=status]')?.textContent"))


def values(browser):
    return browser.script("[...document.querySelectorAll('article textarea')].map(field => field.value)")


def submit(browser, selector, text, result):
    browser.script(f"""(() => {{
      const form = document.querySelector({json.dumps(selector)});
      form.elements.body.value = {json.dumps(text)};
      form.requestSubmit();
    }})()""")
    await_status(browser, result)


def qualify_frontend(first, second, origin, port, wire, cookie_pair, catalog, second_login):
    page = origin + "/notes-app"
    data_path = "/account/notes/data"
    assert wire.request(port, "GET", data_path)[0] == 403
    code, shell_headers, shell = wire.request(port, "GET", "/notes-app")
    assert code == 200 and b"<main>" in shell
    assert "connect-src 'self'" in shell_headers["Content-Security-Policy"]
    assert "worker-src 'none'" in shell_headers["Content-Security-Policy"]
    assert "unsafe-inline" not in shell_headers["Content-Security-Policy"]
    css = wire.request(port, "GET", "/build/static/notes.css")
    js = wire.request(port, "GET", "/build/static/notes.js")
    assert css[0] == js[0] == 200
    assert css[1]["Content-Type"].startswith("text/css") and js[1]["Content-Type"].startswith("text/javascript")
    signed_first, signed_second = cookie_pair(first), cookie_pair(second)
    assert all(item["httpOnly"] for item in first.cookies() if item["name"].startswith("fw-dev-"))
    assert not any("connect-src" in value for value in
                   wire.request(port, "GET", "/account/notes", pair=signed_first)[1].get_all("Content-Security-Policy"))

    for browser, marker in ((first, "first opaque note"), (second, "second opaque note")):
        hops, _ = browser.navigate(page)
        assert [item[2]["status"] for item in hops] == [200]
        await_status(browser, "Notes loaded.")
        assert values(browser) == [marker]
        assert browser.script("document.cookie === ''")

    with second_origin() as (other, attempts):
        probe = first.script(f"""fetch({json.dumps(other + "/probe")}).then(() => false, () => true)""",
                             await_promise=True)
        assert probe is True and attempts == []

    literal = "<em>Opaque frontend text</em>".ljust(160, "&")
    submit(first, "main > form", literal, "Note added.")
    assert values(first) == ["first opaque note", literal]
    assert not first.script("document.querySelector('main em') !== null")
    assert values(second) == ["second opaque note"]
    code, response_headers, body = wire.request(port, "GET", data_path, pair=signed_first)
    assert code == 200 and response_headers["Content-Type"] == "application/vnd.api+json"
    assert response_headers["Cache-Control"] == "no-store"
    assert not response_headers.get_all("Set-Cookie")
    assert not response_headers.get_all("Access-Control-Allow-Origin")
    assert all(value.encode() not in body for value in signed_first.values())
    typed = json.loads(body)["data"]
    assert len(typed) == 2
    item = typed[1]
    assert set(item) == {"type", "id", "attributes"}
    assert item["type"] == "owner-note" and isinstance(item["id"], str)
    assert item["attributes"] == {"body": literal, "revision": "1"}
    assert wire.request(port, "GET", data_path + "?owner=other", pair=signed_first)[0] == 400
    note_id = item["id"]
    update = "/account/notes/update"
    own = {"id": note_id, "revision": "1", "body": "Another edit"}
    assert wire.request(port, "POST", update, pair=signed_second,
                        form={**own, "_token": signed_second["csrf"]})[0] == 403
    assert wire.request(port, "POST", update, pair=signed_first, form=own)[0] == 403
    assert wire.request(port, "POST", update, pair=signed_first, origin=False,
                        form={**own, "_token": signed_first["csrf"]})[0] == 403
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as connection:
        connection.request("POST", update, urlencode({**own, "_token": signed_first["csrf"]}), {
            "Origin": other,
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": "; ".join(f"fw-dev-{name}={value}" for name, value in signed_first.items()),
        })
        refused = connection.getresponse()
        assert refused.status == 403 and refused.getheader("Access-Control-Allow-Origin") is None
        refused.read()

    # A legitimate independent update makes the client's selector stale.
    assert wire.request(port, "POST", update, pair=signed_first,
                        form={**own, "_token": signed_first["csrf"]})[0] == 303
    editor = f'article[data-note-id="{note_id}"] form'
    start = len(first.events)
    submit(first, editor, "Stale write", "This change was refused. Reload notes before retrying.")
    posts = [event for event in first.events_since(start, "Network.requestWillBeSent")
             if event["request"]["method"] == "POST" and event["request"]["url"] == origin + update]
    assert len(posts) == 1
    first.script('document.querySelector(".notes-controls button").click()')
    await_status(first, "Notes loaded.")
    assert values(first) == ["first opaque note", "Another edit"]
    draft = "Unsubmitted first note draft"
    first.script(f"document.querySelector('article textarea').value = {json.dumps(draft)}")
    changed = "é" * 80
    submit(first, editor, changed + "x", "Enter a note between 1 and 160 printable UTF-8 bytes.")
    submit(first, editor, changed, "Note saved.")
    assert values(first) == [draft, changed]
    first.script(f'document.querySelector(\'article[data-note-id="{note_id}"] .notes-remove\').click()')
    await_status(first, "Note deleted.")
    assert values(first) == [draft] and values(second) == ["second opaque note"]
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes") == "2"

    # Drop the actual 303 after the server has committed the create.
    create_url = origin + "/account/notes/create"
    first.command("Fetch.enable", patterns=[{"urlPattern": create_url, "requestStage": "Response"}])
    started = len(first.events)
    once = "Committed once despite the lost response"
    try:
        first.script(f"""(() => {{
          const form = document.querySelector("main > form");
          form.elements.body.value = {json.dumps(once)};
          form.requestSubmit();
        }})()""")
        deadline = time.monotonic() + 8
        while not (paused := first.events_since(started, "Fetch.requestPaused")):
            assert time.monotonic() < deadline, "create response was not intercepted"
            first.receive()
        assert len(paused) == 1 and paused[0]["responseStatusCode"] == 303
        first.command("Fetch.failRequest", requestId=paused[0]["requestId"], errorReason="Failed")
    finally:
        first.command("Fetch.disable")
    await_status(first, "Could not confirm the change. Reload notes to check their current state.")
    assert first.script("""document.querySelector('main > form').hidden &&
                           document.querySelector('main > form button').disabled &&
                           !document.querySelector('.notes-controls button').disabled""")
    first.script("document.querySelector('main > form').requestSubmit()")
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes") == "3"
    posts = [item for item in first.events_since(started, "Network.requestWillBeSent")
             if item["request"]["method"] == "POST" and item["request"]["url"] == create_url]
    assert len(posts) == 1
    first.script('document.querySelector(".notes-controls button").click()')
    await_status(first, "Notes loaded.")
    assert values(first) == [draft, once]
    assert first.script("document.querySelector('main > form textarea').value === ''")
    first.script("document.querySelectorAll('article .notes-remove')[1].click()")
    await_status(first, "Note deleted.")
    assert values(first) == [draft]

    # Change the browser's real HttpOnly cookies by signing out and signing in
    # as the second account in another tab of the very same Chrome profile.
    draft = "Former owner unsent private draft"
    first.script(f"document.querySelector('main > form textarea').value = {json.dumps(draft)}")
    start_switch = len(first.events)
    with same_profile_tab(first) as switched:
        switched.navigate(origin + "/account")
        assert [hop[2]["status"] for hop in switched.submit()[0]] == [303, 303, 200]
        switched.navigate(origin + "/login")
        assert [hop[2]["status"] for hop in switched.submit(second_login)[0]] == [303, 200]
        assert cookie_pair(first) != signed_first
        # Attempt the regular submit event on the old page. The old draft may
        # already be scrubbed if Chrome dispatched a focus recheck.
        first.script("document.querySelector('main > form').requestSubmit()")
    first.command("Page.bringToFront")
    await_status(first, "Sign-in changed. Reload notes to open the current workspace.")
    assert first.script("""document.querySelector('main > form textarea').value === '' &&
                           document.querySelectorAll('main article').length === 0 &&
                           document.querySelector('main > form').hidden""")
    switched_posts = [item for item in first.events_since(start_switch, "Network.requestWillBeSent")
                      if item["request"]["method"] == "POST" and item["request"]["url"] == create_url]
    assert not switched_posts
    current_pair = cookie_pair(first)
    assert current_pair != signed_first
    assert wire.request(port, "POST", "/account/notes/create", pair=current_pair,
                        form={"body": "wrong session control", "_token": signed_first["csrf"]})[0] == 403
    assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes") == "2"
    first.script('document.querySelector(".notes-controls button").click()')
    await_status(first, "Notes loaded.")
    assert values(first) == values(second) == ["second opaque note"]
    print("Native frontend passed typed CRUD, draft isolation, CSRF, CSP, lost response and same-profile account switch.")
